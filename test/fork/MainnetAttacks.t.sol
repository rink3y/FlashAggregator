// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {MainnetBase, IERC20Min} from "./MainnetBase.sol";
import {ScriptedStrategy} from "../mocks/Attackers.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

interface IAllowance {
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IV4Manager {
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function settleFor(address recipient) external payable returns (uint256);
}

interface IBalancerV3 {
    function sendTo(address token, address to, uint256 amount) external;
    function settle(address token, uint256 amountHint) external returns (uint256);
}

interface IBalancerV2 {
    function flashLoan(address recipient, address[] memory tokens, uint256[] memory amounts, bytes memory userData)
        external;
}

interface IAavePool {
    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16 code)
        external;
}

interface IMakerFlash {
    function flashLoan(address receiver, address token, uint256 amount, bytes calldata data) external returns (bool);
}

interface IV2Swap {
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// Someone with no money of their own: borrows a Balancer V2 vault's whole
/// balance of a token for free, does one call while holding it, gives it back.
contract VaultDrainer {
    bool public callOk;
    bytes public callResult;

    function drain(address vault, address token, uint256 amount, address target, bytes calldata call) external {
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = token;
        amounts[0] = amount;
        IBalancerV2(vault).flashLoan(address(this), tokens, amounts, abi.encode(target, call));
    }

    function receiveFlashLoan(address[] memory tokens, uint256[] memory amounts, uint256[] memory fees, bytes memory data)
        external
    {
        (address target, bytes memory call) = abi.decode(data, (address, bytes));
        (callOk, callResult) = target.call(call);
        (bool ok,) = tokens[0].call(abi.encodeWithSelector(0xa9059cbb, msg.sender, amounts[0] + fees[0]));
        require(ok, "drainer: repay failed");
    }
}

/// What someone with no special rights can try against the aggregator on
/// Ethereum mainnet, with the real lenders behaving exactly as they do live.
///
///   FOUNDRY_PROFILE=latest ETH_RPC_URL=<rpc> forge test --match-path "test/fork/*"
contract MainnetAttacksTest is MainnetBase {
    ScriptedStrategy internal evil;
    address internal mallory = makeAddr("flashaggregator fork mallory");

    function setUp() public override {
        super.setUp();
        if (!live) return;
        vm.prank(makeAddr("flashaggregator fork attacker"));
        evil = new ScriptedStrategy();
    }

    // ---- script building ----------------------------------------------------

    function _c(address target, bytes memory data, bool mustSucceed)
        internal
        pure
        returns (ScriptedStrategy.Call memory)
    {
        return ScriptedStrategy.Call(target, 0, data, mustSucceed);
    }

    function _pay(address token, address to, uint256 amount) internal pure returns (ScriptedStrategy.Call memory) {
        return _c(token, abi.encodeWithSelector(0xa9059cbb, to, amount), true);
    }

    function _script(ScriptedStrategy.Call[] memory steps, address token, uint256 repay)
        internal
        view
        returns (bytes memory)
    {
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](steps.length + 1);
        for (uint256 i; i < steps.length; ++i) c[i] = steps[i];
        c[steps.length] = _pay(token, address(agg), repay);
        return abi.encode(c);
    }

    function _one(ScriptedStrategy.Call memory a) internal pure returns (ScriptedStrategy.Call[] memory c) {
        c = new ScriptedStrategy.Call[](1);
        c[0] = a;
    }

    function _steps(ScriptedStrategy.Call memory a, ScriptedStrategy.Call memory b)
        internal
        pure
        returns (ScriptedStrategy.Call[] memory c)
    {
        c = new ScriptedStrategy.Call[](2);
        c[0] = a;
        c[1] = b;
    }

    function _steps(ScriptedStrategy.Call memory a, ScriptedStrategy.Call memory b, ScriptedStrategy.Call memory d)
        internal
        pure
        returns (ScriptedStrategy.Call[] memory c)
    {
        c = new ScriptedStrategy.Call[](3);
        c[0] = a;
        c[1] = b;
        c[2] = d;
    }

    function _steps(
        ScriptedStrategy.Call memory a,
        ScriptedStrategy.Call memory b,
        ScriptedStrategy.Call memory d,
        ScriptedStrategy.Call memory e
    ) internal pure returns (ScriptedStrategy.Call[] memory c) {
        c = new ScriptedStrategy.Call[](4);
        c[0] = a;
        c[1] = b;
        c[2] = d;
        c[3] = e;
    }

    /// Runs a loan and expects the whole transaction to fail.
    function _loanFails(address token, uint256 amount, bytes memory script) internal returns (bytes memory err) {
        vm.prank(mallory);
        (bool ok, bytes memory ret) =
            address(agg).call(One.borrowCall(token, amount, address(evil), script));
        assertFalse(ok, "the loan went through");
        return ret;
    }

    function _loanWorks(address token, uint256 amount, bytes memory script) internal {
        vm.prank(mallory);
        agg.borrow1(token, amount, address(evil), script);
    }

    // =========================================================================
    // Forged callbacks, using the real lenders
    // =========================================================================

    /// The bytes an adapter really passes through its lender for this loan.
    function _genuinePayload(address token, uint256 amount) internal view returns (bytes memory) {
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(token, amount);
        bytes memory ctx =
            abi.encode(uint256(0), FlashAggregator.Loan(mallory, address(evil), One.a(token), One.u(amount), One.u(fee), legs, ""));
        return abi.encode(token, legs[0].amount, legs[0].fee, ctx);
    }

    /// Lenders that let the caller choose who gets the callback are pointed at
    /// our adapters; the rest only call their caller back, so for those the
    /// attacker calls the adapter's callback directly.
    function _forgeries(bytes memory payload) internal view returns (ScriptedStrategy.Call[] memory c) {
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = USDC;
        amounts[0] = 1000e6;

        c = new ScriptedStrategy.Call[](10);
        c[0] = _c(UNI2_USDC_WETH, abi.encodeCall(IV2Swap.swap, (1000e6, 0, v2, payload)), false);
        c[1] = _c(BALANCER_V2, abi.encodeCall(IBalancerV2.flashLoan, (bal2, tokens, amounts, payload)), false);
        c[2] = _c(AAVE_V3, abi.encodeCall(IAavePool.flashLoanSimple, (aave, USDC, 1000e6, payload, 0)), false);
        c[3] = _c(SPARK, abi.encodeCall(IAavePool.flashLoanSimple, (aave, DAI, 1000e18, payload, 0)), false);
        c[4] = _c(MAKER_FLASH, abi.encodeCall(IMakerFlash.flashLoan, (erc3156, DAI, 1000e18, payload)), false);
        c[5] = _c(v3, abi.encodeWithSignature("uniswapV3FlashCallback(uint256,uint256,bytes)", 0, 0, payload), false);
        c[6] = _c(v3, abi.encodeWithSignature("pancakeV3FlashCallback(uint256,uint256,bytes)", 0, 0, payload), false);
        c[7] = _c(v4, abi.encodeWithSignature("unlockCallback(bytes)", payload), false);
        c[8] = _c(bal3, abi.encodeWithSignature("onUnlock(bytes)", payload), false);
        c[9] = _c(morpho, abi.encodeWithSignature("onMorphoFlashLoan(uint256,bytes)", 1000e6, payload), false);
    }

    function test_fork_attack_forgedCallbacks_whileNoLoanIsRunning() public onFork {
        _addAll();
        ScriptedStrategy.Call[] memory c = _forgeries(_genuinePayload(USDC, 1000e6));
        address[10] memory callers =
            [UNI2_USDC_WETH, BALANCER_V2, AAVE_V3, SPARK, MAKER_FLASH, address(evil), address(evil), address(evil), address(evil), address(evil)];

        evil.execute(address(0), One.a(address(0)), One.u(0), One.u(0), abi.encode(c));
        for (uint256 i; i < c.length; ++i) {
            assertFalse(evil.succeeded(i), "a forged callback went through");
            assertEq(
                evil.results(i),
                abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, callers[i]),
                "rejected for the wrong reason"
            );
        }

        // and the aggregator's own entry point for adapters
        (bool ok, bytes memory ret) = evil.run(address(agg), abi.encodeCall(agg.onLoan, (address(evil), "")));
        assertFalse(ok);
        assertEq(bytes4(ret), FlashAggregator.NoActiveLoan.selector);
    }

    /// The same while a real loan is open, from inside the strategy.
    function test_fork_attack_forgedCallbacks_fromInsideALoan() public onFork {
        _addAll();
        uint256 amount = 1_000_000e6;
        address[] memory none = new address[](0);
        (FlashAggregator.Leg[] memory legs,) = agg.planWith1(USDC, amount, none);
        // whichever free lender comes first, the payload is the genuine one for it
        bytes memory payload = _genuinePayload(USDC, amount);
        ScriptedStrategy.Call[] memory forged = _forgeries(payload);
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](forged.length + 1);
        for (uint256 i; i < forged.length; ++i) c[i] = forged[i];
        c[forged.length] = _c(address(agg), abi.encodeCall(agg.onLoan, (address(evil), payload)), false);

        uint256[4] memory held = [
            IERC20Min(USDC).balanceOf(legs[0].lender),
            IERC20Min(USDC).balanceOf(BALANCER_V2),
            IERC20Min(USDC).balanceOf(UNI2_USDC_WETH),
            IERC20Min(DAI).balanceOf(_aToken(SPARK, DAI))
        ];
        _loanWorks(USDC, amount, _script(c, USDC, amount));

        for (uint256 i; i < c.length; ++i) {
            assertFalse(evil.succeeded(i), "a forged callback went through during a loan");
        }
        // the aggregator only continues a loan for the exact bytes it committed to
        assertEq(bytes4(evil.results(forged.length)), FlashAggregator.NoActiveLoan.selector);
        assertEq(IERC20Min(USDC).balanceOf(legs[0].lender), held[0]);
        assertEq(IERC20Min(USDC).balanceOf(BALANCER_V2), held[1]);
        assertEq(IERC20Min(USDC).balanceOf(UNI2_USDC_WETH), held[2]);
        assertEq(IERC20Min(DAI).balanceOf(_aToken(SPARK, DAI)), held[3]);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 0, "the attacker ended with nothing");
        _assertNothingLeftBehind(USDC);
    }

    // =========================================================================
    // Uniswap V4: the PoolManager is unlocked while its loan is open
    // =========================================================================

    function _v4Loan() internal returns (uint256 amount, uint256 held) {
        _add(USDC, v4, UNI4_MANAGER);
        _add(WETH, v4, UNI4_MANAGER);
        held = IERC20Min(USDC).balanceOf(UNI4_MANAGER);
        amount = held / 2;
        _fund(USDC, address(evil), 10_000e6);
    }

    /// While unlocked, anyone can take() from the PoolManager. Taking extra and
    /// not giving it back must sink the whole transaction.
    function test_fork_attack_uniswapV4_takingExtraWhileUnlocked() public onFork {
        (uint256 amount, uint256 held) = _v4Loan();
        bytes4 notSettled = bytes4(keccak256("CurrencyNotSettled()"));

        // more of the borrowed token
        bytes memory err = _loanFails(
            USDC,
            amount,
            _script(_one(_c(UNI4_MANAGER, abi.encodeCall(IV4Manager.take, (USDC, address(evil), 1000e6)), true)), USDC, amount)
        );
        assertEq(bytes4(err), notSettled, "taking extra USDC");

        // a different token
        err = _loanFails(
            USDC,
            amount,
            _script(_one(_c(UNI4_MANAGER, abi.encodeCall(IV4Manager.take, (WETH, address(evil), 1 ether)), true)), USDC, amount)
        );
        assertEq(bytes4(err), notSettled, "taking WETH");

        // the PoolManager's own ETH
        err = _loanFails(
            USDC,
            amount,
            _script(_one(_c(UNI4_MANAGER, abi.encodeCall(IV4Manager.take, (address(0), address(evil), 1 ether)), true)), USDC, amount)
        );
        assertEq(bytes4(err), notSettled, "taking ETH");

        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), held);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 10_000e6);
    }

    /// Taking extra and settling it honestly is allowed: it is the strategy's
    /// own debt, and it does not disturb the adapter's.
    function test_fork_uniswapV4_strategyMayUseTheManagerAndSettle() public onFork {
        (uint256 amount, uint256 held) = _v4Loan();
        _loanWorks(
            USDC,
            amount,
            _script(
                _steps(
                    _c(UNI4_MANAGER, abi.encodeCall(IV4Manager.take, (USDC, address(evil), 5000e6)), true),
                    _c(UNI4_MANAGER, abi.encodeCall(IV4Manager.sync, (USDC)), true),
                    _pay(USDC, UNI4_MANAGER, 5000e6),
                    _c(UNI4_MANAGER, abi.encodeCall(IV4Manager.settle, ()), true)
                ),
                USDC,
                amount
            )
        );
        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), held);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 10_000e6);
        _assertNothingLeftBehind(USDC);
    }

    /// Meddling with the payment the adapter is about to make.
    function test_fork_grief_uniswapV4_meddlingWithSettlement() public onFork {
        (uint256 amount, uint256 held) = _v4Loan();

        // sync() and a transfer with no settle(): the adapter syncs again
        // before it pays, so the loan is unaffected and the meddler's tokens
        // are simply a gift to the PoolManager.
        _loanWorks(
            USDC,
            amount,
            _script(
                _steps(_c(UNI4_MANAGER, abi.encodeCall(IV4Manager.sync, (USDC)), true), _pay(USDC, UNI4_MANAGER, 5e6)),
                USDC,
                amount
            )
        );
        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), held + 5e6);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 10_000e6 - 5e6);

        // sync() of another token left pending
        _loanWorks(USDC, amount, _script(_one(_c(UNI4_MANAGER, abi.encodeCall(IV4Manager.sync, (WETH)), true)), USDC, amount));
        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), held + 5e6);

        // paying part of the adapter's debt for it: the adapter then pays in
        // full, the books do not balance, and the PoolManager refuses. The
        // meddler only broke their own loan.
        bytes memory err = _loanFails(
            USDC,
            amount,
            _script(
                _steps(
                    _c(UNI4_MANAGER, abi.encodeCall(IV4Manager.sync, (USDC)), true),
                    _pay(USDC, UNI4_MANAGER, 7e6),
                    _c(UNI4_MANAGER, abi.encodeCall(IV4Manager.settleFor, (v4)), true)
                ),
                USDC,
                amount
            )
        );
        assertEq(bytes4(err), bytes4(keccak256("CurrencyNotSettled()")));
        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), held + 5e6);
        _assertNothingLeftBehind(USDC);
    }

    // =========================================================================
    // Balancer V3: the Vault is unlocked too, and its debts are not per caller
    // =========================================================================

    function _bal3Loan() internal returns (uint256 amount, uint256 held) {
        _add(USDC, bal3, BALANCER_V3);
        held = IERC20Min(USDC).balanceOf(BALANCER_V3);
        amount = agg.available(USDC) / 2;
        _fund(USDC, address(evil), 10_000e6);
    }

    function test_fork_attack_balancerV3_takingExtraWhileUnlocked() public onFork {
        (uint256 amount, uint256 held) = _bal3Loan();
        bytes4 notSettled = bytes4(keccak256("BalanceNotSettled()"));

        bytes memory err = _loanFails(
            USDC,
            amount,
            _script(_one(_c(BALANCER_V3, abi.encodeCall(IBalancerV3.sendTo, (USDC, address(evil), amount / 4)), true)), USDC, amount)
        );
        assertEq(bytes4(err), notSettled, "taking extra USDC");

        err = _loanFails(
            USDC,
            amount,
            _script(_one(_c(BALANCER_V3, abi.encodeCall(IBalancerV3.sendTo, (WETH, address(evil), 1 ether)), true)), USDC, amount)
        );
        assertEq(bytes4(err), notSettled, "taking WETH");

        assertEq(IERC20Min(USDC).balanceOf(BALANCER_V3), held);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 10_000e6);
    }

    function test_fork_balancerV3_strategyMayUseTheVaultAndSettle() public onFork {
        (uint256 amount, uint256 held) = _bal3Loan();
        uint256 extra = amount / 4; // the Vault has the other half of its USDC left
        _loanWorks(
            USDC,
            amount,
            _script(
                _steps(
                    _c(BALANCER_V3, abi.encodeCall(IBalancerV3.sendTo, (USDC, address(evil), extra)), true),
                    _pay(USDC, BALANCER_V3, extra),
                    _c(BALANCER_V3, abi.encodeCall(IBalancerV3.settle, (USDC, extra)), true)
                ),
                USDC,
                amount
            )
        );
        assertEq(IERC20Min(USDC).balanceOf(BALANCER_V3), held);
        assertEq(IERC20Min(USDC).balanceOf(address(evil)), 10_000e6);
        _assertNothingLeftBehind(USDC);
    }

    function test_fork_grief_balancerV3_meddlingWithSettlement() public onFork {
        (uint256 amount, uint256 held) = _bal3Loan();

        // Tokens pushed into the Vault mid-loan and never booked. The adapter
        // tells the Vault exactly how much it is paying, so the stray tokens
        // are not counted as part of it.
        _loanWorks(USDC, amount, _script(_one(_pay(USDC, BALANCER_V3, 5e6)), USDC, amount));
        assertEq(IERC20Min(USDC).balanceOf(BALANCER_V3), held + 5e6);

        // Paying part of the debt early and booking it: the Vault keeps one
        // debt per token, not per caller, so the adapter's full payment then
        // overpays and the Vault refuses. The meddler only broke their own loan.
        bytes memory err = _loanFails(
            USDC,
            amount,
            _script(
                _steps(_pay(USDC, BALANCER_V3, 7e6), _c(BALANCER_V3, abi.encodeCall(IBalancerV3.settle, (USDC, 7e6)), true)),
                USDC,
                amount
            )
        );
        assertEq(bytes4(err), bytes4(keccak256("BalanceNotSettled()")));
        assertEq(IERC20Min(USDC).balanceOf(BALANCER_V3), held + 5e6);
        _assertNothingLeftBehind(USDC);
    }

    // =========================================================================
    // Griefing with real liquidity
    // =========================================================================

    /// Tokens sent straight to every real lender, without telling it. Some
    /// lenders count them and some do not; either way what available() says
    /// must still be borrowable in full.
    function test_fork_grief_donatingToEveryLender() public onFork {
        _addAll();
        address[9] memory holders = [
            UNI2_USDC_WETH,
            UNI3_USDC_WETH_005,
            CAKE3_USDC_WETH_005,
            UNI4_MANAGER,
            BALANCER_V2,
            BALANCER_V3,
            _aToken(AAVE_V3, USDC),
            _aToken(AAVE_V3, WETH),
            MORPHO
        ];
        for (uint256 i; i < holders.length; ++i) {
            _fund(USDC, holders[i], 1234e6 + i);
            _fund(WETH, holders[i], 1 ether + i);
        }
        _loan(USDC, agg.available(USDC));
        _loan(WETH, agg.available(WETH));
        _loan(address(0), agg.available(address(0)));
        _loan(USDC, 1);
    }

    /// Someone drains the free lender in the same transaction, before the loan
    /// runs. They need no money: Balancer lends them its whole balance free.
    function test_fork_grief_freeLiquidityDrainedInTheSameTransaction() public onFork {
        _add(USDC, bal2, BALANCER_V2);
        _add(USDC, v3, UNI3_USDC_WETH_005);
        VaultDrainer drainer = new VaultDrainer();
        uint256 inVault = IERC20Min(USDC).balanceOf(BALANCER_V2);
        uint256 amount = inVault / 2;
        assertEq(agg.quote1(USDC, amount), amount, "normally free: Balancer covers it");
        _fund(USDC, address(strat), 100_000e6);
        bytes memory repay = abi.encode(TestStrategy.Mode.Repay, address(0), bytes(""));
        address[] memory none = new address[](0);

        // 1. The victim set a fee ceiling: the loan is refused, nothing is paid.
        drainer.drain(
            BALANCER_V2,
            USDC,
            inVault,
            address(agg),
            abi.encodeCall(agg.borrowWith, (One.a(USDC), One.u(amount), address(strat), repay, One.u(0), none))
        );
        assertFalse(drainer.callOk());
        assertEq(
            drainer.callResult(),
            abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, USDC, (amount * 500 + 999_999) / 1_000_000, 0)
        );
        assertEq(IERC20Min(USDC).balanceOf(address(strat)), 100_000e6);

        // 2. A strategy that accepts loans from anyone, with no ceiling, pays
        //    the 0.05% pool instead. This is why strategies must check who
        //    started the loan (see GuardedStrategy and the README).
        drainer.drain(
            BALANCER_V2, USDC, inVault, address(agg), One.borrowCall(USDC, amount, address(strat), repay)
        );
        assertTrue(drainer.callOk());
        uint256 paid = 100_000e6 - IERC20Min(USDC).balanceOf(address(strat));
        console.log("fee forced onto an unguarded strategy (USDC, 6 decimals)", paid);
        assertEq(paid, (amount * 500 + 999_999) / 1_000_000);

        // 3. Draining only part of the vault: the aggregator still plans to
        //    use what is left, the vault refuses a second loan while the first
        //    is open, and the transaction fails. Nothing is lost.
        drainer.drain(
            BALANCER_V2,
            USDC,
            inVault - 1e6,
            address(agg),
            One.borrowCall(USDC, amount, address(strat), repay)
        );
        assertFalse(drainer.callOk());
        assertEq(IERC20Min(USDC).balanceOf(address(strat)), 100_000e6 - paid);
        assertGe(IERC20Min(USDC).balanceOf(BALANCER_V2), inVault);
        _assertNothingLeftBehind(USDC);
    }

    /// Money that lands in the aggregator and the adapters by accident (or on
    /// purpose) stays exactly where it is through real loans, and no borrower
    /// can use it to pay.
    function test_fork_grief_strayFundsStayPut() public onFork {
        _addAll();
        address[9] memory list = _adapters();
        _fund(USDT, address(agg), 777e6);
        _fund(WETH, address(agg), 3 ether);
        vm.deal(address(agg), 2 ether);
        for (uint256 i; i < list.length; ++i) {
            _fund(USDT, list[i], 10e6 + i);
            _fund(WETH, list[i], 1 ether + i);
            vm.deal(list[i], 1 ether);
        }

        bytes memory keep = abi.encode(TestStrategy.Mode.Keep, address(0), bytes(""));
        bytes memory short = abi.encode(TestStrategy.Mode.Short, address(0), bytes(""));
        bytes memory repay = abi.encode(TestStrategy.Mode.Repay, address(0), bytes(""));
        address[3] memory tokens = [USDT, WETH, address(0)];
        for (uint256 t; t < tokens.length; ++t) {
            uint256 amount = agg.available(tokens[t]);
            uint256 fee = agg.quote1(tokens[t], amount) - amount;
            _fund(tokens[t], address(strat), fee);

            vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
            agg.borrow1(tokens[t], amount, address(strat), keep);
            vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
            agg.borrow1(tokens[t], amount, address(strat), short);
            agg.borrow1(tokens[t], amount, address(strat), repay);
        }

        assertEq(IERC20Min(USDT).balanceOf(address(agg)), 777e6);
        assertEq(IERC20Min(WETH).balanceOf(address(agg)), 3 ether);
        assertEq(address(agg).balance, 2 ether);
        for (uint256 i; i < list.length; ++i) {
            assertGe(IERC20Min(USDT).balanceOf(list[i]), 10e6 + i);
            assertLe(IERC20Min(USDT).balanceOf(list[i]), 10e6 + i + 3);
            assertGe(IERC20Min(WETH).balanceOf(list[i]), 1 ether + i);
            assertLe(IERC20Min(WETH).balanceOf(list[i]), 1 ether + i + 6);
            assertEq(list[i].balance, 1 ether);
        }

        // the owner can get all of it back; nobody else can
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.rescue(USDT, mallory, 777e6);
        vm.startPrank(owner);
        agg.rescue(USDT, owner, 777e6);
        agg.rescue(WETH, owner, 3 ether);
        agg.rescue(address(0), owner, 2 ether);
        vm.stopPrank();
        assertEq(IERC20Min(USDT).balanceOf(owner), 777e6);
        assertEq(owner.balance, 2 ether);
    }

    // =========================================================================
    // Overflow, underflow, leftovers
    // =========================================================================

    /// Amounts at and far beyond what mainnet holds fail with a clear error,
    /// never an arithmetic panic.
    function test_fork_extremeAmountsFailCleanly() public onFork {
        _addAll();
        address[5] memory tokens = [WETH, USDC, USDT, DAI, address(0)];
        bytes memory repay = abi.encode(TestStrategy.Mode.Repay, address(0), bytes(""));
        uint256[4] memory tooMuch = [uint256(1), 1e30, type(uint256).max / 2, 0];
        for (uint256 t; t < tokens.length; ++t) {
            uint256 max = agg.available(tokens[t]);
            for (uint256 k; k < tooMuch.length; ++k) {
                uint256 amount = tooMuch[k] == 0 ? type(uint256).max : max + tooMuch[k];
                bytes memory expected =
                    abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, tokens[t], amount, max);
                vm.expectRevert(expected);
                agg.borrow1(tokens[t], amount, address(strat), repay);
                vm.expectRevert(expected);
                agg.quote1(tokens[t], amount);
                vm.expectRevert(expected);
                agg.plan1(tokens[t], amount);
            }
            vm.expectRevert(FlashAggregator.ZeroAmount.selector);
            agg.borrow1(tokens[t], 0, address(strat), repay);

            // the whole book costs something, so a ceiling one below it refuses
            uint256 fee = agg.quote1(tokens[t], max) - max;
            assertGt(fee, 0);
            address[] memory none = new address[](0);
            vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, tokens[t], fee, fee - 1));
            agg.borrowWith1(tokens[t], max, address(strat), repay, fee - 1, none);
        }
    }

    /// Lenders that pull their money back need an approval. After real loans
    /// through all of them, none is left standing — a leftover approval is
    /// what would let a lender (or whoever controls it) take funds later.
    function test_fork_noApprovalsLeftBehind() public onFork {
        _addAll();
        address[4] memory tokens = [WETH, USDC, USDT, DAI];
        for (uint256 t; t < tokens.length; ++t) {
            _loan(tokens[t], agg.available(tokens[t]));
        }
        _loan(address(0), agg.available(address(0)));

        address[9] memory list = _adapters();
        address[9] memory lenders = [
            AAVE_V3,
            SPARK,
            MORPHO,
            MAKER_FLASH,
            BALANCER_V2,
            BALANCER_V3,
            UNI4_MANAGER,
            UNI3_USDC_WETH_005,
            BANCOR_NETWORK
        ];
        for (uint256 t; t < tokens.length; ++t) {
            IAllowance token = IAllowance(tokens[t]);
            for (uint256 i; i < list.length; ++i) {
                assertEq(token.allowance(address(agg), list[i]), 0, "aggregator -> adapter");
                assertEq(token.allowance(address(agg), lenders[i]), 0, "aggregator -> lender");
            }
            assertEq(token.allowance(aave, AAVE_V3), 0, "Aave adapter -> Aave");
            assertEq(token.allowance(aave, SPARK), 0, "Aave adapter -> Spark");
            assertEq(token.allowance(morpho, MORPHO), 0, "Morpho adapter -> Morpho");
            assertEq(token.allowance(erc3156, MAKER_FLASH), 0, "ERC-3156 adapter -> Maker");
        }
        // Maker takes DAI back through its DaiJoin; check that too
        (bool ok, bytes memory ret) = MAKER_FLASH.staticcall(abi.encodeWithSignature("daiJoin()"));
        if (ok && ret.length == 32) {
            assertEq(IAllowance(DAI).allowance(erc3156, abi.decode(ret, (address))), 0, "ERC-3156 adapter -> DaiJoin");
        }
    }
}
