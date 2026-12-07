// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BancorV3Adapter} from "../../src/adapters/BancorV3Adapter.sol";
import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";
import {ForkHarness, IERC20Bal} from "./ForkHarness.sol";
import {V4PoolKey, V4SwapParams, IV4Swap} from "./Mainnet.t.sol";
import {ScriptedStrategy} from "../mocks/Attackers.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {One} from "../mocks/One.sol";

using One for FlashAggregator;

interface IV4Settle {
    function take(address currency, address to, uint256 amount) external;
    function settleFor(address recipient) external payable returns (uint256);
}

/// Borrows native ETH and trades all of it on a Uniswap V4 pool and back, by
/// calling the PoolManager itself: ETH -> token -> ETH. The pool is
/// ETH (currency0) / token.
contract V4NativeTrader is IFlashStrategy {
    uint160 private constant MIN_PRICE = 4295128739 + 1;
    uint160 private constant MAX_PRICE = 1461446703485210103287273052203988822378723970342 - 1;

    address public immutable aggregator;
    address public immutable manager;

    constructor(address aggregator_, address manager_) {
        aggregator = aggregator_;
        manager = manager_;
    }

    receive() external payable {}

    function go(uint256 amount, V4PoolKey calldata key, address[] calldata skip) external {
        FlashAggregator(payable(aggregator)).borrowWith(
            One.a(address(0)), One.u(amount), address(this), abi.encode(key), new uint256[](0), skip
        );
    }

    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        require(tokens.length == 1 && tokens[0] == address(0) && msg.value == amounts[0], "not native ETH");
        V4PoolKey memory key = abi.decode(data, (V4PoolKey));
        address token = key.currency1;
        uint256 eth = amounts[0];

        // ETH -> token: pay the ETH in, take the token out
        int256 delta = IV4Swap(manager).swap(key, V4SwapParams(true, -int256(eth), MIN_PRICE), "");
        uint256 got = uint256(uint128(int128(delta)));
        require(got > 0, "v4: first swap");
        IV4Swap(manager).sync(address(0));
        IV4Swap(manager).settle{value: eth}();
        IV4Swap(manager).take(token, address(this), got);

        // token -> ETH: take the ETH out, pay the token in
        delta = IV4Swap(manager).swap(key, V4SwapParams(false, -int256(got), MAX_PRICE), "");
        uint256 back = uint256(uint128(int128(delta >> 128)));
        require(back > 0, "v4: second swap");
        IV4Swap(manager).take(address(0), address(this), back);
        IV4Swap(manager).sync(token);
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, manager, got));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer failed");
        IV4Swap(manager).settle();

        (ok,) = payable(msg.sender).call{value: eth + fees[0]}("");
        require(ok, "repay failed");
    }
}

/// Native ETH (BNB on BNB Chain) borrowed from the lenders that hold it as it
/// is, on the chains they live on: Uniswap V4, PancakeSwap Infinity, Bancor V3.
/// Each is registered as a source of address(0); nothing is unwrapped.
///
/// Run with `npm run test:fork`. A test is skipped when its RPC is not set.
contract NativeDirectForkTest is ForkHarness {
    address internal constant NATIVE = address(0);

    address internal constant ETH_UNI_V4 = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant BASE_UNI_V4 = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant ARB_UNI_V4 = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant BSC_UNI_V4 = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    address internal constant INFINITY_VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4; // BNB Chain and Base
    address internal constant BANCOR_NETWORK = 0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB;
    address internal constant BANCOR_VAULT = 0x649765821D9f64198c905eC0B2B037a4a52Bc373;
    address internal constant BANCOR_SETTINGS = 0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function _bancor() internal returns (address a) {
        vm.prank(makeAddr("flashaggregator fork deployer"));
        a = address(new BancorV3Adapter(address(agg), BANCOR_NETWORK, BANCOR_VAULT, BANCOR_SETTINGS));
        adapters.push(a);
    }

    /// Registers one lender of the native coin on its own, borrows 1 wei, an
    /// odd amount and everything it has, and checks that `holder` (where the
    /// lender keeps the coin) ends with exactly what it had plus the fees.
    function _exerciseNative(string memory name, address adapter, address lender, address holder) internal {
        _add(NATIVE, adapter, lender, 0);
        uint256 max = agg.available(NATIVE);
        console.log(name, "can lend", max);
        assertGt(max, 0, string.concat(name, ": nothing to lend"));
        assertEq(max, holder.balance, "everything the lender holds");

        (FlashAggregator.Leg[] memory legs,) = agg.plan1(NATIVE, max);
        assertEq(legs.length, 1);
        assertEq(legs[0].token, NATIVE, "lent as the native coin itself");

        uint256 had = holder.balance;
        uint256 fees = _loan(NATIVE, 1);
        fees += _loan(NATIVE, max > 1_000_003 ? 1_000_003 : max / 2 + 1);
        fees += _loan(NATIVE, max);
        assertEq(strat.lastValue(), max, "the strategy was handed the coin itself");
        assertEq(holder.balance, had + fees, string.concat(name, ": lender's balance"));
        assertEq(address(agg).balance, 0, "aggregator keeps nothing");
        assertEq(adapter.balance, 0, "adapter keeps nothing");

        vm.prank(owner);
        agg.removeSource(NATIVE, lender);
    }

    // =========================================================================
    // Every lender of the native coin, on its own chain
    // =========================================================================

    function test_fork_ethereum_uniswapV4_nativeETH() public {
        if (!_fork("ETH_RPC_URL")) return;
        _exerciseNative("Uniswap V4 (Ethereum): ETH", v4, ETH_UNI_V4, ETH_UNI_V4);
    }

    function test_fork_ethereum_bancorV3_nativeETH() public {
        if (!_fork("ETH_RPC_URL")) return;
        _exerciseNative("Bancor V3 (Ethereum): ETH", _bancor(), BANCOR_NETWORK, BANCOR_VAULT);
    }

    function test_fork_base_uniswapV4_nativeETH() public {
        if (!_fork("BASE_RPC_URL")) return;
        _exerciseNative("Uniswap V4 (Base): ETH", v4, BASE_UNI_V4, BASE_UNI_V4);
    }

    function test_fork_base_pancakeInfinity_nativeETH() public {
        if (!_fork("BASE_RPC_URL")) return;
        _exerciseNative("PancakeSwap Infinity (Base): ETH", infinity, INFINITY_VAULT, INFINITY_VAULT);
    }

    function test_fork_arbitrum_uniswapV4_nativeETH() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        _exerciseNative("Uniswap V4 (Arbitrum): ETH", v4, ARB_UNI_V4, ARB_UNI_V4);
    }

    function test_fork_bsc_pancakeInfinity_nativeBNB() public {
        if (!_fork("BSC_RPC_URL")) return;
        _exerciseNative("PancakeSwap Infinity (BNB Chain): BNB", infinity, INFINITY_VAULT, INFINITY_VAULT);
    }

    function test_fork_bsc_uniswapV4_nativeBNB() public {
        if (!_fork("BSC_RPC_URL")) return;
        _exerciseNative("Uniswap V4 (BNB Chain): BNB", v4, BSC_UNI_V4, BSC_UNI_V4);
    }

    /// Both native lenders of BNB Chain in one loan: no wrapped token is
    /// registered at all, and none is needed.
    function test_fork_bsc_bothNativeLendersInOneLoan() public {
        if (!_fork("BSC_RPC_URL")) return;
        _add(NATIVE, infinity, INFINITY_VAULT, 0);
        _add(NATIVE, v4, BSC_UNI_V4, 0);
        uint256 inInfinity = INFINITY_VAULT.balance;
        uint256 inV4 = BSC_UNI_V4.balance;
        assertEq(agg.available(NATIVE), inInfinity + inV4);

        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(NATIVE, inInfinity + inV4);
        assertEq(legs.length, 2);
        assertEq(fee, 0);
        _loan(NATIVE, inInfinity + inV4);
        assertEq(INFINITY_VAULT.balance, inInfinity);
        assertEq(BSC_UNI_V4.balance, inV4);
        assertEq(address(agg).balance, 0);
    }

    // =========================================================================
    // Trading on the lender while its native ETH is borrowed
    // =========================================================================

    /// 100 ETH borrowed straight from Uniswap V4, sold for USDC and bought
    /// back on a V4 pool during the loan, by calling the PoolManager itself.
    function test_fork_ethereum_tradingOnUniswapV4WithItsOwnETH() public {
        if (!_fork("ETH_RPC_URL")) return;
        _add(NATIVE, v4, ETH_UNI_V4, 0);
        V4NativeTrader trader = new V4NativeTrader(address(agg), ETH_UNI_V4);
        uint256 dust = address(trader).balance; // test addresses can hold dust on mainnet
        vm.deal(address(trader), dust + 2 ether); // to cover the swap fees it loses

        uint256 managerEth = ETH_UNI_V4.balance;
        uint256 managerUsdc = IERC20Bal(USDC).balanceOf(ETH_UNI_V4);
        trader.go(100 ether, V4PoolKey(address(0), USDC, 500, 10, address(0)), new address[](0));

        uint256 cost = dust + 2 ether - address(trader).balance;
        console.log("V4 round trip on 100 ETH borrowed from V4, cost in wei", cost);
        assertGt(cost, 0);
        assertLt(cost, 1 ether, "two 0.05% swaps on 100 ETH, free loan");
        // What the trader lost stayed in the pool; the loan itself left no trace.
        assertEq(ETH_UNI_V4.balance, managerEth + cost);
        assertEq(IERC20Bal(USDC).balanceOf(ETH_UNI_V4), managerUsdc);
        assertEq(address(agg).balance, 0);
        assertEq(v4.balance, 0);
    }

    // =========================================================================
    // A borrower who tries to take more than the loan
    // =========================================================================

    function _attack(ScriptedStrategy evil, uint256 amount, ScriptedStrategy.Call[] memory calls)
        internal
        returns (bytes memory err)
    {
        bool ok;
        (ok, err) =
            address(agg).call(abi.encodeCall(FlashAggregator.borrow, (One.a(NATIVE), One.u(amount), address(evil), abi.encode(calls))));
        assertFalse(ok, "the loan went through");
    }

    function test_fork_ethereum_attack_nativeLoanFromUniswapV4() public {
        if (!_fork("ETH_RPC_URL")) return;
        _add(NATIVE, v4, ETH_UNI_V4, 0);
        vm.prank(makeAddr("flashaggregator fork attacker"));
        ScriptedStrategy evil = new ScriptedStrategy();
        uint256 dust = address(evil).balance;
        vm.deal(address(evil), dust + 5 ether);
        uint256 managerEth = ETH_UNI_V4.balance;
        uint256 amount = 1_000 ether;
        ScriptedStrategy.Call memory repay = ScriptedStrategy.Call(address(agg), amount, "", true);

        // 1. repay the loan, but take 1 more ETH out of the open PoolManager
        ScriptedStrategy.Call[] memory calls = new ScriptedStrategy.Call[](2);
        calls[0] = ScriptedStrategy.Call(
            ETH_UNI_V4, 0, abi.encodeCall(IV4Settle.take, (NATIVE, address(evil), 1 ether)), true
        );
        calls[1] = repay;
        assertEq(bytes4(_attack(evil, amount, calls)), bytes4(keccak256("CurrencyNotSettled()")), "taking extra ETH");

        // 2. keep everything
        assertEq(
            bytes4(_attack(evil, amount, new ScriptedStrategy.Call[](0))),
            FlashAggregator.StrategyDidNotRepay.selector,
            "keeping the loan"
        );

        // 3. pay the PoolManager on the adapter's behalf instead of the aggregator
        calls = new ScriptedStrategy.Call[](1);
        calls[0] = ScriptedStrategy.Call(ETH_UNI_V4, amount, abi.encodeCall(IV4Settle.settleFor, (v4)), true);
        assertEq(
            bytes4(_attack(evil, amount, calls)), FlashAggregator.StrategyDidNotRepay.selector, "settling for the adapter"
        );

        // 4. one wei short
        calls[0] = ScriptedStrategy.Call(address(agg), amount - 1, "", true);
        assertEq(bytes4(_attack(evil, amount, calls)), FlashAggregator.StrategyDidNotRepay.selector, "one wei short");

        assertEq(ETH_UNI_V4.balance, managerEth, "the PoolManager has all its ETH");
        assertEq(address(evil).balance, dust + 5 ether, "the attacker gained nothing");
        assertEq(address(agg).balance, 0);
        assertEq(v4.balance, 0);

        // an honest loan still works afterwards
        calls[0] = repay;
        (bool ok,) = address(agg).call(
            abi.encodeCall(FlashAggregator.borrow, (One.a(NATIVE), One.u(amount), address(evil), abi.encode(calls)))
        );
        assertTrue(ok);
        assertEq(ETH_UNI_V4.balance, managerEth);
    }

    /// Anyone can ask Bancor to lend to the adapter, and anyone can call the
    /// adapters' callbacks. Neither moves a wei.
    function test_fork_ethereum_attack_forgedNativeCallbacks() public {
        if (!_fork("ETH_RPC_URL")) return;
        address bancor = _bancor();
        _add(NATIVE, bancor, BANCOR_NETWORK, 0);
        _add(NATIVE, v4, ETH_UNI_V4, 0);
        bytes memory data = abi.encode(NATIVE, uint256(1 ether), uint256(0), bytes(""));
        uint256 inVault = BANCOR_VAULT.balance;

        (bool ok,) = BANCOR_NETWORK.call(
            abi.encodeWithSignature(
                "flashLoan(address,uint256,address,bytes)", 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 1 ether, bancor, data
            )
        );
        assertFalse(ok, "Bancor lent to the adapter for a stranger");
        (ok,) = v4.call(abi.encodeWithSignature("unlockCallback(bytes)", data));
        assertFalse(ok, "forged V4 callback");
        (ok,) = bancor.call(
            abi.encodeWithSignature(
                "onFlashLoan(address,address,uint256,uint256,bytes)", address(this), NATIVE, 1 ether, 0, data
            )
        );
        assertFalse(ok, "forged Bancor callback");

        assertEq(BANCOR_VAULT.balance, inVault);
        assertEq(bancor.balance, 0);
        _loan(NATIVE, 100 ether);
    }
}
