// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IV2PairLike, IV3PoolLike} from "./Base.t.sol";
import {Several} from "./Several.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {ScriptedStrategy} from "./mocks/Attackers.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {One} from "./mocks/One.sol";

using One for FlashAggregator;

/// Several tokens in one loan: borrow([...], [...]) and one execute() with
/// everything in hand.
///
/// Real Uniswap V2 pairs and V3 pools: a WETH1, a WETH2, a USDC and a USDT
/// book, and two pools that hold two borrowable tokens each and are registered
/// under both: `shared`, a V3 pool of WETH1 / USDC at 0.01%, the cheapest
/// lender of either, and `sharedPair`, a small V2 pair of the same two tokens.
contract MultiTokenTest is Several {
    // WETH1 book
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

    address internal w1;
    address internal w2;
    address internal c; // USDC
    address internal t; // USDT

    address internal usdcPool; // V3 0.05%
    address internal usdcPair; // V2 0.30%
    address internal usdtPair; // V2 0.30%
    address internal shared; // V3 0.01%, WETH1 + USDC
    address internal sharedPair; // V2 0.30%, WETH1 + USDC
    uint256 internal heldUsdcPool;
    uint256 internal sharedW1;
    uint256 internal sharedUsdc;

    ScriptedStrategy internal evil;

    function setUp() public override {
        super.setUp();
        w1 = address(weth1);
        w2 = address(weth2);
        c = address(usdc);
        t = address(usdt);
        evil = new ScriptedStrategy();

        pairSmall = _v2Pair(w1, 40 ether);
        pairBig = _v2Pair(w1, 100 ether);
        (pool030, held030) = _v3Pool(w1, 3000, 30e18);
        (pool005, held005) = _v3Pool(w1, 500, 20e18);
        _addV2(w1, pairSmall);
        _addV3(w1, pool030);
        _addV2(w1, pairBig);
        _addV3(w1, pool005);
        pairW2 = _v2Pair(w2, 60 ether);
        (pool001w2, held001w2) = _v3Pool(w2, 100, 25e18);
        _addV2(w2, pairW2);
        _addV3(w2, pool001w2);

        usdcPair = _v2Pair(c, 500_000e6);
        (usdcPool, heldUsdcPool) = _v3Pool(c, 500, 200_000e6);
        usdtPair = _v2Pair(t, 300_000e6);
        _addV2(c, usdcPair);
        _addV3(c, usdcPool);
        _addV2(t, usdtPair);

        // 20 WETH1 and 100,000 USDC in one real V3 pool
        shared = v3Factory.createPool(w1, c, 100);
        bool w1Is0 = IV3PoolLike(shared).token0() == w1;
        (uint256 amount0, uint256 amount1) = w1Is0 ? (uint256(20 ether), uint256(100_000e6)) : (uint256(100_000e6), uint256(20 ether));
        IV3PoolLike(shared).initialize(uint160(_sqrt((amount1 << 96) / amount0) << 48));
        IV3PoolLike(shared).mint(address(this), -887272, 887272, uint128(_sqrt(amount0 * amount1)), abi.encode(w1, c));
        sharedW1 = _bal(w1, shared);
        sharedUsdc = _bal(c, shared);
        _addV3(w1, shared);
        _addV3(c, shared);

        // 10 WETH1 and 20,000 USDC in one real V2 pair
        sharedPair = v2Factory.createPair(w1, c);
        _give(w1, sharedPair, 10 ether);
        _give(c, sharedPair, 20_000e6);
        IV2PairLike(sharedPair).mint(address(this));
        _addV2(w1, sharedPair);
        _addV2(c, sharedPair);
    }

    function _v3Fee(uint256 amount, uint256 ppm) internal pure returns (uint256) {
        return (amount * ppm + 999_999) / 1_000_000;
    }

    function _v2Fee(uint256 amount) internal pure returns (uint256) {
        return (amount * 1000 + 996) / 997 - amount;
    }

    function _cap(uint256 held) internal pure returns (uint256) {
        return (held * 999) / 1000;
    }

    function _sqrt(uint256 x) internal pure returns (uint256 r) {
        if (x == 0) return 0;
        r = x;
        uint256 k = (x >> 1) + 1;
        while (k < r) {
            r = k;
            k = (x / k + k) >> 1;
        }
    }

    // =========================================================================
    // Several tokens, one callback
    // =========================================================================

    function test_twoTokens_arriveInOneCallback() public {
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = _loan(_l(w1, c), _n(5 ether, 50_000e6), _none());
        // WETH1 takes the cheapest pool; USDC then has to use its next one
        assertEq(legs.length, 2);
        assertEq(legs[0].lender, shared);
        assertEq(legs[1].lender, usdcPool);
        assertEq(fees[0], _v3Fee(5 ether, 100));
        assertEq(fees[1], _v3Fee(50_000e6, 500));
        assertEq(_bal(c, shared), sharedUsdc, "the pool lent only one of its tokens");
    }

    function test_threeTokens_includingAUsdtStyleOne() public {
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(t, c, w2), _n(100_000e6, 250_000e6, 30 ether), _none());
        assertGt(legs.length, 3, "at least one token needed several lenders");
    }

    function test_oneToken_isAListOfOne() public {
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = _loan(One.a(w1), One.u(5 ether), _none());
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, shared);
        assertEq(fees[0], _v3Fee(5 ether, 100));
    }

    function test_everyTokenAtOnce() public {
        _loan(_l(c, w1, t, w2), _n(400_000e6, 120 ether, 200_000e6, 50 ether), _none());
    }

    function test_fiveAtOnce_everyTokenAndNative() public {
        address[] memory tokens = new address[](5);
        uint256[] memory amounts = new uint256[](5);
        (tokens[0], tokens[1], tokens[2], tokens[3], tokens[4]) = (c, w2, address(0), t, w1);
        (amounts[0], amounts[1], amounts[2], amounts[3], amounts[4]) = (300_000e6, 20 ether, 60 ether, 150_000e6, 15 ether);
        (FlashAggregator.Leg[] memory legs,) = _loan(tokens, amounts, _none());
        assertGt(legs.length, 5, "more lenders than tokens");
    }

    /// The lists have no fixed length: twelve tokens in one loan, one callback.
    function test_twelveTokensAtOnce() public {
        uint256 n = 12;
        address[] memory tokens = new address[](n);
        uint256[] memory amounts = new uint256[](n);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (w1, c, t, w2);
        (amounts[0], amounts[1], amounts[2], amounts[3]) = (5 ether, 50_000e6, 10_000e6, 3 ether);
        for (uint256 i = 4; i < n; ++i) {
            MockERC20 extra = new MockERC20("EXTRA", 18);
            address pair = _v2Pair(address(extra), 1_000e18 * (i + 1));
            vm.startPrank(owner);
            agg.addToken(address(extra), false);
            agg.addSource(address(extra), address(v2), pair, 0);
            vm.stopPrank();
            tokens[i] = address(extra);
            amounts[i] = 100e18 * i;
        }
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = _loan(tokens, amounts, _none());
        assertEq(legs.length, n);
        assertEq(fees.length, n);
        assertEq(strat.lastCount(), n);
    }

    function test_borrowedEventPerToken() public {
        uint256 fee0 = _v3Fee(5 ether, 100);
        uint256 fee1 = _v3Fee(250_000e6 - _cap(heldUsdcPool), 3000);
        _fundStrategy(w1, fee0);
        _fundStrategy(c, _v3Fee(_cap(heldUsdcPool), 500) + _v2Fee(250_000e6 - _cap(heldUsdcPool)));
        fee1; // the second token uses two lenders

        vm.expectEmit(true, true, false, true, address(agg));
        emit FlashAggregator.Borrowed(address(this), w1, 5 ether, fee0, 1);
        vm.expectEmit(true, true, false, true, address(agg));
        emit FlashAggregator.Borrowed(
            address(this),
            c,
            250_000e6,
            _v3Fee(_cap(heldUsdcPool), 500) + _v2Fee(250_000e6 - _cap(heldUsdcPool)),
            2
        );
        agg.borrow(_l(w1, c), _n(5 ether, 250_000e6), address(strat), _data(TestStrategy.Mode.Repay));
    }

    // =========================================================================
    // A lender is used once per loan
    // =========================================================================

    function test_lenderUsedOnce_theFirstTokenChoosesFirst() public view {
        // alone, either token would start with the shared pool
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(w1, 5 ether);
        assertEq(legs[0].lender, shared);
        (legs,) = agg.plan1(c, 50_000e6);
        assertEq(legs[0].lender, shared);

        // together, it goes to whichever is asked for first
        (legs,) = agg.plan(_l(w1, c), _n(5 ether, 50_000e6));
        assertEq(legs[0].lender, shared);
        assertEq(legs[0].token, w1);
        assertEq(legs[1].lender, usdcPool);

        (legs,) = agg.plan(_l(c, w1), _n(50_000e6, 5 ether));
        assertEq(legs[0].lender, shared);
        assertEq(legs[0].token, c);
        assertEq(legs[1].lender, pool005);
    }

    function test_lenderUsedOnce_soTogetherCanCostMoreThanApart() public view {
        uint256 apart = agg.quote1(c, 50_000e6);
        uint256[] memory together = agg.quote(_l(w1, c), _n(5 ether, 50_000e6));
        assertEq(together[0], agg.quote1(w1, 5 ether), "the first token pays what it would alone");
        assertEq(apart, 50_000e6 + _v3Fee(50_000e6, 100));
        assertEq(together[1], 50_000e6 + _v3Fee(50_000e6, 500), "the second lost the cheapest pool");
    }

    /// Why the rule exists: the pool that lends WETH1 is locked, and would
    /// refuse a second loan of its USDC inside the first.
    function test_lenderUsedOnce_becauseThePoolIsLocked() public {
        _fundStrategy(w1, 1 ether);
        bool usdcIs0 = IV3PoolLike(shared).token0() == c;
        bytes memory flash = abi.encodeWithSignature(
            "flash(address,uint256,uint256,bytes)", address(strat), usdcIs0 ? 1000e6 : 0, usdcIs0 ? 0 : 1000e6, ""
        );
        agg.borrow(One.a(w1), One.u(5 ether), address(strat), abi.encode(TestStrategy.Mode.Probe, shared, flash));
        assertEq(strat.probeRevert(), abi.encodeWithSignature("Error(string)", "LOK"));
    }

    function test_lenderUsedOnce_aLenderNotChosenStaysAvailable() public {
        // USDC needs only the shared V3 pool, so the shared V2 pair is still
        // there for WETH1, which needs every lender it has left.
        uint256 w1Left = agg.availableWith(w1, _skip1(shared));
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(c, w1), _n(1_000e6, w1Left), _none());
        assertEq(legs[0].lender, shared);
        bool usedPair;
        for (uint256 i = 1; i < legs.length; ++i) {
            if (legs[i].lender == sharedPair) usedPair = true;
        }
        assertTrue(usedPair, "the pair USDC did not need lends its WETH1");

        // and not one wei more (the lenders hold a little more now: their fees)
        w1Left = agg.availableWith(w1, _skip1(shared));
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, w1Left + 1, w1Left)
        );
        agg.plan(_l(c, w1), _n(1_000e6, w1Left + 1));
    }

    function test_lenderUsedOnce_availableAloneCanBeMoreThanTogether() public {
        uint256 alone = agg.available(c);
        agg.quote1(c, alone); // fine on its own

        // 1 wei of WETH1 first takes the shared pool, and all its USDC with it
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.NotEnoughLiquidity.selector, c, alone, agg.availableWith(c, _skip1(shared))
            )
        );
        agg.quote(_l(w1, c), _n(1, alone));

        // asked for in the other order, both fit
        _loan(_l(c, w1), _n(alone, 1), _none());
    }

    function test_lenderUsedOnce_theErrorNamesTheTokenThatIsShort() public {
        address[] memory skip = new address[](3);
        (skip[0], skip[1], skip[2]) = (usdcPool, usdcPair, sharedPair);
        // with those skipped, USDC has one lender left, and WETH1 takes it
        agg.quoteWith1(c, 1_000e6, skip);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, c, 1_000e6, 0));
        agg.borrowWith(_l(w1, c), _n(1 ether, 1_000e6), address(strat), "", _noLimit(), skip);
        // the other way round WETH1 simply uses its other lenders
        _loan(_l(c, w1), _n(1_000e6, 1 ether), skip);
    }

    function test_skip_appliesToEveryToken() public {
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(w1, c), _n(5 ether, 50_000e6), _skip1(shared));
        assertEq(legs[0].lender, pool005);
        assertEq(legs[1].lender, usdcPool);
        assertEq(_bal(w1, shared), sharedW1);
        assertEq(_bal(c, shared), sharedUsdc);
    }

    // =========================================================================
    // Native ETH next to tokens
    // =========================================================================

    function test_native_withTokens() public {
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(address(0), c, t), _n(30 ether, 10_000e6, 1_000e6), _none());
        // 30 ETH needs both 0.01% WETH pools, one of each WETH
        assertEq(legs[0].index, 0);
        assertEq(legs[1].index, 0);
        assertTrue(legs[0].token != legs[1].token, "native came from two different WETHs");
        assertEq(weth1.balanceOf(address(agg)), 0);
        assertEq(weth2.balanceOf(address(agg)), 0);
    }

    function test_native_lastInTheList() public {
        _loan(_l(c, t, address(0)), _n(10_000e6, 1_000e6, 30 ether), _none());
    }

    /// Native ETH and the WETHs it is made of can be borrowed together: each
    /// is accounted for on its own.
    function test_native_togetherWithItsWrappedTokens() public {
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(w1, address(0), w2), _n(10 ether, 40 ether, 5 ether), _none());
        assertEq(legs[0].lender, shared, "WETH1 chose first");
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].index == 1) assertTrue(legs[i].lender != shared, "native had to do without that pool");
        }
        _loan(_l(address(0), w1, w2), _n(40 ether, 10 ether, 5 ether), _none());
        _loan(_l(w2, w1, address(0)), _n(5 ether, 10 ether, 40 ether), _none());
    }

    function test_native_everythingThereIsOfBoth() public {
        // native first takes every WETH lender, so nothing is left for WETH1
        uint256 all = agg.available(address(0));
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, 1, 0));
        agg.quote(_l(address(0), w1), _n(all, 1));
        _loan(One.a(address(0)), One.u(all), _none());
    }

    function test_native_shortByOneWeiNextToTokensReverts() public {
        uint256[] memory fees;
        (, fees) = agg.plan(_l(address(0), c), _n(10 ether, 10_000e6));
        vm.deal(address(evil), fees[0]);
        usdc.mint(address(evil), fees[1]);
        vm.deal(address(agg), 3 ether); // stray ETH must not cover for the strategy

        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](2);
        s[0] = ScriptedStrategy.Call(address(agg), 10 ether + fees[0] - 1, "", true);
        s[1] = ScriptedStrategy.Call(
            c, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), 10_000e6 + fees[1]), true
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, address(0), 13 ether + fees[0] - 1, 13 ether + fees[0]
            )
        );
        agg.borrow(_l(address(0), c), _n(10 ether, 10_000e6), address(evil), abi.encode(s));
    }

    // =========================================================================
    // Fee ceilings, one per token
    // =========================================================================

    function test_maxFees_onePerToken() public {
        address[] memory tokens = _l(w1, c);
        uint256[] memory amounts = _n(5 ether, 50_000e6);
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        _fundStrategy(w1, 2 * fees[0]);
        _fundStrategy(c, 2 * fees[1]);
        bytes memory data = _data(TestStrategy.Mode.Repay);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, c, fees[1], fees[1] - 1));
        agg.borrowWith(tokens, amounts, address(strat), data, _n(fees[0], fees[1] - 1), _none());
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, w1, fees[0], fees[0] - 1));
        agg.borrowWith(tokens, amounts, address(strat), data, _n(fees[0] - 1, fees[1]), _none());
        // a generous ceiling on one token does not make up for another
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, c, fees[1], 0));
        agg.borrowWith(tokens, amounts, address(strat), data, _n(type(uint256).max, 0), _none());

        agg.borrowWith(tokens, amounts, address(strat), data, fees, _none());
        agg.borrowWith(tokens, amounts, address(strat), data, _noLimit(), _none()); // empty = no ceiling
        assertEq(_bal(w1, address(strat)), 0);
        assertEq(_bal(c, address(strat)), 0);
    }

    function test_maxFees_mustMatchTheTokens() public {
        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.borrowWith(_l(w1, c), _n(1 ether, 1e6), address(strat), "", One.u(1), _none());
        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.borrowWith(_l(w1, c), _n(1 ether, 1e6), address(strat), "", _n(1, 1, 1), _none());
    }

    // =========================================================================
    // What is refused
    // =========================================================================

    function test_rejects_badLists() public {
        address[] memory noTokens;
        uint256[] memory noAmounts;
        bytes memory data = _data(TestStrategy.Mode.Repay);

        vm.expectRevert(FlashAggregator.NothingToBorrow.selector);
        agg.borrow(noTokens, noAmounts, address(strat), data);
        vm.expectRevert(FlashAggregator.NothingToBorrow.selector);
        agg.quote(noTokens, noAmounts);
        vm.expectRevert(FlashAggregator.NothingToBorrow.selector);
        agg.plan(noTokens, noAmounts);

        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.borrow(_l(w1, c), One.u(1 ether), address(strat), data);
        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.borrow(One.a(w1), _n(1 ether, 1e6), address(strat), data);
        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.quote(_l(w1, c), _n(1, 1, 1));

        vm.expectRevert(FlashAggregator.ZeroAmount.selector);
        agg.borrow(_l(w1, c), _n(1 ether, 0), address(strat), data);
        vm.expectRevert(FlashAggregator.ZeroAmount.selector);
        agg.borrow(_l(w1, c), _n(0, 1e6), address(strat), data);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.UnknownToken.selector, address(0xBEEF)));
        agg.borrow(_l(w1, address(0xBEEF)), _n(1 ether, 1), address(strat), data);

        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        agg.borrow(_l(w1, c), _n(1 ether, 1e6), address(0), data);
    }

    /// Two entries for the same token would be checked against the same
    /// balance, each with only its own fee. It is refused outright.
    function test_rejects_theSameTokenTwice() public {
        bytes memory data = _data(TestStrategy.Mode.Repay);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.DuplicateToken.selector, w1));
        agg.borrow(_l(w1, w1), _n(1 ether, 1 ether), address(strat), data);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.DuplicateToken.selector, c));
        agg.borrow(_l(c, w1, c), _n(1e6, 1 ether, 1e6), address(strat), data);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.DuplicateToken.selector, address(0)));
        agg.borrow(_l(address(0), c, address(0)), _n(1 ether, 1e6, 1 ether), address(strat), data);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.DuplicateToken.selector, w1));
        agg.quote(_l(w1, w1), _n(1 ether, 1 ether));
    }

    // =========================================================================
    // A strategy cannot cheat on any one token
    // =========================================================================

    function _repayScript(address a, uint256 backA, address b, uint256 backB)
        internal
        view
        returns (bytes memory)
    {
        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](2);
        s[0] = ScriptedStrategy.Call(a, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), backA), true);
        s[1] = ScriptedStrategy.Call(b, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), backB), true);
        return abi.encode(s);
    }

    function test_cheat_shortOnTheLastToken() public {
        address[] memory tokens = _l(w1, c);
        uint256[] memory amounts = _n(5 ether, 50_000e6);
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        _fundStrategy(w1, fees[0]);
        _fundStrategy(c, fees[1]);
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, c, 50_000e6 + fees[1] - 1, 50_000e6 + fees[1]
            )
        );
        agg.borrow(tokens, amounts, address(strat), _data(TestStrategy.Mode.Short));
    }

    function test_cheat_shortOnTheFirstToken_overpayingTheSecondDoesNotHelp() public {
        address[] memory tokens = _l(w1, c);
        uint256[] memory amounts = _n(5 ether, 50_000e6);
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        _give(w1, address(evil), fees[0]);
        usdc.mint(address(evil), fees[1] + 10_000e6);

        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, w1, 5 ether + fees[0] - 1, 5 ether + fees[0]
            )
        );
        agg.borrow(
            tokens, amounts, address(evil), _repayScript(w1, 5 ether + fees[0] - 1, c, 50_000e6 + fees[1] + 10_000e6)
        );

        // paid in full, the same strategy goes through
        agg.borrow(tokens, amounts, address(evil), _repayScript(w1, 5 ether + fees[0], c, 50_000e6 + fees[1]));
    }

    function test_cheat_keepingEverything() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, w1, 0, 5 ether + _v3Fee(5 ether, 100)
            )
        );
        agg.borrow(_l(w1, c), _n(5 ether, 50_000e6), address(strat), _data(TestStrategy.Mode.Keep));
    }

    function test_cheat_fundsLeftInTheAggregatorCoverNothing() public {
        address[] memory tokens = _l(w1, c);
        uint256[] memory amounts = _n(5 ether, 50_000e6);
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        _give(w1, address(agg), 7 ether); // stray funds of both tokens
        usdc.mint(address(agg), 9_000e6);
        _give(w1, address(evil), fees[0]);
        usdc.mint(address(evil), fees[1]);

        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, c, 59_000e6 + fees[1] - 1, 59_000e6 + fees[1]
            )
        );
        agg.borrow(tokens, amounts, address(evil), _repayScript(w1, 5 ether + fees[0], c, 50_000e6 + fees[1] - 1));

        agg.borrow(tokens, amounts, address(evil), _repayScript(w1, 5 ether + fees[0], c, 50_000e6 + fees[1]));
        assertEq(_bal(w1, address(agg)), 7 ether, "stray funds untouched by an honest loan");
        assertEq(_bal(c, address(agg)), 9_000e6, "stray funds untouched by an honest loan");
    }

    function test_cheat_cannotBorrowAgainFromInside() public {
        _fundStrategy(w1, 1 ether);
        _fundStrategy(c, 1_000e6);
        vm.expectRevert(FlashAggregator.Busy.selector);
        agg.borrow(_l(w1, c), _n(5 ether, 50_000e6), address(strat), _data(TestStrategy.Mode.Reenter));
    }

    // =========================================================================
    // Random amounts, random order
    // =========================================================================

    function testFuzz_severalTokens(uint256 a, uint256 b, uint256 d, uint256 e, uint8 shape) public {
        address[4] memory all = [w1, c, t, address(0)];
        uint256[4] memory seeds = [a, b, d, e];
        // pick 2 to 4 of the tokens, starting anywhere, in either direction
        uint256 n = 2 + shape % 3;
        uint256 first = (shape >> 2) % 4;
        bool backwards = (shape >> 4) % 2 == 1;
        address[] memory tokens = new address[](n);
        uint256[] memory amounts = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint256 k = backwards ? (first + 4 - i) % 4 : (first + i) % 4;
            tokens[i] = all[k];
            // up to a little more than there is on its own
            uint256 max = agg.available(all[k]);
            amounts[i] = bound(seeds[k], 1, max + max / 20);
        }

        try agg.plan(tokens, amounts) {
            _loan(tokens, amounts, _none());
        } catch (bytes memory err) {
            // the only reason a well-formed request can fail
            assertEq(bytes4(err), FlashAggregator.NotEnoughLiquidity.selector);
            vm.expectRevert(err);
            agg.borrow(tokens, amounts, address(strat), _data(TestStrategy.Mode.Repay));
        }
    }
}
