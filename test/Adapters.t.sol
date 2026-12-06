// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {BalancerV2Adapter} from "../src/adapters/BalancerV2Adapter.sol";
import {BalancerV3Adapter} from "../src/adapters/BalancerV3Adapter.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {ERC3156Adapter} from "../src/adapters/ERC3156Adapter.sol";
import {MorphoAdapter} from "../src/adapters/MorphoAdapter.sol";
import {MockAavePool, MockAToken, MockERC3156Lender, MockBalancerV3Vault} from "./mocks/Lenders.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";

interface IPoolManagerLike {
    function unlock(bytes calldata data) external returns (bytes memory);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function mint(address to, uint256 id, uint256 amount) external;
}

interface IBalancerVaultLike {
    struct UserBalanceOp {
        uint8 kind;
        address asset;
        uint256 amount;
        address sender;
        address payable recipient;
    }

    function manageUserBalance(UserBalanceOp[] memory ops) external payable;
    function getProtocolFeesCollector() external view returns (address);
}

interface IFeesCollectorLike {
    function setFlashLoanFeePercentage(uint256) external;
}

interface IApprove {
    function approve(address, uint256) external;
}

contract AllowAllAuthorizer {
    function canPerform(bytes32, address, address) external pure returns (bool) {
        return true;
    }
}

/// Every other adapter.
///   Real published bytecode: Uniswap V4 PoolManager, Balancer V2 Vault, Morpho Blue.
///   Mocks written from the protocol source: Aave V3, ERC-3156, Balancer V3.
contract AdaptersTest is Base {
    string internal constant V4_MANAGER = "node_modules/@uniswap/v4-core/out/PoolManager.sol/PoolManager.json";
    string internal constant BALANCER_V2_VAULT =
        "node_modules/@balancer-labs/v2-deployments/dist/tasks/20210418-vault/artifact/Vault.json";

    UniswapV4Adapter internal v4;
    BalancerV2Adapter internal bal2;
    BalancerV3Adapter internal bal3;
    AaveV3Adapter internal aave;
    ERC3156Adapter internal erc3156;
    MorphoAdapter internal morphoAdapter;

    address internal manager; // Uniswap V4 PoolManager (address(0) when the EVM has no transient storage)
    address internal vault2; // Balancer V2 Vault
    address internal morpho; // Morpho Blue
    MockBalancerV3Vault internal vault3;
    MockAavePool internal aavePool;
    MockERC3156Lender internal lender3156;

    address internal token;

    function setUp() public override {
        super.setUp();
        token = address(usdc);
        address a = address(agg);
        v4 = new UniswapV4Adapter(a);
        bal2 = new BalancerV2Adapter(a);
        bal3 = new BalancerV3Adapter(a);
        aave = new AaveV3Adapter(a);
        erc3156 = new ERC3156Adapter(a);
        morphoAdapter = new MorphoAdapter(a);

        // --- Balancer V2: the real Vault, funded through its own deposit function
        vault2 = _deploy(_artifact(BALANCER_V2_VAULT), abi.encode(new AllowAllAuthorizer(), address(weth1), 0, 0));
        _depositBalancerV2(token, 2_000_000e6);

        // --- Morpho Blue: the real contract, compiled from source
        morpho = deployCode("Morpho.sol:Morpho", abi.encode(owner));
        usdc.mint(morpho, 3_000_000e6);

        // --- Uniswap V4: the real PoolManager, funded through sync/settle
        if (_hasTransientStorage()) {
            manager = _deploy(vm.parseJsonBytes(vm.readFile(V4_MANAGER), ".bytecode.object"), abi.encode(owner));
            IPoolManagerLike(manager).unlock(abi.encode(token, uint256(1_500_000e6)));
        }

        // --- mocks
        vault3 = new MockBalancerV3Vault();
        usdc.mint(address(vault3), 1_200_000e6);
        vault3.donate(token);

        aavePool = new MockAavePool();
        address aToken = aavePool.initReserve(token);
        usdc.mint(aToken, 4_000_000e6);
        MockAToken(aToken).supplied(4_000_000e6);

        lender3156 = new MockERC3156Lender(9); // 0.09%
        lender3156.support(token);
        usdc.mint(address(lender3156), 800_000e6);
    }

    function _hasTransientStorage() internal returns (bool ok) {
        bytes memory init = hex"60005c5000"; // PUSH1 0, TLOAD, POP, STOP
        address probe;
        assembly {
            probe := create(0, add(init, 32), mload(init))
        }
        return probe != address(0);
    }

    function _depositBalancerV2(address t, uint256 amount) internal {
        _give(t, address(this), amount);
        IApprove(t).approve(vault2, amount);
        IBalancerVaultLike.UserBalanceOp[] memory ops = new IBalancerVaultLike.UserBalanceOp[](1);
        ops[0] = IBalancerVaultLike.UserBalanceOp(0, t, amount, address(this), payable(address(this)));
        IBalancerVaultLike(vault2).manageUserBalance(ops);
    }

    /// V4 deposit: pay tokens in and take ERC-6909 claims for them.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address t, uint256 amount) = abi.decode(data, (address, uint256));
        IPoolManagerLike(msg.sender).sync(t);
        _give(t, msg.sender, amount);
        IPoolManagerLike(msg.sender).settle();
        IPoolManagerLike(msg.sender).mint(address(this), uint256(uint160(t)), amount);
        return "";
    }

    function _add(address adapter, address lender) internal {
        vm.prank(owner);
        agg.addSource(token, adapter, lender, 0);
    }

    /// Borrow `amount` from the single registered source and check everyone's books.
    function _roundTrip(address lender, address holder, uint256 amount, uint256 expectedFee) internal {
        uint256 before = usdc.balanceOf(holder);
        assertEq(agg.quote(token, amount), amount + expectedFee, "quote");
        _fundStrategy(token, expectedFee);

        agg.borrow(token, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.balanceDuringLoan(), amount + expectedFee, "strategy got the loan");
        assertEq(usdc.balanceOf(address(strat)), 0, "strategy paid exactly the fee");
        assertEq(usdc.balanceOf(holder), before + expectedFee, "lender made whole + fee");
        assertEq(usdc.balanceOf(address(agg)), 0, "aggregator keeps nothing");
        lender;
    }

    // =========================================================================
    // Uniswap V4 (real PoolManager; needs a Cancun EVM)
    // =========================================================================

    function test_uniswapV4() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        _add(address(v4), manager);
        assertEq(agg.available(token), 1_500_000e6);
        _roundTrip(manager, manager, 1_500_000e6, 0);
        assertEq(usdc.balanceOf(address(v4)), 0);
    }

    function test_uniswapV4_strategyCannotLeaveTheManagerUnsettled() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        _add(address(v4), manager);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, 0, 1000e6));
        agg.borrow(token, 1000e6, address(strat), _data(TestStrategy.Mode.Keep));
    }

    // =========================================================================
    // Balancer V2 (real Vault)
    // =========================================================================

    function test_balancerV2_free() public {
        _add(address(bal2), vault2);
        assertEq(agg.available(token), 2_000_000e6);
        _roundTrip(vault2, vault2, 2_000_000e6, 0);
    }

    function test_balancerV2_withProtocolFee() public {
        _add(address(bal2), vault2);
        IFeesCollectorLike(IBalancerVaultLike(vault2).getProtocolFeesCollector()).setFlashLoanFeePercentage(3e14); // 0.03%

        // the Vault forwards the fee to its collector, so the Vault itself ends flat
        uint256 amount = 1_234_567_891;
        uint256 fee = (amount * 3e14 + 1e18 - 1) / 1e18;
        address collector = IBalancerVaultLike(vault2).getProtocolFeesCollector();
        _roundTrip(vault2, collector, amount, fee);
        assertEq(usdc.balanceOf(vault2), 2_000_000e6);
    }

    function test_balancerV2_rejectsNonVault() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(usdc), "not a Balancer V2 vault")
        );
        agg.addSource(token, address(bal2), address(usdc), 0);
    }

    // =========================================================================
    // Morpho Blue (real contract)
    // =========================================================================

    function test_morpho() public {
        _add(address(morphoAdapter), morpho);
        assertEq(agg.available(token), 3_000_000e6);
        _roundTrip(morpho, morpho, 3_000_000e6, 0);
        assertEq(usdc.balanceOf(address(morphoAdapter)), 0);
    }

    function test_morpho_usdtStyleToken() public {
        // the repayment is pulled with transferFrom, so this exercises forceApprove
        usdt.mint(morpho, 1_000_000e6);
        vm.prank(owner);
        agg.addSource(address(usdt), address(morphoAdapter), morpho, 0);

        for (uint256 i; i < 2; ++i) {
            agg.borrow(address(usdt), 400_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        }
        assertEq(usdt.balanceOf(morpho), 1_000_000e6);
        assertEq(usdt.balanceOf(address(strat)), 0);
    }

    // =========================================================================
    // Aave V3 (mock of FlashLoanLogic)
    // =========================================================================

    function test_aaveV3() public {
        _add(address(aave), address(aavePool));
        address aToken = aavePool.getReserveData(token).aTokenAddress;
        assertEq(agg.available(token), 4_000_000e6);
        _roundTrip(address(aavePool), aToken, 1_000_000e6, 500e6); // 0.05%
        assertEq(usdc.balanceOf(address(aave)), 0);
    }

    function test_aaveV3_oddAmountsRoundInTheLendersFavour() public {
        _add(address(aave), address(aavePool));
        address aToken = aavePool.getReserveData(token).aTokenAddress;
        // 0.05% of 1001 = 0.5005 -> Aave rounds half-up to 1, we plan ceil = 1
        uint256 planned = agg.quote(token, 1001) - 1001;
        assertEq(planned, 1);
        _fundStrategy(token, planned);
        agg.borrow(token, 1001, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(aToken), 4_000_000e6 + 1);

        // 0.05% of 999 = 0.4995 -> Aave charges 0, we planned 1: the spare wei
        // stays in the adapter, where the owner can collect it
        planned = agg.quote(token, 999) - 999;
        assertEq(planned, 1);
        _fundStrategy(token, planned);
        agg.borrow(token, 999, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(aToken), 4_000_000e6 + 1);
        assertEq(usdc.balanceOf(address(aave)), 1);
    }

    function test_aaveV3_reserveThatCannotFlashLendsNothing() public {
        _add(address(aave), address(aavePool));
        aavePool.setConfig(token, true, true, true); // paused
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, true, false, false); // flash loans disabled
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, false, false, true); // inactive
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, true, false, true);
        assertEq(agg.available(token), 4_000_000e6);
    }

    function test_aaveV3_premiumRaisedAfterPlanningIsCaught() public {
        _add(address(aave), address(aavePool));
        vm.mockCall(address(aavePool), abi.encodeWithSignature("FLASHLOAN_PREMIUM_TOTAL()"), abi.encode(uint128(1)));
        // the adapter plans with 0.01% but the pool charges 0.05%
        _fundStrategy(token, 1000e6);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.FeeTooHigh.selector, 500e6, 100e6));
        agg.borrow(token, 1_000_000e6, address(strat), _data(TestStrategy.Mode.Repay));
    }

    /// A reserve nobody supplied to cannot flash-lend in real Aave, whatever
    /// sits in its aToken — so a 1 wei gift must not turn it into a source.
    function test_aaveV3_tokensSentToAnEmptyReserveAreNotLendable() public {
        MockAavePool empty = new MockAavePool();
        address aToken = empty.initReserve(token);
        _add(address(aave), address(empty));
        assertEq(agg.available(token), 0);

        usdc.mint(aToken, 1); // the gift
        assertEq(agg.available(token), 0, "still nothing to lend");

        MockAToken(aToken).supplied(500e6); // real suppliers: lendable up to what they supplied
        usdc.mint(aToken, 800e6);
        assertEq(agg.available(token), 500e6);
    }

    function test_aaveV3_rejectsUnknownReserve() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseAdapter.BadSource.selector, address(aavePool), "pool has no reserve for this token"
            )
        );
        agg.addSource(address(weth1), address(aave), address(aavePool), 0);
    }

    // =========================================================================
    // ERC-3156 (the EIP's reference lender)
    // =========================================================================

    function test_erc3156() public {
        _add(address(erc3156), address(lender3156));
        assertEq(agg.available(token), 800_000e6);
        _roundTrip(address(lender3156), address(lender3156), 800_000e6, 720e6); // 0.09%
        assertEq(usdc.balanceOf(address(erc3156)), 0);
    }

    function test_erc3156_unlimitedLenderIsCapped() public {
        // a flash-mint style lender reports a practically unlimited amount
        _add(address(erc3156), address(lender3156));
        vm.mockCall(
            address(lender3156),
            abi.encodeWithSignature("maxFlashLoan(address)", token),
            abi.encode(type(uint256).max - 1e30)
        );
        assertEq(agg.available(token), type(uint128).max);
        assertEq(agg.quote(token, 100_000e6), 100_000e6 + 90e6);
    }

    function test_erc3156_unsupportedTokenLendsNothing() public {
        vm.prank(owner);
        agg.addSource(address(weth1), address(erc3156), address(lender3156), 0);
        assertEq(agg.available(address(weth1)), 0);
    }

    // =========================================================================
    // Balancer V3 (mock of the Vault's unlock / sendTo / settle)
    // =========================================================================

    function test_balancerV3() public {
        _add(address(bal3), address(vault3));
        assertEq(agg.available(token), 1_200_000e6);
        _roundTrip(address(vault3), address(vault3), 1_200_000e6, 0);
        assertEq(vault3.getReservesOf(token), 1_200_000e6, "vault's own books are back to where they were");
        assertFalse(vault3.isUnlocked());
    }

    // =========================================================================
    // Every protocol in one loan
    // =========================================================================

    function test_oneLoanAcrossEveryProtocol() public {
        address pair = _v2Pair(token, 600_000e6);
        (address pool, uint256 heldV3) = _v3Pool(token, 100, 500_000e6);
        _addV2(token, pair);
        _addV3(token, pool);
        _add(address(aave), address(aavePool));
        _add(address(erc3156), address(lender3156));
        _add(address(bal2), vault2);
        _add(address(bal3), address(vault3));
        _add(address(morphoAdapter), morpho);
        if (manager != address(0)) _add(address(v4), manager);

        uint256 amount = agg.available(token);
        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan(token, amount);
        assertEq(legs.length, manager != address(0) ? 8 : 7);

        // free sources first (largest first), then by price:
        // V3 0.01% < Aave 0.05% < ERC-3156 0.09% < V2 0.30%
        uint256 n = legs.length;
        assertEq(legs[0].lender, morpho);
        assertEq(legs[1].lender, vault2);
        assertEq(legs[n - 4].lender, pool);
        assertEq(legs[n - 3].lender, address(aavePool));
        assertEq(legs[n - 2].lender, address(lender3156));
        assertEq(legs[n - 1].lender, pair);
        for (uint256 i; i + 4 < n; ++i) assertEq(legs[i].fee, 0);

        uint256 lendersBefore = _totalHeld(pair, pool);
        assertEq(amount, lendersBefore - heldV3 - 600_000e6 + (heldV3 * 999) / 1000 + 599_400e6);

        _fundStrategy(token, totalFee);
        agg.borrow(token, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.balanceDuringLoan(), amount + totalFee, "the whole book was in hand at once");
        assertEq(usdc.balanceOf(address(strat)), 0);
        assertEq(usdc.balanceOf(address(agg)), 0);
        assertEq(_totalHeld(pair, pool), lendersBefore + totalFee, "every lender whole, fees paid");
    }

    function _totalHeld(address pair, address pool) internal view returns (uint256 sum) {
        sum = usdc.balanceOf(pair) + usdc.balanceOf(pool) + usdc.balanceOf(vault2) + usdc.balanceOf(morpho)
            + usdc.balanceOf(address(vault3)) + usdc.balanceOf(address(lender3156))
            + usdc.balanceOf(aavePool.getReserveData(token).aTokenAddress);
        if (manager != address(0)) sum += usdc.balanceOf(manager);
    }
}
