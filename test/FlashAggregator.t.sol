// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base, IV2Factory, IV3Factory, IV2PairLike} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {SafeToken} from "../src/libraries/SafeToken.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {SilentPair, BrokenLender, RogueAdapter} from "./mocks/Lenders.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {One, OneLoanStrategy} from "./mocks/One.sol";

using One for FlashAggregator;

/// The aggregator against real Uniswap V2 pairs and V3 pools.
contract FlashAggregatorTest is Base {
    // WETH1 book, cheapest first
    address internal pool005; // V3 0.05%
    address internal pool030; // V3 0.30%
    address internal pairBig; // V2 0.30%, 100 WETH1
    address internal pairSmall; // V2 0.30%, 40 WETH1
    uint256 internal held005;
    uint256 internal held030;

    // WETH2 book
    address internal pool001w2; // V3 0.01%
    address internal pairW2; // V2 0.30%, 60 WETH2
    uint256 internal held001w2;

    function setUp() public override {
        super.setUp();
        address w1 = address(weth1);
        address w2 = address(weth2);

        pairSmall = _v2Pair(w1, 40 ether);
        pairBig = _v2Pair(w1, 100 ether);
        (pool030, held030) = _v3Pool(w1, 3000, 30e18);
        (pool005, held005) = _v3Pool(w1, 500, 20e18);
        // registered in a deliberately bad order: sorting is the aggregator's job
        _addV2(w1, pairSmall);
        _addV3(w1, pool030);
        _addV2(w1, pairBig);
        _addV3(w1, pool005);

        pairW2 = _v2Pair(w2, 60 ether);
        (pool001w2, held001w2) = _v3Pool(w2, 100, 25e18);
        _addV2(w2, pairW2);
        _addV3(w2, pool001w2);
    }

    // ---- fee maths, restated independently of the contracts -----------------

    function _v3Fee(uint256 amount, uint256 ppm) internal pure returns (uint256) {
        return (amount * ppm + 999_999) / 1_000_000;
    }

    function _v2Fee(uint256 amount) internal pure returns (uint256) {
        return (amount * 1000 + 996) / 997 - amount;
    }

    function _cap(uint256 held) internal pure returns (uint256) {
        return (held * 999) / 1000;
    }

    // =========================================================================
    // Borrowing one token
    // =========================================================================

    function test_borrow_usesCheapestSourceOnly() public {
        address w1 = address(weth1);
        uint256 amount = 1 ether;
        uint256 fee = _v3Fee(amount, 500);
        _fundStrategy(w1, fee);

        assertEq(agg.quote1(w1, amount), amount + fee, "quote");

        vm.prank(alice);
        agg.borrow1(w1, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.lastInitiator(), alice, "initiator");
        assertEq(strat.lastToken(), w1);
        assertEq(strat.lastAmount(), amount);
        assertEq(strat.lastFee(), fee);
        assertEq(strat.balanceDuringLoan(), amount + fee, "strategy held the whole loan");
        assertEq(_bal(w1, address(strat)), 0, "strategy paid exactly the fee");
        assertEq(_bal(w1, pool005), held005 + fee, "lender earned its fee");
        assertEq(_bal(w1, address(agg)), 0, "aggregator keeps nothing");
        assertEq(_bal(w1, address(v3)), 0, "adapter keeps nothing");
    }

    function test_borrow_splitsAcrossSourcesCheapestFirst() public {
        address w1 = address(weth1);
        uint256 a0 = _cap(held005);
        uint256 a1 = _cap(held030);
        uint256 a2 = 99.9 ether; // 99.9% of the 100 WETH pair
        uint256 a3 = 5 ether;
        uint256 amount = a0 + a1 + a2 + a3;

        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(w1, amount);
        assertEq(legs.length, 4);
        assertEq(legs[0].lender, pool005, "0.05% V3 first");
        assertEq(legs[1].lender, pool030, "0.30% V3 before 0.30% V2 (really 0.3009%)");
        assertEq(legs[2].lender, pairBig, "bigger V2 pair before smaller on a tie");
        assertEq(legs[3].lender, pairSmall);
        assertEq(legs[0].amount, a0);
        assertEq(legs[1].amount, a1);
        assertEq(legs[2].amount, a2);
        assertEq(legs[3].amount, a3);
        assertEq(legs[0].fee, _v3Fee(a0, 500));
        assertEq(legs[1].fee, _v3Fee(a1, 3000));
        assertEq(legs[2].fee, _v2Fee(a2));
        assertEq(legs[3].fee, _v2Fee(a3));
        assertEq(totalFee, legs[0].fee + legs[1].fee + legs[2].fee + legs[3].fee);

        _fundStrategy(w1, totalFee);
        agg.borrow1(w1, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.balanceDuringLoan(), amount + totalFee, "whole amount in hand at once");
        assertEq(_bal(w1, pool005), held005 + legs[0].fee);
        assertEq(_bal(w1, pool030), held030 + legs[1].fee);
        assertEq(_bal(w1, pairBig), 100 ether + legs[2].fee);
        assertEq(_bal(w1, pairSmall), 40 ether + legs[3].fee);
        assertEq(_bal(w1, address(strat)), 0);
        assertEq(_bal(w1, address(agg)), 0);
        assertEq(_bal(w1, address(v2)), 0);
        assertEq(_bal(w1, address(v3)), 0);
    }

    function test_available_isSumOfAllSources() public view {
        assertEq(agg.available(address(weth1)), _cap(held005) + _cap(held030) + 99.9 ether + 39.96 ether);
    }

    function test_borrow_everythingAvailable() public {
        address w1 = address(weth1);
        uint256 amount = agg.available(w1);
        uint256 fee = agg.quote1(w1, amount) - amount;
        _fundStrategy(w1, fee);
        agg.borrow1(w1, amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(_bal(w1, address(strat)), 0);
    }

    function test_borrow_revertsWhenNotEnoughLiquidity() public {
        address w1 = address(weth1);
        uint256 max = agg.available(w1);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, max + 1, max));
        agg.borrow1(w1, max + 1, address(strat), _data(TestStrategy.Mode.Repay));
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, max + 1, max));
        agg.quote1(w1, max + 1);
    }

    function test_borrow_rejectsBadInput() public {
        vm.expectRevert(FlashAggregator.ZeroAmount.selector);
        agg.borrow1(address(weth1), 0, address(strat), "");
        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        agg.borrow1(address(weth1), 1, address(0), "");
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.UnknownToken.selector, address(this)));
        agg.borrow1(address(this), 1, address(strat), "");
    }

    function test_borrow_worksWithUsdtStyleToken() public {
        address t = address(usdt);
        address pair = _v2Pair(t, 500_000e6);
        (address pool, uint256 held) = _v3Pool(t, 500, 300_000e6);
        _addV2(t, pair);
        _addV3(t, pool);

        uint256 amount = _cap(held) + 100_000e6; // needs both
        uint256 fee = agg.quote1(t, amount) - amount;
        _fundStrategy(t, fee);
        agg.borrow1(t, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(_bal(t, address(strat)), 0);
        assertEq(_bal(t, address(agg)), 0);
        assertEq(_bal(t, pool) + _bal(t, pair), held + 500_000e6 + fee);
    }

    // =========================================================================
    // borrowWith: a fee ceiling and a skip list
    // =========================================================================

    function test_borrowWith_maxFeeIsACeiling() public {
        address w1 = address(weth1);
        uint256 fee = _v3Fee(1 ether, 500);
        _fundStrategy(w1, fee);
        bytes memory data = _data(TestStrategy.Mode.Repay);
        address[] memory none = new address[](0);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, w1, fee, fee - 1));
        agg.borrowWith1(w1, 1 ether, address(strat), data, fee - 1, none);

        agg.borrowWith1(w1, 1 ether, address(strat), data, fee, none);
        assertEq(_bal(w1, address(strat)), 0);
    }

    /// The case the ceiling exists for: the cheap liquidity is gone by the time
    /// the transaction runs, and the same call would quietly cost six times more.
    function test_borrowWith_maxFeeCatchesAFeeThatMovedSinceTheQuote() public {
        address w1 = address(weth1);
        uint256 quoted = agg.quote1(w1, 1 ether) - 1 ether; // 0.05% pool
        _fundStrategy(w1, 1 ether);

        vm.etch(pool005, address(new BrokenLender()).code); // cheapest pool disappears

        uint256 now_ = _v3Fee(1 ether, 3000);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, w1, now_, quoted));
        agg.borrowWith1(w1, 1 ether, address(strat), _data(TestStrategy.Mode.Repay), quoted, new address[](0));
    }

    function test_borrowWith_skipsTheListedLenders() public {
        address w1 = address(weth1);
        address[] memory skip = new address[](2);
        skip[0] = pool005; // the two cheapest
        skip[1] = pool030;

        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.planWith1(w1, 120 ether, skip);
        assertEq(legs.length, 2);
        assertEq(legs[0].lender, pairBig);
        assertEq(legs[1].lender, pairSmall);
        assertEq(totalFee, _v2Fee(99.9 ether) + _v2Fee(20.1 ether));

        _fundStrategy(w1, totalFee);
        agg.borrowWith1(w1, 120 ether, address(strat), _data(TestStrategy.Mode.Repay), totalFee, skip);

        assertEq(_bal(w1, pool005), held005, "skipped lender untouched");
        assertEq(_bal(w1, pool030), held030, "skipped lender untouched");
        assertEq(_bal(w1, pairBig), 100 ether + legs[0].fee);
        assertEq(_bal(w1, address(strat)), 0);
    }

    function test_borrowWith_skippedLenderStaysUsableByTheStrategy() public {
        address w1 = address(weth1);
        _fundStrategy(w1, 1 ether);
        address[] memory skip = new address[](1);
        skip[0] = pairBig;
        // The strategy pokes pairBig with a zero-output swap. A locked pair
        // answers "LOCKED"; an unlocked one gets as far as checking the amounts.
        bytes memory swap = abi.encodeWithSelector(IV2PairLike.swap.selector, 0, 0, address(strat), "");
        agg.borrowWith1(
            w1, 80 ether, address(strat), abi.encode(TestStrategy.Mode.Probe, pairBig, swap), type(uint256).max, skip
        );
        assertEq(
            strat.probeRevert(), abi.encodeWithSignature("Error(string)", "UniswapV2: INSUFFICIENT_OUTPUT_AMOUNT")
        );
    }

    function test_borrowWith_skipCountsAgainstLiquidity() public {
        address w1 = address(weth1);
        address[] memory skip = new address[](1);
        skip[0] = pairBig;
        uint256 max = agg.available(w1);
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, max, max - 99.9 ether)
        );
        agg.planWith1(w1, max, skip);
    }

    function test_quoteWith_matchesWhatBorrowWithCharges() public {
        address w1 = address(weth1);
        address[] memory skip = new address[](2);
        skip[0] = pool005;
        skip[1] = pool030;

        (, uint256 planned) = agg.planWith1(w1, 120 ether, skip);
        uint256 repay = agg.quoteWith1(w1, 120 ether, skip);
        assertEq(repay, 120 ether + planned);
        assertGt(repay, agg.quote1(w1, 120 ether), "the skipped lenders were the cheap ones");

        _fundStrategy(w1, planned);
        agg.borrowWith1(w1, 120 ether, address(strat), _data(TestStrategy.Mode.Repay), repay - 120 ether, skip);
        assertEq(_bal(w1, address(strat)), 0, "the strategy paid exactly the quoted fee");
    }

    function test_availableWith_leavesOutTheSkippedLenders() public {
        address w1 = address(weth1);
        address[] memory skip = new address[](1);
        skip[0] = pairBig;

        uint256 all = agg.available(w1);
        uint256 left = agg.availableWith(w1, skip);
        assertEq(left, all - 99.9 ether);

        // Exactly that much can be borrowed with the same list, and not one wei more.
        agg.quoteWith1(w1, left, skip);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, left + 1, left));
        agg.quoteWith1(w1, left + 1, skip);
    }

    function test_withHelpers_anEmptyListChangesNothing() public view {
        address w1 = address(weth1);
        address[] memory none = new address[](0);
        assertEq(agg.quoteWith1(w1, 120 ether, none), agg.quote1(w1, 120 ether));
        assertEq(agg.availableWith(w1, none), agg.available(w1));
        assertEq(agg.quoteWith1(address(0), 120 ether, none), agg.quote1(address(0), 120 ether));
        assertEq(agg.availableWith(address(0), none), agg.available(address(0)));
    }

    function test_withHelpers_unknownSkipEntriesAreIgnored() public view {
        address w1 = address(weth1);
        address[] memory skip = new address[](2);
        skip[0] = address(0xdead);
        skip[1] = address(0);
        assertEq(agg.quoteWith1(w1, 120 ether, skip), agg.quote1(w1, 120 ether));
        assertEq(agg.availableWith(w1, skip), agg.available(w1));
    }

    function test_withHelpers_rejectUnknownTokens() public {
        address[] memory none = new address[](0);
        vm.expectRevert();
        agg.quoteWith1(address(0xbeef), 1 ether, none);
        vm.expectRevert();
        agg.availableWith(address(0xbeef), none);
    }

    function test_availableWith_everythingSkippedIsZero() public view {
        address w1 = address(weth1);
        FlashAggregator.Source[] memory all = agg.sources(w1);
        address[] memory skip = new address[](all.length);
        for (uint256 i; i < all.length; ++i) {
            skip[i] = all[i].lender;
        }
        assertEq(agg.availableWith(w1, skip), 0);
    }

    // =========================================================================
    // Native mode
    // =========================================================================

    function test_native_borrowsAcrossAllWrappedTokens() public {
        // cheapest first across both WETHs: 0.01% (W2), 0.05% (W1), 0.30% V3 (W1), then V2 pairs by size
        uint256 a0 = _cap(held001w2);
        uint256 a1 = _cap(held005);
        uint256 a2 = _cap(held030);
        uint256 a3 = 99.9 ether; // pairBig (W1)
        uint256 a4 = 10 ether; // pairW2 (60 > 40)
        uint256 amount = a0 + a1 + a2 + a3 + a4;

        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(address(0), amount);
        assertEq(legs.length, 5);
        assertEq(legs[0].lender, pool001w2);
        assertEq(legs[1].lender, pool005);
        assertEq(legs[2].lender, pool030);
        assertEq(legs[3].lender, pairBig);
        assertEq(legs[4].lender, pairW2);
        assertEq(legs[4].token, address(weth2));
        assertEq(totalFee, _v3Fee(a0, 100) + _v3Fee(a1, 500) + _v3Fee(a2, 3000) + _v2Fee(a3) + _v2Fee(a4));
        assertEq(agg.quote1(address(0), amount), amount + totalFee);

        _fundStrategy(address(0), totalFee);
        vm.prank(alice);
        agg.borrow1(address(0), amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.lastToken(), address(0));
        assertEq(strat.lastValue(), amount, "strategy received native ETH");
        assertEq(strat.lastFee(), totalFee);
        assertEq(address(strat).balance, 0, "strategy paid exactly the fee");
        assertEq(address(agg).balance, 0);
        assertEq(_bal(address(weth1), address(agg)), 0);
        assertEq(_bal(address(weth2), address(agg)), 0);
        // every lender got its own WETH back, plus its fee
        assertEq(_bal(address(weth2), pool001w2), held001w2 + legs[0].fee);
        assertEq(_bal(address(weth1), pool005), held005 + legs[1].fee);
        assertEq(_bal(address(weth1), pool030), held030 + legs[2].fee);
        assertEq(_bal(address(weth1), pairBig), 100 ether + legs[3].fee);
        assertEq(_bal(address(weth2), pairW2), 60 ether + legs[4].fee);
    }

    function test_native_ignoresTokensThatAreNotWrappedNative() public {
        address pair = _v2Pair(address(usdc), 1_000_000e6);
        _addV2(address(usdc), pair);
        uint256 nativeBook = agg.available(address(weth1)) + agg.available(address(weth2));
        assertEq(agg.available(address(0)), nativeBook);
    }

    function test_native_lenderListedUnderTwoWethsIsUsedOnce() public {
        // a WETH1/WETH2 pair can lend either side, but only once per transaction
        address both = v2Factory.createPair(address(weth1), address(weth2));
        _give(address(weth1), both, 500 ether);
        _give(address(weth2), both, 500 ether);
        IV2PairLike(both).mint(address(this));
        _addV2(address(weth1), both);
        _addV2(address(weth2), both);

        uint256 amount = agg.available(address(0));
        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(address(0), amount);
        uint256 seen;
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].lender == both) ++seen;
        }
        assertEq(seen, 1, "used exactly once");

        _fundStrategy(address(0), totalFee);
        agg.borrow1(address(0), amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(address(strat).balance, 0);
    }

    function test_native_revertsWithoutWrappedNativeToken() public {
        FlashAggregator empty = new FlashAggregator(owner);
        vm.expectRevert(FlashAggregator.NoWrappedNative.selector);
        empty.borrow1(address(0), 1, address(strat), "");
    }

    function test_native_strategyMustRepayInFull() public {
        uint256 fee = agg.quote1(address(0), 1 ether) - 1 ether;
        _fundStrategy(address(0), fee);
        vm.deal(address(agg), 5 ether); // stray ETH must not cover for the strategy
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, address(0), 6 ether + fee - 1, 6 ether + fee)
        );
        agg.borrow1(address(0), 1 ether, address(strat), _data(TestStrategy.Mode.Short));
    }

    // =========================================================================
    // A strategy cannot cheat
    // =========================================================================

    function test_strategy_oneWeiShortReverts() public {
        address w1 = address(weth1);
        uint256 fee = _v3Fee(1 ether, 500);
        _fundStrategy(w1, fee);
        // measured with the borrowed 1 WETH still counted in
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, w1, 1 ether + fee - 1, 1 ether + fee)
        );
        agg.borrow1(w1, 1 ether, address(strat), _data(TestStrategy.Mode.Short));
    }

    function test_strategy_keepingTheMoneyReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, address(weth1), 0, 1 ether + _v3Fee(1 ether, 500))
        );
        agg.borrow1(address(weth1), 1 ether, address(strat), _data(TestStrategy.Mode.Keep));
    }

    function test_strategy_cannotSpendFundsLeftInAggregator() public {
        address w1 = address(weth1);
        _give(w1, address(agg), 10 ether); // stray funds
        uint256 fee = _v3Fee(1 ether, 500);
        _fundStrategy(w1, fee);

        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, w1, 11 ether + fee - 1, 11 ether + fee)
        );
        agg.borrow1(w1, 1 ether, address(strat), _data(TestStrategy.Mode.Short));

        agg.borrow1(w1, 1 ether, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(_bal(w1, address(agg)), 10 ether, "stray funds untouched by an honest loan");
    }

    function test_strategy_cannotReenterBorrow() public {
        vm.expectRevert(FlashAggregator.Busy.selector);
        agg.borrow1(address(weth1), 1 ether, address(strat), _data(TestStrategy.Mode.Reenter));
    }

    function test_strategy_cannotFakeALenderCallback() public {
        bytes memory forged = abi.encode(uint256(0), "anything");
        vm.expectRevert(FlashAggregator.NoActiveLoan.selector);
        agg.borrow1(
            address(weth1), 1 ether, address(strat), abi.encode(TestStrategy.Mode.FakeCallback, address(0), forged)
        );
    }

    function test_strategy_cannotFakeAnAdapterCallback() public {
        address w1 = address(weth1);
        _fundStrategy(w1, 1 ether);
        bytes memory forged = abi.encodeWithSelector(
            UniswapV2Adapter.uniswapV2Call.selector, address(v2), 1 ether, 0, abi.encode(w1, 1 ether, 0, bytes(""))
        );
        agg.borrow1(w1, 130 ether, address(strat), abi.encode(TestStrategy.Mode.Probe, address(v2), forged));
        assertEq(
            strat.probeRevert(), abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(strat))
        );
    }

    /// Not a bug, a fact of life: a lender is locked while its loan is open.
    function test_lenderIsLockedWhileItsLoanIsOpen() public {
        address w1 = address(weth1);
        _fundStrategy(w1, 1 ether);
        bytes memory swap = abi.encodeWithSelector(IV2PairLike.swap.selector, 1, 0, address(strat), "");
        // 130 WETH needs the V3 pools and pairBig
        agg.borrow1(w1, 130 ether, address(strat), abi.encode(TestStrategy.Mode.Probe, pairBig, swap));
        assertEq(strat.probeRevert(), abi.encodeWithSignature("Error(string)", "UniswapV2: LOCKED"));
    }

    // =========================================================================
    // Nobody but the right contract can drive the callbacks
    // =========================================================================

    function test_onLoan_rejectsCallsOutsideALoan() public {
        vm.expectRevert(FlashAggregator.NoActiveLoan.selector);
        agg.onLoan(address(this), abi.encode(uint256(0), "x"));
    }

    function test_adapter_borrowIsOnlyForTheAggregator() public {
        vm.expectRevert(BaseAdapter.NotCore.selector);
        v2.borrow(pairBig, address(weth1), 3000, 1, 0, "");
        vm.expectRevert(BaseAdapter.NotCore.selector);
        v3.borrow(pool005, address(weth1), 500, 1, 0, "");
    }

    function test_adapter_rejectsCallbacksItDidNotAskFor() public {
        bytes memory data = abi.encode(address(weth1), uint256(1), uint256(0), bytes(""));
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        v2.uniswapV2Call(address(v2), 1, 0, data);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        v3.uniswapV3FlashCallback(0, 0, data);
        // renamed-callback route
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        (bool ok,) = address(v2).call(abi.encodeWithSignature("pancakeCall(address,uint256,uint256,bytes)", v2, 1, 0, data));
        ok;
    }

    // =========================================================================
    // Forks and odd lenders
    // =========================================================================

    function test_fork_v2WithRenamedCallback() public {
        // the real pair, with uniswapV2Call swapped for pancakeCall
        bytes memory code = _swapSelector(
            _artifact(V2_FACTORY),
            bytes4(keccak256("uniswapV2Call(address,uint256,uint256,bytes)")),
            bytes4(keccak256("pancakeCall(address,uint256,uint256,bytes)"))
        );
        IV2Factory pancake = IV2Factory(_deploy(code, abi.encode(address(this))));
        address pair = _v2Pair(pancake, address(usdc), 1_000_000e6);
        _addV2(address(usdc), pair);

        uint256 fee = _v2Fee(250_000e6);
        _fundStrategy(address(usdc), fee);
        agg.borrow1(address(usdc), 250_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(_bal(address(usdc), pair), 1_000_000e6 + fee);
        assertEq(_bal(address(usdc), address(strat)), 0);
    }

    function test_fork_v3WithRenamedCallback() public {
        bytes memory code = _swapSelector(
            _artifact(V3_FACTORY),
            bytes4(keccak256("uniswapV3FlashCallback(uint256,uint256,bytes)")),
            bytes4(keccak256("pancakeV3FlashCallback(uint256,uint256,bytes)"))
        );
        IV3Factory pancake = IV3Factory(_deploy(code, ""));
        (address pool, uint256 held) = _v3Pool(pancake, address(usdc), 500, 1_000_000e6);
        _addV3(address(usdc), pool);

        uint256 fee = _v3Fee(250_000e6, 500);
        _fundStrategy(address(usdc), fee);
        agg.borrow1(address(usdc), 250_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(_bal(address(usdc), pool), held + fee);
        assertEq(_bal(address(usdc), address(strat)), 0);
    }

    function test_lenderThatNeverCallsBackIsCaught() public {
        MockERC20 other = new MockERC20("OTHER", 18);
        SilentPair silent = new SilentPair(address(usdc), address(other));
        usdc.mint(address(silent), 1000e6);
        _addV2(address(usdc), address(silent));

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.LenderDidNotCallBack.selector, address(silent)));
        agg.borrow1(address(usdc), 100e6, address(strat), _data(TestStrategy.Mode.Repay));
    }

    function test_brokenSourceIsSkippedNotFatal() public {
        address w1 = address(weth1);
        uint256 before = agg.available(w1);
        vm.etch(pool005, address(new BrokenLender()).code); // the cheapest pool dies

        assertEq(agg.available(w1), before - _cap(held005));
        uint256 fee = _v3Fee(1 ether, 3000); // next cheapest takes over
        assertEq(agg.quote1(w1, 1 ether), 1 ether + fee);
        _fundStrategy(w1, fee);
        agg.borrow1(w1, 1 ether, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(_bal(w1, pool030), held030 + fee);
    }

    /// Last line of defence: even an adapter that lies cannot make the
    /// aggregator end a loan with less than it started with.
    function test_rogueAdapterCannotDrainFundsLeftInAggregator() public {
        usdc.mint(address(agg), 10_000e6); // stray funds
        RogueAdapter rogue = new RogueAdapter(address(agg));
        vm.prank(owner);
        agg.addSource(address(usdc), address(rogue), address(rogue), 0);

        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.BalanceDecreased.selector, address(usdc), 4_000e6, 10_000e6)
        );
        agg.borrow1(address(usdc), 6_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(address(agg)), 10_000e6);
    }

    function test_v3PoolWithoutLiquidityLendsNothing() public {
        MockERC20 other = new MockERC20("OTHER", 18);
        address pool = v3Factory.createPool(address(usdc), address(other), 500);
        usdc.mint(pool, 1_000_000e6); // tokens sit there, but flash() would revert
        _addV3(address(usdc), pool);
        assertEq(agg.available(address(usdc)), 0);
    }

    // =========================================================================
    // Fee maths
    // =========================================================================

    /// For any fork fee, the planned V2 repayment is the smallest one that
    /// passes the pair's k-check.
    function testFuzz_v2FeeIsMinimalForAnyForkFee(uint112 amount, uint24 feePpm) public view {
        vm.assume(amount > 0);
        feePpm = uint24(bound(feePpm, 1, 100_000));
        uint256 repay = uint256(amount) + v2.feeOn(address(0), address(0), feePpm, amount);
        assertGe(repay * (1_000_000 - feePpm), uint256(amount) * 1_000_000, "passes the k-check");
        assertLt((repay - 1) * (1_000_000 - feePpm), uint256(amount) * 1_000_000, "one wei less would not");
    }

    /// Any amount, any token: lenders are made whole plus their fee, the
    /// strategy pays exactly the quote, and nothing is left in between.
    function testFuzz_borrow(uint256 amount, bool second, bool native) public {
        address token = native ? address(0) : (second ? address(weth2) : address(weth1));
        amount = bound(amount, 1, agg.available(token));

        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(token, amount);
        uint256[] memory before = new uint256[](legs.length);
        uint256 sum;
        for (uint256 i; i < legs.length; ++i) {
            before[i] = _bal(legs[i].token, legs[i].lender);
            sum += legs[i].amount;
        }
        assertEq(sum, amount, "legs add up to the amount");
        assertEq(agg.quote1(token, amount), amount + totalFee);

        _fundStrategy(token, totalFee);
        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));

        for (uint256 i; i < legs.length; ++i) {
            assertEq(_bal(legs[i].token, legs[i].lender), before[i] + legs[i].fee, "lender made whole + fee");
        }
        if (native) assertEq(address(strat).balance, 0);
        else assertEq(_bal(token, address(strat)), 0);
        assertEq(address(agg).balance, 0);
        assertEq(_bal(address(weth1), address(agg)), 0);
        assertEq(_bal(address(weth2), address(agg)), 0);
        assertEq(_bal(address(weth1), address(v2)) + _bal(address(weth1), address(v3)), 0);
        assertEq(_bal(address(weth2), address(v2)) + _bal(address(weth2), address(v3)), 0);
    }
}
