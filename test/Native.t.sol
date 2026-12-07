// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {Protocols} from "./Protocols.t.sol";
import {Several} from "./Several.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {BancorV3Adapter} from "../src/adapters/BancorV3Adapter.sol";
import {SolidlyAdapter} from "../src/adapters/SolidlyAdapter.sol";
import {AlgebraAdapter} from "../src/adapters/AlgebraAdapter.sol";
import {EulerV2Adapter} from "../src/adapters/EulerV2Adapter.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {One} from "./mocks/One.sol";
import {
    MockInfinityVault,
    MockBancorVault,
    MockBancorSettings,
    MockBancorNetwork,
    MockSolidlyFactory,
    MockSolidlyPool,
    MockAlgebraPool,
    MockEulerVault,
    BANCOR_ETH
} from "./mocks/MoreLenders.sol";

using One for FlashAggregator;

/// Native ETH borrowed from the lenders that hold it as it is (Uniswap V4,
/// PancakeSwap Infinity, Bancor V3), mixed with WETH that is unwrapped.
///
/// A lender of native ETH is a source of address(0). Here:
///   infVault  a PancakeSwap Infinity vault with 50 ETH, free
///   network   a Bancor network whose vault has 30 ETH, at a fee the test sets
///   manager   the real Uniswap V4 PoolManager (Cancun EVM only)
/// and the wrapped books:
///   pool005   real V3 pool, WETH1, 0.05%
///   pairW1    real V2 pair, 100 WETH1
///   pairW2    real V2 pair, 60 WETH2
contract NativeTest is Protocols, Several {
    address internal constant NATIVE = address(0);

    address internal w1;
    address internal w2;
    address internal pool005;
    uint256 internal held005;
    address internal pairW1;
    address internal pairW2;

    PancakeInfinityAdapter internal infinity;
    MockInfinityVault internal infVault;
    BancorV3Adapter internal bancor;
    MockBancorVault internal bancorVault;
    MockBancorSettings internal bancorSettings;
    MockBancorNetwork internal network;

    event SourceAdded(address indexed token, address indexed lender, address indexed adapter, uint96 param);

    function setUp() public override(Protocols, Base) {
        Protocols.setUp();
        w1 = address(weth1);
        w2 = address(weth2);

        (pool005, held005) = _v3Pool(w1, 500, 20e18);
        pairW1 = _v2Pair(w1, 100 ether);
        pairW2 = _v2Pair(w2, 60 ether);

        infinity = new PancakeInfinityAdapter(address(agg));
        infVault = new MockInfinityVault();
        vm.deal(address(infVault), 50 ether);

        bancorVault = new MockBancorVault();
        bancorSettings = new MockBancorSettings();
        network = new MockBancorNetwork(bancorVault, bancorSettings);
        bancorVault.setNetwork(address(network));
        bancorSettings.whitelist(BANCOR_ETH, true);
        vm.deal(address(bancorVault), 30 ether);
        bancor = new BancorV3Adapter(address(agg), address(network), address(bancorVault), address(bancorSettings));
    }

    // ---- helpers ------------------------------------------------------------

    function _addNative(address adapter, address lender) internal {
        vm.prank(owner);
        agg.addSource(NATIVE, adapter, lender, 0);
    }

    function _addWrappedBooks() internal {
        _addV3(w1, pool005);
        _addV2(w1, pairW1);
        _addV2(w2, pairW2);
    }

    function _native(uint256 amount) internal returns (FlashAggregator.Leg[] memory legs, uint256 fee) {
        uint256[] memory fees;
        (legs, fees) = _loan(One.a(NATIVE), One.u(amount), _none());
        fee = fees[0];
    }

    /// Bancor's money is in its vault, not in the network that lends it.
    function _holder(address lender, address) internal view override returns (address) {
        return lender == address(network) ? address(bancorVault) : lender;
    }

    // =========================================================================
    // Lenders of native ETH on their own
    // =========================================================================

    /// No WETH registered at all: native ETH still comes straight from a lender
    /// that holds it.
    function test_directOnly_needsNoWrappedToken() public {
        FlashAggregator lone = new FlashAggregator(owner);
        PancakeInfinityAdapter adapter = new PancakeInfinityAdapter(address(lone));
        TestStrategy s = new TestStrategy(address(lone));

        vm.expectRevert(FlashAggregator.NoWrappedNative.selector);
        lone.available(NATIVE);

        vm.prank(owner);
        lone.addSource(NATIVE, address(adapter), address(infVault), 0);
        assertEq(lone.available(NATIVE), 50 ether);
        assertEq(lone.quote1(NATIVE, 50 ether), 50 ether, "free");

        vm.prank(alice);
        lone.borrow1(NATIVE, 50 ether, address(s), _data(TestStrategy.Mode.Repay));
        assertEq(s.lastValue(), 50 ether, "the strategy was handed real ETH");
        assertEq(s.lastToken(), NATIVE);
        assertEq(address(infVault).balance, 50 ether, "the vault has it all back");
        assertEq(address(lone).balance, 0);
        assertEq(address(adapter).balance, 0);
        assertEq(address(s).balance, 0);
    }

    function test_infinity_oneWei_oddAmount_everything() public {
        _addNative(address(infinity), address(infVault));
        (FlashAggregator.Leg[] memory legs,) = _native(1);
        assertEq(legs.length, 1);
        assertEq(legs[0].token, NATIVE, "lent as native ETH, not as a WETH");
        _native(1_000_003);
        _native(50 ether);
        assertEq(address(infVault).balance, 50 ether);
        assertEq(address(infinity).balance, 0, "the adapter keeps nothing");
    }

    /// A lender of native ETH that charges: the fee is paid in ETH, to where
    /// the lender keeps its money.
    function test_bancor_feeIsPaidInETH() public {
        _addNative(address(bancor), address(network));
        bancorSettings.setFlashLoanFeePPM(BANCOR_ETH, 2000); // 0.2%
        assertEq(agg.quote1(NATIVE, 30 ether), 30.06 ether);

        (, uint256 fee) = _native(30 ether);
        assertEq(fee, 0.06 ether);
        assertEq(address(bancorVault).balance, 30.06 ether, "the vault earned the fee");
        (, fee) = _native(1_000_003);
        assertEq(fee, 2000, "rounded down, as Bancor does");
        assertEq(address(network).balance, 0);
        assertEq(address(bancor).balance, 0);
    }

    /// The real Uniswap V4 PoolManager lending the ETH it holds.
    function test_uniswapV4_lendsItsNativeETH() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        vm.deal(manager, 500 ether);
        _addNative(address(v4), manager);
        assertEq(agg.available(NATIVE), 500 ether);

        (FlashAggregator.Leg[] memory legs, uint256 fee) = _native(1);
        assertEq(legs[0].token, NATIVE);
        assertEq(fee, 0);
        _native(1_000_003);
        _native(500 ether);
        assertEq(manager.balance, 500 ether, "the PoolManager has it all back");
        assertEq(address(v4).balance, 0, "the adapter keeps nothing");
    }

    /// The PoolManager lends a token or its ETH in a loan, not both: it is one
    /// lender, and a lender is used once.
    function test_uniswapV4_tokenOrNativeNotBoth() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        vm.deal(manager, 500 ether);
        _addNative(address(v4), manager);
        _add(address(v4), manager); // USDC

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, NATIVE, 1 ether, 0));
        agg.plan(_l(token, NATIVE), _n(1_000e6, 1 ether));

        // with somewhere else to get the ETH, both go through
        _addNative(address(infinity), address(infVault));
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(token, NATIVE), _n(1_000e6, 1 ether), _none());
        assertEq(legs[0].lender, manager);
        assertEq(legs[1].lender, address(infVault));
    }

    // =========================================================================
    // The mix: native lenders and unwrapped WETH in one loan
    // =========================================================================

    /// 60 ETH: 50 straight from the free vault, the rest borrowed as WETH and
    /// unwrapped. Only the WETH part is unwrapped and wrapped again.
    function test_mix_directFirstThenUnwrappedWETH() public {
        _addNative(address(infinity), address(infVault));
        _addWrappedBooks();
        uint256 wrappedPart = 10 ether;
        uint256 feePart = (wrappedPart * 500 + 999_999) / 1_000_000;

        vm.expectCall(w1, abi.encodeWithSignature("withdraw(uint256)", wrappedPart), 1);
        vm.expectCall(w1, feePart + wrappedPart, abi.encodeWithSignature("deposit()"), 1);
        (FlashAggregator.Leg[] memory legs, uint256 fee) = _native(50 ether + wrappedPart);

        assertEq(legs.length, 2);
        assertEq(legs[0].lender, address(infVault), "the free lender of native ETH first");
        assertEq(legs[0].token, NATIVE);
        assertEq(legs[0].amount, 50 ether);
        assertEq(legs[1].lender, pool005, "then the cheapest WETH");
        assertEq(legs[1].token, w1);
        assertEq(legs[1].amount, wrappedPart);
        assertEq(fee, feePart, "only the WETH part costs anything");
        assertEq(strat.lastValue(), 60 ether, "the strategy got one sum of ETH");
    }

    /// Everything there is: both native lenders, both WETHs.
    function test_mix_everything() public {
        _addNative(address(infinity), address(infVault));
        _addNative(address(bancor), address(network));
        _addWrappedBooks();
        uint256 all = agg.available(NATIVE);
        assertEq(all, 50 ether + 30 ether + agg.available(w1) + agg.available(w2));

        (FlashAggregator.Leg[] memory legs,) = _native(all);
        assertEq(legs.length, 5);
        uint256 direct;
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].token == NATIVE) direct += legs[i].amount;
        }
        assertEq(direct, 80 ether, "80 ETH never touched a WETH contract");
    }

    /// Cheapest first counts for native lenders too: one that charges 1% comes
    /// after the WETH pools that charge less.
    function test_mix_aNativeLenderThatChargesComesAfterCheaperWETH() public {
        bancorSettings.setFlashLoanFeePPM(BANCOR_ETH, 10_000); // 1%
        _addNative(address(bancor), address(network));
        _addWrappedBooks();

        (FlashAggregator.Leg[] memory legs,) = agg.plan1(NATIVE, agg.available(NATIVE));
        assertEq(legs.length, 4);
        assertEq(legs[0].lender, pool005, "0.05%");
        assertEq(legs[3].lender, address(network), "1%, last");
        assertEq(legs[3].token, NATIVE);
        assertEq(legs[3].fee, 0.3 ether);

        // a loan the WETH pools can cover never reaches it
        (legs,) = _native(5 ether);
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, pool005);
        _native(agg.available(NATIVE));
    }

    /// Between free lenders, the one that holds native ETH itself goes first
    /// when it can cover the loan as well as the others: nothing to unwrap.
    /// When it cannot, the bigger lender still wins, so the loan stays in one piece.
    function test_mix_onATieNativeETHGoesFirstIfItCoversTheLoan() public {
        _give(w1, morpho, 300 ether); // free, and six times bigger than the vault
        vm.prank(owner);
        agg.addSource(w1, address(morphoAdapter), morpho, 0);
        _addNative(address(infinity), address(infVault));

        (FlashAggregator.Leg[] memory legs,) = _native(10 ether);
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, address(infVault), "straight as ETH");
        (legs,) = _native(50 ether);
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, address(infVault), "all the vault has");

        (legs,) = _native(50 ether + 1);
        assertEq(legs.length, 1, "one lender, not two");
        assertEq(legs[0].lender, morpho);
        assertEq(legs[0].token, w1);

        (legs,) = _native(320 ether);
        assertEq(legs.length, 2);
        assertEq(legs[0].lender, morpho, "the bigger one first");
        assertEq(legs[1].lender, address(infVault));
        assertEq(legs[1].amount, 20 ether);
    }

    /// A lender registered for native ETH and for a WETH is still one lender:
    /// a native loan uses it once.
    function test_mix_lenderOfNativeAndOfWETH_isUsedOnce() public {
        _give(w1, address(infVault), 30 ether);
        _addNative(address(infinity), address(infVault));
        vm.prank(owner);
        agg.addSource(w1, address(infinity), address(infVault), 0);

        assertEq(agg.available(w1), 30 ether);
        assertEq(agg.available(NATIVE), 50 ether, "its ETH or its WETH, the bigger of the two");
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, NATIVE, 50 ether + 1, 50 ether)
        );
        agg.plan1(NATIVE, 50 ether + 1);
        (FlashAggregator.Leg[] memory legs,) = _native(50 ether);
        assertEq(legs.length, 1);
        assertEq(legs[0].token, NATIVE);

        // WETH and native together: whichever is listed first gets the vault
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, NATIVE, 1 ether, 0));
        agg.plan(_l(w1, NATIVE), _n(1 ether, 1 ether));
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, 1 ether, 0));
        agg.plan(_l(NATIVE, w1), _n(1 ether, 1 ether));

        _addV2(w1, pairW1);
        (legs,) = _loan(_l(NATIVE, w1), _n(50 ether, 20 ether), _none());
        assertEq(legs[0].lender, address(infVault));
        assertEq(legs[0].token, NATIVE);
        assertEq(legs[1].lender, pairW1);
    }

    function test_mix_skippingTheNativeLender() public {
        _addNative(address(infinity), address(infVault));
        _addWrappedBooks();
        (FlashAggregator.Leg[] memory legs,) = _loan(One.a(NATIVE), One.u(30 ether), _skip1(address(infVault)));
        for (uint256 i; i < legs.length; ++i) {
            assertTrue(legs[i].token != NATIVE, "nothing straight from the skipped vault");
        }
        assertEq(agg.availableWith(NATIVE, _skip1(address(infVault))), agg.available(NATIVE) - 50 ether);
    }

    /// Borrowing a WETH never draws on the lenders of native ETH.
    function test_wethLoansDoNotUseNativeLenders() public {
        _addNative(address(infinity), address(infVault));
        _addWrappedBooks();
        uint256 all = agg.available(w1);
        (FlashAggregator.Leg[] memory legs,) = _loan(One.a(w1), One.u(all), _none());
        for (uint256 i; i < legs.length; ++i) assertEq(legs[i].token, w1);
        assertEq(address(infVault).balance, 50 ether);
    }

    /// Tokens, a WETH and native ETH (part straight, part unwrapped) in one loan.
    function test_mix_withTokensInOneLoan() public {
        _addEverything(); // USDC lenders
        _addNative(address(infinity), address(infVault));
        _addNative(address(bancor), address(network));
        _addWrappedBooks();

        (FlashAggregator.Leg[] memory legs,) =
            _loan(_l(token, NATIVE, w1), _n(1_000_000e6, 95 ether, 40 ether), _none());
        uint256 direct;
        uint256 unwrapped;
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].index != 1) continue;
            if (legs[i].token == NATIVE) direct += legs[i].amount;
            else unwrapped += legs[i].amount;
        }
        assertEq(direct, 80 ether);
        assertEq(unwrapped, 15 ether);
    }

    function testFuzz_mix(uint256 amount, uint32 feePpm, bool withBancor) public {
        _addNative(address(infinity), address(infVault));
        if (withBancor) {
            bancorSettings.setFlashLoanFeePPM(BANCOR_ETH, uint32(bound(feePpm, 0, 20_000)));
            _addNative(address(bancor), address(network));
        }
        _addWrappedBooks();
        amount = bound(amount, 1, agg.available(NATIVE));
        _native(amount);
        _native(1);
    }

    // =========================================================================
    // A strategy that does not pay
    // =========================================================================

    function test_shortByOneWei_everythingIsUndone() public {
        _addNative(address(infinity), address(infVault));
        _addNative(address(bancor), address(network));
        _addWrappedBooks();
        uint256 amount = 90 ether;
        uint256 fee = agg.quote1(NATIVE, amount) - amount;
        _fundStrategy(NATIVE, fee);
        uint256 poolHad = _bal(w1, pool005);

        vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
        vm.prank(alice);
        agg.borrow1(NATIVE, amount, address(strat), _data(TestStrategy.Mode.Short));
        vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
        vm.prank(alice);
        agg.borrow1(NATIVE, amount, address(strat), _data(TestStrategy.Mode.Keep));

        assertEq(address(infVault).balance, 50 ether);
        assertEq(address(bancorVault).balance, 30 ether);
        assertEq(_bal(w1, pool005), poolHad);
        assertEq(address(strat).balance, fee);

        vm.prank(alice);
        agg.borrow1(NATIVE, amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(address(strat).balance, 0, "the next loan works");
    }

    /// ETH lying in the aggregator cannot pay a strategy's debt, and an honest
    /// loan leaves it exactly where it was.
    function test_ethLyingInTheAggregatorPaysForNobody() public {
        _addNative(address(infinity), address(infVault));
        vm.deal(address(agg), 5 ether);

        vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
        agg.borrow1(NATIVE, 10 ether, address(strat), _data(TestStrategy.Mode.Short));
        vm.expectPartialRevert(FlashAggregator.StrategyDidNotRepay.selector);
        agg.borrow1(NATIVE, 10 ether, address(strat), _data(TestStrategy.Mode.Keep));

        agg.borrow1(NATIVE, 10 ether, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(address(agg).balance, 5 ether);
        assertEq(address(infVault).balance, 50 ether);
    }

    function test_reenteringDuringANativeLoan() public {
        _addNative(address(infinity), address(infVault));
        vm.expectRevert(FlashAggregator.Busy.selector);
        agg.borrow1(NATIVE, 1 ether, address(strat), _data(TestStrategy.Mode.Reenter));
    }

    // =========================================================================
    // Callbacks and stray ETH
    // =========================================================================

    function test_forgedCallbacksAreRejected() public {
        _addNative(address(infinity), address(infVault));
        _addNative(address(bancor), address(network));
        bytes memory data = abi.encode(NATIVE, uint256(1 ether), uint256(0), bytes(""));

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        infinity.lockAcquired(data);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        bancor.onFlashLoan(address(this), BANCOR_ETH, 1 ether, 0, data);
        // the real lenders, asked by a stranger to lend to the adapter
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(network)));
        network.flashLoan(BANCOR_ETH, 1 ether, address(bancor), data);
        vm.expectRevert(BaseAdapter.NotCore.selector);
        infinity.borrow(address(infVault), NATIVE, 0, 1 ether, 0, "");

        assertEq(address(infVault).balance, 50 ether);
        assertEq(address(bancorVault).balance, 30 ether);
    }

    /// ETH sent to an adapter by anyone stays there, changes no loan, and the
    /// owner can take it out.
    function test_ethSentToAnAdapter() public {
        _addNative(address(infinity), address(infVault));
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(infinity).call{value: 1 ether}("");
        assertTrue(ok);

        agg.borrow1(NATIVE, 50 ether, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(address(infinity).balance, 1 ether, "untouched by the loan");
        assertEq(address(infVault).balance, 50 ether);

        vm.expectRevert(BaseAdapter.NotCoreOwner.selector);
        infinity.rescue(NATIVE, alice, 1 ether);
        vm.prank(owner);
        infinity.rescue(NATIVE, alice, 1 ether);
        assertEq(alice.balance, 1 ether);
    }

    // =========================================================================
    // Registry
    // =========================================================================

    function test_registry() public {
        assertEq(agg.sourceCount(NATIVE), 0);
        vm.expectEmit(true, true, true, true);
        emit SourceAdded(NATIVE, address(infVault), address(infinity), 0);
        _addNative(address(infinity), address(infVault));
        _addNative(address(bancor), address(network));

        FlashAggregator.Source[] memory list = agg.sources(NATIVE);
        assertEq(list.length, 2);
        assertEq(list[0].lender, address(infVault));
        assertEq(list[1].adapter, address(bancor));
        assertFalse(agg.isToken(NATIVE), "native is not a listed token");

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.SourceExists.selector, NATIVE, address(infVault)));
        vm.prank(owner);
        agg.addSource(NATIVE, address(infinity), address(infVault), 0);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.addSource(NATIVE, address(infinity), address(1234), 0);
        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        vm.prank(owner);
        agg.addToken(NATIVE, true);

        vm.prank(owner);
        agg.removeSource(NATIVE, address(infVault));
        assertEq(agg.sourceCount(NATIVE), 1);
        assertEq(agg.available(NATIVE), 30 ether);
    }

    /// Dust in a lender of native ETH is ignored the same way as dust in a pool.
    function test_minLiquidity() public {
        MockInfinityVault dusty = new MockInfinityVault();
        vm.deal(address(dusty), 1);
        _addNative(address(infinity), address(infVault));
        _addNative(address(infinity), address(dusty));
        assertEq(agg.available(NATIVE), 50 ether + 1);
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(NATIVE, 50 ether + 1);
        assertEq(legs.length, 2);

        vm.prank(owner);
        agg.setMinLiquidity(NATIVE, 1 ether);
        assertEq(agg.available(NATIVE), 50 ether);
    }

    /// Only an adapter whose lender really holds native ETH accepts being
    /// registered for it.
    function test_adaptersThatCannotLendNativeRefuseIt() public {
        _addEverything();
        MockERC20 other = new MockERC20("OTHER", 18);
        MockSolidlyFactory factory = new MockSolidlyFactory();
        address solidlyPool = factory.createPool(w1, address(other), false);
        address algebraPool = address(new MockAlgebraPool(w1, address(other)));
        address eulerVault = address(new MockEulerVault(w1));

        address[10] memory adapters = [
            address(v2),
            address(v3),
            address(bal2),
            address(bal3),
            address(aave),
            address(erc3156),
            address(morphoAdapter),
            address(new SolidlyAdapter(address(agg), address(factory))),
            address(new AlgebraAdapter(address(agg))),
            address(new EulerV2Adapter(address(agg)))
        ];
        address[10] memory lenders = [
            pairW1,
            pool005,
            vault2,
            address(vault3),
            address(aavePool),
            address(lender3156),
            morpho,
            solidlyPool,
            algebraPool,
            eulerVault
        ];
        for (uint256 i; i < adapters.length; ++i) {
            vm.prank(owner);
            (bool ok,) = address(agg).call(
                abi.encodeCall(FlashAggregator.addSource, (NATIVE, adapters[i], lenders[i], 0))
            );
            assertFalse(ok, string.concat("adapter ", vm.toString(i), " accepted native ETH"));
        }
        assertEq(agg.sourceCount(NATIVE), 0);
    }
}
