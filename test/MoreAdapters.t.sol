// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {AlgebraAdapter} from "../src/adapters/AlgebraAdapter.sol";
import {SolidlyAdapter} from "../src/adapters/SolidlyAdapter.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {EulerV2Adapter} from "../src/adapters/EulerV2Adapter.sol";
import {BancorV3Adapter} from "../src/adapters/BancorV3Adapter.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {ScriptedStrategy} from "./mocks/Attackers.sol";
import {One, OneLoanStrategy} from "./mocks/One.sol";

using One for FlashAggregator;
import {
    MockSolidlyFactory,
    MockSolidlyFactoryV1,
    MockSolidlyPool,
    MockAlgebraPool,
    MockAlgebraIntegralPool,
    MockInfinityVault,
    MockEqualizerFactory,
    MockRamsesFactory,
    MockDynamicFeeV3Pool,
    MockEulerVault,
    MockBancorVault,
    MockBancorSettings,
    MockBancorNetwork
} from "./mocks/MoreLenders.sol";

/// The Solidly, Algebra and PancakeSwap Infinity adapters against local models
/// of those protocols. The same adapters against the live contracts are in
/// test/fork/OtherChains.t.sol.
contract MoreAdaptersTest is Base {
    address internal token;
    MockERC20 internal other;

    MockSolidlyFactory internal factory;
    MockSolidlyFactoryV1 internal factoryV1;
    SolidlyAdapter internal solidly;
    SolidlyAdapter internal solidlyV1;
    AlgebraAdapter internal algebra;
    PancakeInfinityAdapter internal infinity;

    function setUp() public override {
        super.setUp();
        token = address(usdc);
        other = new MockERC20("OTHER", 18);
        factory = new MockSolidlyFactory();
        factoryV1 = new MockSolidlyFactoryV1();
        solidly = new SolidlyAdapter(address(agg), address(factory));
        solidlyV1 = new SolidlyAdapter(address(agg), address(factoryV1));
        algebra = new AlgebraAdapter(address(agg));
        infinity = new PancakeInfinityAdapter(address(agg));
    }

    function _add(address adapter, address lender, uint96 param) internal {
        vm.prank(owner);
        agg.addSource(token, adapter, lender, param);
    }

    function _solidlyPool(bool stable, uint256 amount) internal returns (MockSolidlyPool pool) {
        pool = MockSolidlyPool(factory.createPool(token, address(other), stable));
        usdc.mint(address(pool), amount);
        other.mint(address(pool), amount * 1e12);
        pool.sync();
    }

    function _algebraPool(uint256 amount) internal returns (MockAlgebraPool pool) {
        pool = new MockAlgebraPool(token, address(other));
        usdc.mint(address(pool), amount);
        other.mint(address(pool), amount * 1e12);
    }

    function _loan(uint256 amount) internal returns (uint256 fee) {
        fee = agg.quote1(token, amount) - amount;
        _fundStrategy(token, fee);
        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(address(strat)), 0, "strategy paid exactly the fee");
        assertEq(usdc.balanceOf(address(agg)), 0, "aggregator keeps nothing");
    }

    // =========================================================================
    // Solidly-style pools
    // =========================================================================

    function test_solidly_volatileAndStable() public {
        MockSolidlyPool volatile_ = _solidlyPool(false, 1_000_000e6);
        MockSolidlyPool stable = _solidlyPool(true, 2_000_000e6);
        _add(address(solidly), address(volatile_), 0);
        _add(address(solidly), address(stable), 0);

        // 99.9% of each reserve
        assertEq(agg.available(token), 999_000e6 + 1_998_000e6);

        // the stable pool is cheaper (0.05% against 0.30%), so it goes first
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(token, 2_500_000e6);
        assertEq(legs.length, 2);
        assertEq(legs[0].lender, address(stable));
        assertEq(legs[0].fee, (uint256(1_998_000e6) * 10_000 + 9994) / 9995 - 1_998_000e6);
        assertEq(legs[1].fee, (uint256(502_000e6) * 10_000 + 9969) / 9970 - 502_000e6);

        uint256 fee = _loan(2_500_000e6);
        assertEq(fee, legs[0].fee + legs[1].fee);
        // each pool is whole again; the fees went to the DEX's fee contract
        assertGe(usdc.balanceOf(address(stable)), 2_000_000e6);
        assertGe(usdc.balanceOf(address(volatile_)), 1_000_000e6);
        assertLe(usdc.balanceOf(address(stable)) + usdc.balanceOf(address(volatile_)), 3_000_000e6 + 2);
        assertEq(usdc.balanceOf(address(solidly)), 0);

        _loan(1);
        _loan(agg.available(token));
    }

    function test_solidly_followsTheFactorysFee() public {
        MockSolidlyPool pool = _solidlyPool(false, 1_000_000e6);
        _add(address(solidly), address(pool), 0);
        assertEq(agg.quote1(token, 9970e6), 9970e6 + 30e6);

        factory.setCustomFee(address(pool), 100); // 1%
        assertEq(agg.quote1(token, 9900e6), 9900e6 + 100e6);
        assertEq(_loan(9900e6), 100e6);

        factory.setCustomFee(address(pool), 1); // 0.01%
        assertEq(_loan(9999e6), 1e6);
    }

    function test_solidly_olderFactoriesWithOneFeePerPoolType() public {
        MockSolidlyPool pool = MockSolidlyPool(factoryV1.createPair(token, address(other), false));
        usdc.mint(address(pool), 1_000_000e6);
        other.mint(address(pool), 1e24);
        pool.sync();
        _add(address(solidlyV1), address(pool), 0);
        assertEq(_loan(9980e6), 20e6); // 0.20%
    }

    function test_solidly_pausedDexLendsNothing() public {
        MockSolidlyPool pool = _solidlyPool(false, 1_000_000e6);
        _add(address(solidly), address(pool), 0);
        factory.setPause(true);
        assertEq(agg.available(token), 0);
        factory.setPause(false);
        assertEq(agg.available(token), 999_000e6);
    }

    function test_solidly_rejectsWhatItCannotServe() public {
        MockSolidlyPool pool = _solidlyPool(false, 1_000_000e6);
        MockSolidlyPool foreign = MockSolidlyPool(factoryV1.createPair(token, address(other), false));
        address v2Pair = _v2Pair(token, 1000e6);

        vm.startPrank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(foreign), "not a pool of this adapter's factory")
        );
        agg.addSource(token, address(solidly), address(foreign), 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, v2Pair, "not a pool of this adapter's factory")
        );
        agg.addSource(token, address(solidly), v2Pair, 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(pool), "pool does not hold this token")
        );
        agg.addSource(address(usdt), address(solidly), address(pool), 0);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(0xdead), "no contract at address"));
        new SolidlyAdapter(address(agg), address(0xdead));
    }

    // =========================================================================
    // Algebra pools
    // =========================================================================

    function test_algebra_chargesThePoolsCurrentFee() public {
        MockAlgebraPool pool = _algebraPool(1_000_000e6);
        _add(address(algebra), address(pool), 0);
        assertEq(agg.available(token), 999_000e6);

        assertEq(_loan(100_000e6), 50e6); // 500 ppm
        pool.setFee(888);
        assertEq(_loan(1_000_003), 889); // rounds up, like the pool
        pool.setFee(60_000);
        assertEq(_loan(100_000e6), 6000e6);
        assertEq(_loan(1), 1);
        assertEq(usdc.balanceOf(address(pool)), 1_000_000e6 + 50e6 + 889 + 6000e6 + 1);
    }

    function test_algebra_fixedFlashFee() public {
        MockAlgebraPool pool = _algebraPool(1_000_000e6);
        pool.setFixedFlashFee(100);
        pool.setFee(3000); // the swap fee is something else entirely
        _add(address(algebra), address(pool), 100);
        assertEq(_loan(100_000e6), 10e6);
        pool.setFee(10);
        assertEq(_loan(100_000e6), 10e6);
    }

    /// Told the wrong kind of fee, the adapter refuses to pay more than was
    /// planned rather than take it from somewhere.
    function test_algebra_wrongFeeSettingFailsSafely() public {
        MockAlgebraPool pool = _algebraPool(1_000_000e6);
        pool.setFee(3000);
        _add(address(algebra), address(pool), 100); // but this pool charges its swap fee
        _fundStrategy(token, 300e6);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.FeeTooHigh.selector, 300e6, 10e6));
        agg.borrow1(token, 100_000e6, address(strat), _data(TestStrategy.Mode.Repay));
    }

    function test_algebra_noLiquidityInRangeLendsNothing() public {
        MockAlgebraPool pool = _algebraPool(1_000_000e6);
        _add(address(algebra), address(pool), 0);
        pool.setLiquidity(0);
        assertEq(agg.available(token), 0);
    }

    function test_algebra_rejectsWhatItCannotServe() public {
        MockAlgebraPool pool = _algebraPool(1_000_000e6);
        (address v3Pool,) = _v3Pool(token, 500, 1e12);

        vm.startPrank(owner);
        // a Uniswap V3 pool has no globalState()
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, v3Pool, "not an Algebra pool"));
        agg.addSource(token, address(algebra), v3Pool, 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(pool), "pool does not hold this token")
        );
        agg.addSource(address(usdt), address(algebra), address(pool), 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(pool), "fee must be below 1000000 ppm")
        );
        agg.addSource(token, address(algebra), address(pool), 1_000_000);
        // and the Uniswap V3 adapter does not take an Algebra pool by default
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(pool), "not a V3 pool"));
        agg.addSource(token, address(v3), address(pool), 0);
        vm.stopPrank();
    }

    // =========================================================================
    // PancakeSwap Infinity
    // =========================================================================

    function test_pancakeInfinity() public {
        MockInfinityVault vault = new MockInfinityVault();
        usdc.mint(address(vault), 5_000_000e6);
        _add(address(infinity), address(vault), 0);
        assertEq(agg.available(token), 5_000_000e6);

        assertEq(_loan(5_000_000e6), 0);
        assertEq(_loan(1), 0);
        assertEq(usdc.balanceOf(address(vault)), 5_000_000e6);
        assertEq(usdc.balanceOf(address(infinity)), 0);
        assertEq(vault.getLocker(), address(0), "vault is locked again");
    }

    function test_pancakeInfinity_usdtStyleToken() public {
        MockInfinityVault vault = new MockInfinityVault();
        usdt.mint(address(vault), 1_000_000e6);
        vm.prank(owner);
        agg.addSource(address(usdt), address(infinity), address(vault), 0);
        for (uint256 i; i < 2; ++i) {
            agg.borrow1(address(usdt), 400_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        }
        assertEq(usdt.balanceOf(address(vault)), 1_000_000e6);
    }

    function test_pancakeInfinity_rejectsWhatItCannotServe() public {
        vm.startPrank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(usdc), "not a PancakeSwap Infinity vault")
        );
        agg.addSource(token, address(infinity), address(usdc), 0);
        vm.stopPrank();
    }

    // =========================================================================
    // Newer versions and other variants
    // =========================================================================

    /// A Uniswap V3 fork whose fee moves (Slipstream, Shadow): the V3 adapter
    /// asks the pool for every loan.
    function test_uniswapV3_feeIsReadForEveryLoan() public {
        MockDynamicFeeV3Pool pool = new MockDynamicFeeV3Pool(token, address(other));
        usdc.mint(address(pool), 1_000_000e6);
        _addV3(token, address(pool));
        assertEq(_loan(100_000e6), 30e6); // 300 ppm
        pool.setFee(216);
        assertEq(_loan(1_000_003), 217);
        pool.setFee(20_000);
        assertEq(_loan(100_000e6), 2000e6);

        // a fixed fee can still be forced, and a too-low one fails safely
        vm.prank(owner);
        agg.removeSource(token, address(pool));
        _add(address(v3), address(pool), 500);
        _fundStrategy(token, 2000e6);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.FeeTooHigh.selector, 2000e6, 50e6));
        agg.borrow1(token, 100_000e6, address(strat), _data(TestStrategy.Mode.Repay));
    }

    /// Algebra Integral: recognised by its fee(), charged its flat 0.01%
    /// whatever the swap fee is doing.
    function test_algebra_integralIsRecognised() public {
        MockAlgebraIntegralPool pool = new MockAlgebraIntegralPool(token, address(other));
        usdc.mint(address(pool), 1_000_000e6);
        pool.setFee(3060);
        _add(address(algebra), address(pool), 0);
        assertEq(_loan(100_000e6), 10e6);
        pool.setFee(15);
        assertEq(_loan(100_000e6), 10e6);
        assertEq(_loan(1_000_003), 101);
    }

    function test_solidly_equalizerStyleFee() public {
        MockEqualizerFactory eqFactory = new MockEqualizerFactory();
        SolidlyAdapter eq = new SolidlyAdapter(address(agg), address(eqFactory));
        MockSolidlyPool pool = MockSolidlyPool(eqFactory.createPair(token, address(other), false));
        usdc.mint(address(pool), 1_000_000e6);
        other.mint(address(pool), 1e24);
        pool.sync();
        _add(address(eq), address(pool), 0);

        assertEq(_loan(600_000e6), 100_016_670); // 1/6000 of what comes back
        eqFactory.setRealFee(3e15); // 0.3%
        assertEq(_loan(99_700e6), 300e6);
        assertGe(usdc.balanceOf(address(pool)), 1_000_000e6);
    }

    function test_solidly_ramsesStyleIsRefused() public {
        MockRamsesFactory ramses = new MockRamsesFactory();
        SolidlyAdapter adapter = new SolidlyAdapter(address(agg), address(ramses));
        address pool = ramses.createPair(token, address(other), false);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pool, "Ramses-style pairs are not supported"));
        vm.prank(owner);
        agg.addSource(token, address(adapter), pool, 0);
    }

    function test_eulerV2() public {
        EulerV2Adapter euler = new EulerV2Adapter(address(agg));
        MockEulerVault vault = new MockEulerVault(token);
        MockEulerVault usdtVault = new MockEulerVault(address(usdt));
        usdc.mint(address(vault), 3_000_000e6);
        usdt.mint(address(usdtVault), 1_000_000e6);
        _add(address(euler), address(vault), 0);
        vm.prank(owner);
        agg.addSource(address(usdt), address(euler), address(usdtVault), 0);

        assertEq(agg.available(token), 3_000_000e6);
        assertEq(_loan(3_000_000e6), 0);
        assertEq(_loan(1), 0);
        assertEq(usdc.balanceOf(address(vault)), 3_000_000e6);
        assertEq(usdc.balanceOf(address(euler)), 0);
        agg.borrow1(address(usdt), 1_000_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdt.balanceOf(address(usdtVault)), 1_000_000e6);

        // flash loans switched off by the vault's governor
        vault.setHookConfig(address(0), 1 << 12);
        assertEq(agg.available(token), 0);
        vault.setHookConfig(address(0), (1 << 6) | (1 << 2)); // other operations hooked: still lends
        assertEq(agg.available(token), 3_000_000e6);

        vm.startPrank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(usdtVault), "vault does not hold this token")
        );
        agg.addSource(token, address(euler), address(usdtVault), 0);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(usdc), "not an Euler V2 vault"));
        agg.addSource(token, address(euler), address(usdc), 0);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        euler.onFlashLoan(abi.encode(token, uint256(1), uint256(0), bytes("")));
    }

    function test_bancorV3() public {
        MockBancorVault vault = new MockBancorVault();
        MockBancorSettings settings = new MockBancorSettings();
        MockBancorNetwork network = new MockBancorNetwork(vault, settings);
        vault.setNetwork(address(network));
        settings.whitelist(token, true);
        settings.whitelist(address(usdt), true);
        usdc.mint(address(vault), 2_000_000e6);
        usdt.mint(address(vault), 1_000_000e6);
        BancorV3Adapter bancor = new BancorV3Adapter(address(agg), address(network), address(vault), address(settings));
        _add(address(bancor), address(network), 0);
        vm.prank(owner);
        agg.addSource(address(usdt), address(bancor), address(network), 0);

        assertEq(agg.available(token), 2_000_000e6);
        assertEq(_loan(2_000_000e6), 0);
        settings.setFlashLoanFeePPM(token, 900);
        assertEq(_loan(1_000_003), 900); // rounds down
        assertEq(_loan(1111), 0);
        assertEq(_loan(1_000_000e6), 900e6);
        assertEq(usdc.balanceOf(address(vault)), 2_000_000e6 + 900 + 900e6, "everything is back in the vault");
        assertEq(usdc.balanceOf(address(network)), 0);
        assertEq(usdc.balanceOf(address(bancor)), 0);
        agg.borrow1(address(usdt), 1_000_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdt.balanceOf(address(vault)), 1_000_000e6);

        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(vault), "not this adapter's Bancor network")
        );
        vm.prank(owner);
        agg.addSource(address(weth1), address(bancor), address(vault), 0);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        bancor.onFlashLoan(address(this), token, 1, 0, abi.encode(token, uint256(1), uint256(0), bytes("")));
        // the real network, asked by a stranger to lend to the adapter
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(network)));
        network.flashLoan(token, 1000e6, address(bancor), abi.encode(token, uint256(1000e6), uint256(0), bytes("")));
        assertEq(usdc.balanceOf(address(vault)), 2_000_000e6 + 900 + 900e6);
    }

    // =========================================================================
    // All three, together and under attack
    // =========================================================================

    function test_oneLoanAcrossTheNewProtocols() public {
        MockInfinityVault vault = new MockInfinityVault();
        usdc.mint(address(vault), 500_000e6);
        MockAlgebraPool aPool = _algebraPool(1_000_000e6);
        MockSolidlyPool sPool = _solidlyPool(true, 1_000_000e6);
        address pair = _v2Pair(token, 1_000_000e6);
        _add(address(infinity), address(vault), 0);
        _add(address(algebra), address(aPool), 0); // 0.05%
        _add(address(solidly), address(sPool), 0); // 0.05% and a hair, like any constant-product fee
        _addV2(token, pair); // 0.30%

        uint256 amount = agg.available(token);
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(token, amount);
        assertEq(legs.length, 4);
        assertEq(legs[0].lender, address(vault));
        assertEq(legs[1].lender, address(aPool));
        assertEq(legs[2].lender, address(sPool));
        assertEq(legs[3].lender, pair);

        _loan(amount);
        assertGe(usdc.balanceOf(address(vault)), 500_000e6);
        assertGe(usdc.balanceOf(address(aPool)), 1_000_000e6);
        assertGe(usdc.balanceOf(address(sPool)), 1_000_000e6);
        assertGe(usdc.balanceOf(pair), 1_000_000e6);
    }

    /// Nobody but the lender being borrowed from, mid-loan, can make these
    /// adapters act — neither a stranger nor the real lender pointed at them.
    function test_forgedCallbacksAreRejected() public {
        MockInfinityVault vault = new MockInfinityVault();
        usdc.mint(address(vault), 500_000e6);
        MockAlgebraPool aPool = _algebraPool(1_000_000e6);
        MockSolidlyPool sPool = _solidlyPool(false, 1_000_000e6);
        _add(address(infinity), address(vault), 0);
        _add(address(algebra), address(aPool), 0);
        _add(address(solidly), address(sPool), 0);

        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(token, 1000e6);
        bytes memory ctx = abi.encode(
            uint256(0), FlashAggregator.Loan(
                address(this), address(strat), One.a(token), One.u(1000e6), One.u(fee), legs, bytes("")
            )
        );
        bytes memory payload = abi.encode(token, uint256(1000e6), uint256(0), ctx);
        bytes memory rejected = abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this));

        vm.expectRevert(rejected);
        infinity.lockAcquired(payload);
        vm.expectRevert(rejected);
        algebra.algebraFlashCallback(0, 0, payload);
        vm.expectRevert(rejected);
        solidly.hook(address(this), 1000e6, 0, payload);
        (bool ok, bytes memory ret) =
            address(solidly).call(abi.encodeWithSignature("renamedCall(address,uint256,uint256,bytes)", address(this), 1000e6, 0, payload));
        assertFalse(ok);
        assertEq(ret, rejected);

        // the real pool, told to send its tokens and its callback to the adapter
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(sPool)));
        sPool.swap(1000e6, 0, address(solidly), payload);
        assertEq(usdc.balanceOf(address(sPool)), 1_000_000e6);

        // and from inside a running loan
        ScriptedStrategy evil = new ScriptedStrategy();
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](5);
        c[0] = ScriptedStrategy.Call(address(infinity), 0, abi.encodeCall(infinity.lockAcquired, (payload)), false);
        c[1] = ScriptedStrategy.Call(address(algebra), 0, abi.encodeCall(algebra.algebraFlashCallback, (0, 0, payload)), false);
        c[2] = ScriptedStrategy.Call(address(solidly), 0, abi.encodeCall(solidly.hook, (address(evil), 1, 0, payload)), false);
        c[3] = ScriptedStrategy.Call(address(vault), 0, abi.encodeWithSignature("take(address,address,uint256)", token, address(evil), 1e6), false);
        c[4] = ScriptedStrategy.Call(token, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), 1000e6), true);
        // taking extra from the open vault succeeds as a call, and sinks the loan
        vm.expectRevert(MockInfinityVault.CurrencyNotSettled.selector);
        agg.borrow1(token, 1000e6, address(evil), abi.encode(c));

        c[3] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.onLoan, (address(evil), ctx)), false);
        agg.borrow1(token, 1000e6, address(evil), abi.encode(c));
        for (uint256 i; i < 4; ++i) {
            assertFalse(evil.succeeded(i), "a forged call went through during a loan");
        }
        assertEq(usdc.balanceOf(address(evil)), 0);
        assertEq(usdc.balanceOf(address(vault)), 500_000e6);
    }
}
