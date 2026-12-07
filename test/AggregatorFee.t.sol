// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Several} from "./Several.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {ScriptedStrategy} from "./mocks/Attackers.sol";
import {MockInfinityVault} from "./mocks/MoreLenders.sol";
import {One} from "./mocks/One.sol";

using One for FlashAggregator;

/// The aggregator's own fee: 0 by default, set by the owner, never above
/// 0.001%, kept in the aggregator until the owner takes it out with rescue(), and out of reach
/// of everyone else — including a borrower who would like it to pay for
/// their loan.
///
/// Lenders here: real Uniswap V3 pool and V2 pairs for WETH1, WETH2, USDC and
/// USDT, and a PancakeSwap Infinity vault that lends native ETH itself.
contract AggregatorFeeTest is Several {
    address internal constant NATIVE = address(0);
    uint256 internal constant MAX = 1e13; // 0.001%

    address internal w1;
    address internal w2;
    address internal c; // USDC
    address internal t; // USDT

    address internal pool005; // V3 0.05%, WETH1
    address internal pairW1; // V2, 100 WETH1
    address internal pairW2; // V2, 60 WETH2
    address internal pairUsdc; // V2, 2,000,000 USDC
    address internal pairUsdt; // V2, 300,000 USDT
    MockInfinityVault internal infVault; // 50 native ETH, free

    address internal mallory = makeAddr("mallory");
    address internal treasury = makeAddr("treasury");
    ScriptedStrategy internal evil;

    event AggregatorFeeSet(uint256 fee);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    function setUp() public override {
        super.setUp();
        w1 = address(weth1);
        w2 = address(weth2);
        c = address(usdc);
        t = address(usdt);
        evil = new ScriptedStrategy();

        (pool005,) = _v3Pool(w1, 500, 20e18);
        pairW1 = _v2Pair(w1, 100 ether);
        pairW2 = _v2Pair(w2, 60 ether);
        pairUsdc = _v2Pair(c, 2_000_000e6);
        pairUsdt = _v2Pair(t, 300_000e6);
        _addV3(w1, pool005);
        _addV2(w1, pairW1);
        _addV2(w2, pairW2);
        _addV2(c, pairUsdc);
        _addV2(t, pairUsdt);

        PancakeInfinityAdapter infinity = new PancakeInfinityAdapter(address(agg));
        infVault = new MockInfinityVault();
        vm.deal(address(infVault), 50 ether);
        vm.prank(owner);
        agg.addSource(NATIVE, address(infinity), address(infVault), 0);
    }

    // ---- helpers --------------------------------------------------------------

    function _setFee(uint256 fee) internal {
        vm.prank(owner);
        agg.setAggregatorFee(fee);
    }

    /// The aggregator's fee on `amount` at the current rate.
    function _own(uint256 amount) internal view returns (uint256) {
        return (amount * agg.aggregatorFee()) / 1e18;
    }

    function _sumLegFees(FlashAggregator.Leg[] memory legs, uint256 index) internal pure returns (uint256 sum) {
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].index == index) sum += legs[i].fee;
        }
    }

    /// One honest loan with the fee switched on. Checks every number: what the
    /// strategy is told, what each lender ends with, and that the aggregator
    /// keeps exactly its own fee on each token, on top of what it held.
    function _honest(address[] memory tokens, uint256[] memory amounts) internal returns (uint256[] memory own) {
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(tokens, amounts);
        uint256[] memory repay = agg.quote(tokens, amounts);

        own = new uint256[](tokens.length);
        uint256[] memory aggHad = new uint256[](tokens.length);
        for (uint256 r; r < tokens.length; ++r) {
            own[r] = _own(amounts[r]);
            assertEq(fees[r], _sumLegFees(legs, r) + own[r], "fee = lenders' fees + the aggregator's");
            assertEq(repay[r], amounts[r] + fees[r], "quote = amount + fee");
            aggHad[r] = _balance(tokens[r], address(agg));
            _fundStrategy(tokens[r], fees[r]);
        }
        uint256[] memory lenderHad = new uint256[](legs.length);
        for (uint256 i; i < legs.length; ++i) lenderHad[i] = _balance(legs[i].token, legs[i].lender);
        uint256 w1Had = _bal(w1, address(agg));
        uint256 w2Had = _bal(w2, address(agg));
        bool wantsW1;
        bool wantsW2;

        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _data(TestStrategy.Mode.Repay), fees, _none());

        for (uint256 r; r < tokens.length; ++r) {
            assertEq(strat.lastFees(r), fees[r], "the strategy is told the whole fee");
            assertEq(_balance(tokens[r], address(strat)), 0, "the strategy paid exactly the fee");
            assertEq(_balance(tokens[r], address(agg)), aggHad[r] + own[r], "the aggregator kept exactly its fee");
            if (tokens[r] == w1) wantsW1 = true;
            if (tokens[r] == w2) wantsW2 = true;
        }
        for (uint256 i; i < legs.length; ++i) {
            assertEq(_balance(legs[i].token, legs[i].lender), lenderHad[i] + legs[i].fee, "lender has its money and fee");
        }
        // a native loan unwraps and wraps WETH on the way: none of it may stick
        if (!wantsW1) assertEq(_bal(w1, address(agg)), w1Had, "WETH1 held is untouched");
        if (!wantsW2) assertEq(_bal(w2, address(agg)), w2Had, "WETH2 held is untouched");
    }

    /// Fees of USDC, USDT, WETH1 and native ETH sitting in the aggregator,
    /// earned from honest loans at the maximum rate.
    function _accrue() internal returns (uint256 feeUsdc, uint256 feeUsdt, uint256 feeW1, uint256 feeEth) {
        _setFee(MAX);
        uint256[] memory own = _honest(_l(c, t, w1, NATIVE), _n(1_000_000e6, 200_000e6, 80 ether, 60 ether));
        (feeUsdc, feeUsdt, feeW1, feeEth) = (own[0], own[1], own[2], own[3]);
        assertEq(feeUsdc, 10e6, "0.001% of 1,000,000 USDC is 10 USDC");
        assertEq(feeUsdt, 2e6);
        assertEq(feeW1, 0.0008 ether);
        assertEq(feeEth, 0.0006 ether);
    }

    function _held() internal view returns (uint256[4] memory h) {
        h = [_bal(c, address(agg)), _bal(t, address(agg)), _bal(w1, address(agg)), address(agg).balance];
    }

    function _assertHeld(uint256[4] memory h, string memory why) internal view {
        uint256[4] memory now_ = _held();
        for (uint256 i; i < 4; ++i) assertEq(now_[i], h[i], why);
    }

    function _send(address token, uint256 amount) internal view returns (ScriptedStrategy.Call memory) {
        if (token == NATIVE) return ScriptedStrategy.Call(address(agg), amount, "", true);
        return
            ScriptedStrategy.Call(token, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), amount), true);
    }

    function _script1(ScriptedStrategy.Call memory a) internal pure returns (bytes memory) {
        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](1);
        s[0] = a;
        return abi.encode(s);
    }

    // =========================================================================
    // The rate: 0 by default, owner only, never above 0.001%
    // =========================================================================

    function test_default_noFee() public {
        assertEq(agg.aggregatorFee(), 0);
        assertEq(agg.MAX_AGGREGATOR_FEE(), 1e13, "0.001%, scaled by 1e18");
        uint256[] memory own = _honest(_l(c, NATIVE), _n(1_000_000e6, 60 ether));
        assertEq(own[0], 0);
        assertEq(own[1], 0);
        assertEq(_bal(c, address(agg)), 0);
        assertEq(address(agg).balance, 0);
    }

    function test_setFee_onlyOwner() public {
        vm.prank(mallory);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.setAggregatorFee(1);
        vm.prank(alice);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.setAggregatorFee(0);
        assertEq(agg.aggregatorFee(), 0);
    }

    function test_setFee_upToTheCapAndNeverAbove() public {
        vm.expectEmit(address(agg));
        emit AggregatorFeeSet(MAX);
        _setFee(MAX);
        assertEq(agg.aggregatorFee(), MAX);

        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.AggregatorFeeTooHigh.selector, MAX + 1, MAX));
        agg.setAggregatorFee(MAX + 1);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.AggregatorFeeTooHigh.selector, 1e14, MAX));
        agg.setAggregatorFee(1e14); // 0.01%
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.AggregatorFeeTooHigh.selector, type(uint256).max, MAX)
        );
        agg.setAggregatorFee(type(uint256).max);
        vm.stopPrank();
        assertEq(agg.aggregatorFee(), MAX, "a refused change leaves the fee as it was");

        _setFee(MAX / 2);
        assertEq(agg.aggregatorFee(), MAX / 2);
        _setFee(0);
        assertEq(agg.aggregatorFee(), 0);
    }

    function testFuzz_setFee_neverAboveTheCap(uint256 fee) public {
        vm.prank(owner);
        if (fee > MAX) {
            vm.expectRevert(abi.encodeWithSelector(FlashAggregator.AggregatorFeeTooHigh.selector, fee, MAX));
            agg.setAggregatorFee(fee);
            assertEq(agg.aggregatorFee(), 0);
        } else {
            agg.setAggregatorFee(fee);
            assertEq(agg.aggregatorFee(), fee);
        }
        assertLe(agg.aggregatorFee(), MAX);
    }

    // =========================================================================
    // Charging it
    // =========================================================================

    function test_fee_atTheCapIs10PerMillion() public {
        _setFee(MAX);
        uint256[] memory own = _honest(One.a(c), One.u(1_000_000e6));
        assertEq(own[0], 10e6, "10 USDC on 1,000,000");
        assertEq(_bal(c, address(agg)), 10e6);
    }

    function test_fee_isOnTopOfTheLendersFees() public {
        uint256 without = agg.quote1(c, 1_000_000e6);
        _setFee(MAX);
        assertEq(agg.quote1(c, 1_000_000e6), without + 10e6);
        _setFee(MAX / 4);
        assertEq(agg.quote1(c, 1_000_000e6), without + 2.5e6);
        _setFee(0);
        assertEq(agg.quote1(c, 1_000_000e6), without);
    }

    function test_fee_roundsDown() public {
        _setFee(MAX);
        // 0.001% = 1 in 100,000
        assertEq(_honest(One.a(c), One.u(99_999))[0], 0);
        assertEq(_honest(One.a(c), One.u(100_000))[0], 1);
        assertEq(_honest(One.a(c), One.u(199_999))[0], 1);
        assertEq(_bal(c, address(agg)), 2);
    }

    function test_fee_severalTokensAndNative_eachInItsOwnCoin() public {
        _setFee(MAX);
        uint256[] memory own = _honest(_l(c, NATIVE, t, w2), _n(500_000e6, 70 ether, 100_000e6, 20 ether));
        assertEq(_bal(c, address(agg)), own[0]);
        assertEq(address(agg).balance, own[1], "the fee on native ETH is kept in native ETH");
        assertEq(_bal(t, address(agg)), own[2]);
        assertEq(_bal(w2, address(agg)), own[3]);
        assertEq(_bal(w1, address(agg)), 0, "the WETH1 unwrapped for the native part all went back");
        assertEq(own[1], 0.0007 ether);
    }

    function test_fee_nativeFromALenderOfETHAndFromUnwrappedWETH() public {
        _setFee(MAX);
        // more than the vault's 50 ETH: the rest is WETH, unwrapped
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(NATIVE, 120 ether);
        assertGt(legs.length, 1);
        assertEq(legs[0].lender, address(infVault));
        uint256[] memory own = _honest(One.a(NATIVE), One.u(120 ether));
        assertEq(address(agg).balance, own[0]);
        assertEq(own[0], 0.0012 ether);
        assertEq(_bal(w1, address(agg)), 0);
        assertEq(_bal(w2, address(agg)), 0);
    }

    function test_fee_countsAgainstMaxFees() public {
        _setFee(MAX);
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(One.a(c), One.u(1_000_000e6));
        uint256 lendersOnly = _sumLegFees(legs, 0);
        _fundStrategy(c, fees[0]);

        // a ceiling that covers the lenders but not the aggregator is not enough
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, c, fees[0], lendersOnly));
        agg.borrowWith(
            One.a(c), One.u(1_000_000e6), address(strat), _data(TestStrategy.Mode.Repay), One.u(lendersOnly), _none()
        );
        agg.borrowWith(
            One.a(c), One.u(1_000_000e6), address(strat), _data(TestStrategy.Mode.Repay), One.u(fees[0]), _none()
        );
    }

    function test_fee_isInTheBorrowedEvent() public {
        _setFee(MAX);
        (, uint256[] memory fees) = agg.plan(One.a(c), One.u(1_000_000e6));
        _fundStrategy(c, fees[0]);
        vm.expectEmit(true, true, false, true, address(agg));
        emit FlashAggregator.Borrowed(address(this), c, 1_000_000e6, fees[0], 1);
        agg.borrow(One.a(c), One.u(1_000_000e6), address(strat), _data(TestStrategy.Mode.Repay));
    }

    function test_fee_addsUpOverLoans_andAChangeAppliesToTheNextLoan() public {
        _setFee(MAX);
        _honest(One.a(c), One.u(1_000_000e6)); // 10
        _honest(One.a(c), One.u(300_000e6)); // 3
        _setFee(MAX / 2);
        _honest(One.a(c), One.u(1_000_000e6)); // 5
        _setFee(0);
        _honest(One.a(c), One.u(1_000_000e6)); // nothing
        assertEq(_bal(c, address(agg)), 18e6);
    }

    // =========================================================================
    // Taking the fees out: the owner, and only the owner
    // =========================================================================

    function test_withdraw_onlyOwner() public {
        (uint256 feeUsdc,,, uint256 feeEth) = _accrue();
        address[3] memory strangers = [mallory, alice, address(strat)];
        for (uint256 i; i < strangers.length; ++i) {
            vm.startPrank(strangers[i]);
            vm.expectRevert(FlashAggregator.NotOwner.selector);
            agg.rescue(c, strangers[i], 1);
            vm.expectRevert(FlashAggregator.NotOwner.selector);
            agg.rescue(NATIVE, strangers[i], 1);
            vm.stopPrank();
        }
        assertEq(_bal(c, address(agg)), feeUsdc);
        assertEq(address(agg).balance, feeEth);
    }

    function test_withdraw_sendsEverythingWhereTheOwnerSays() public {
        (uint256 feeUsdc, uint256 feeUsdt, uint256 feeW1, uint256 feeEth) = _accrue();

        vm.startPrank(owner);
        vm.expectEmit(true, true, false, true, address(agg));
        emit Rescued(c, treasury, feeUsdc);
        agg.rescue(c, treasury, feeUsdc);
        agg.rescue(t, treasury, feeUsdt); // a USDT-style token too
        agg.rescue(w1, treasury, feeW1);
        vm.expectEmit(true, true, false, true, address(agg));
        emit Rescued(NATIVE, treasury, feeEth);
        agg.rescue(NATIVE, treasury, feeEth);

        assertEq(_bal(c, treasury), feeUsdc);
        assertEq(_bal(t, treasury), feeUsdt);
        assertEq(_bal(w1, treasury), feeW1);
        assertEq(treasury.balance, feeEth);
        uint256[4] memory nothing;
        _assertHeld(nothing, "everything was taken out");

        vm.expectRevert(); // nothing is left to take a second time
        agg.rescue(c, treasury, 1);
        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        agg.rescue(c, address(0), 0);
        vm.stopPrank();
    }

    function test_withdraw_theNewOwnerAfterAHandover() public {
        (uint256 feeUsdc,,,) = _accrue();
        vm.prank(owner);
        agg.transferOwnership(alice);
        // not hers until she accepts
        vm.prank(alice);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.rescue(c, alice, feeUsdc);
        vm.prank(alice);
        agg.acceptOwnership();

        vm.prank(owner);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.rescue(c, owner, feeUsdc);
        vm.prank(alice);
        agg.rescue(c, alice, feeUsdc);
        assertEq(_bal(c, alice), feeUsdc);
    }

    /// Not even the owner can move the fees, or change the rate, while a loan
    /// is running.
    function test_withdraw_notWhileALoanIsOpen() public {
        _accrue();
        uint256[4] memory before = _held();
        vm.prank(owner);
        agg.transferOwnership(address(evil));
        evil.run(address(agg), abi.encodeWithSignature("acceptOwnership()"));
        assertEq(agg.owner(), address(evil));

        uint256 owed = agg.quote1(c, 1_000e6);
        usdc.mint(address(evil), owed - 1_000e6);
        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](5);
        s[0] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (c, address(evil), 1)), false);
        s[1] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (NATIVE, address(evil), 1)), false);
        s[2] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (c, address(evil), 1)), false);
        s[3] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.setAggregatorFee, (0)), false);
        s[4] = _send(c, owed);
        agg.borrow(One.a(c), One.u(1_000e6), address(evil), abi.encode(s));

        for (uint256 i; i < 4; ++i) {
            assertFalse(evil.succeeded(i));
            assertEq(evil.results(i), abi.encodeWithSelector(FlashAggregator.Busy.selector));
        }
        before[0] += _own(1_000e6);
        _assertHeld(before, "only the new fee was added");
    }

    // =========================================================================
    // Nobody else gets at the fees held
    // =========================================================================

    /// The borrower sends back less, hoping the fees already in the aggregator
    /// make up the difference.
    function test_attack_feesHeldDoNotRepayALoan() public {
        (uint256 feeUsdc,,,) = _accrue();
        uint256[4] memory before = _held();
        uint256 amount = 500_000e6;
        uint256 owed = agg.quote1(c, amount);
        usdc.mint(address(evil), owed - amount);

        // short by everything held, by half of it, by one unit
        uint256[3] memory shortBy = [feeUsdc, feeUsdc / 2, uint256(1)];
        for (uint256 i; i < shortBy.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    FlashAggregator.StrategyDidNotRepay.selector, c, feeUsdc + owed - shortBy[i], feeUsdc + owed
                )
            );
            agg.borrow(One.a(c), One.u(amount), address(evil), _script1(_send(c, owed - shortBy[i])));
        }
        _assertHeld(before, "nothing moved");

        agg.borrow(One.a(c), One.u(amount), address(evil), _script1(_send(c, owed)));
        before[0] += _own(amount);
        _assertHeld(before, "paid in full, the fees held grew by this loan's fee");
    }

    /// Paying the lenders but not the aggregator is not paying.
    function test_attack_theAggregatorFeeCannotBeSkipped() public {
        _setFee(MAX);
        uint256 amount = 500_000e6;
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(One.a(c), One.u(amount));
        uint256 lendersOnly = amount + _sumLegFees(legs, 0);
        usdc.mint(address(evil), fees[0]);

        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, c, lendersOnly, amount + fees[0])
        );
        agg.borrow(One.a(c), One.u(amount), address(evil), _script1(_send(c, lendersOnly)));
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, c, amount + fees[0] - 1, amount + fees[0]
            )
        );
        agg.borrow(One.a(c), One.u(amount), address(evil), _script1(_send(c, amount + fees[0] - 1)));
    }

    /// Native ETH: neither the ETH fees held nor the WETH fees held (which the
    /// native path unwraps and wraps around) can stand in for the repayment.
    function test_attack_nativeLoan_cannotUseETHOrWETHHeld() public {
        (,, uint256 feeW1, uint256 feeEth) = _accrue();
        assertGt(feeW1, 0);
        uint256[4] memory before = _held();
        uint256 amount = 100 ether; // the vault's 50 ETH and 50 unwrapped
        uint256 owed = agg.quote1(NATIVE, amount);
        vm.deal(address(evil), owed - amount);

        uint256[3] memory shortBy = [feeEth, feeW1, uint256(1)];
        for (uint256 i; i < shortBy.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    FlashAggregator.StrategyDidNotRepay.selector, NATIVE, feeEth + owed - shortBy[i], feeEth + owed
                )
            );
            agg.borrow(One.a(NATIVE), One.u(amount), address(evil), _script1(_send(NATIVE, owed - shortBy[i])));
        }
        _assertHeld(before, "nothing moved");

        agg.borrow(One.a(NATIVE), One.u(amount), address(evil), _script1(_send(NATIVE, owed)));
        before[3] += _own(amount);
        _assertHeld(before, "the WETH held is exactly what it was; the ETH held grew by the fee");
    }

    /// Overpaying one token does not pay for another, and fees held in one
    /// token do not cover a loan of another.
    function test_attack_oneTokenDoesNotCoverAnother() public {
        (uint256 feeUsdc, uint256 feeUsdt,,) = _accrue();
        uint256[4] memory before = _held();
        uint256[] memory repay = agg.quote(_l(c, t), _n(100_000e6, 50_000e6));
        usdc.mint(address(evil), 1_000e6);
        usdt.mint(address(evil), 1_000e6);

        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](2);
        s[0] = _send(c, repay[0] + 500e6); // far too much USDC
        s[1] = _send(t, repay[1] - 1); // one unit of USDT missing
        vm.expectRevert(
            abi.encodeWithSelector(
                FlashAggregator.StrategyDidNotRepay.selector, t, feeUsdt + repay[1] - 1, feeUsdt + repay[1]
            )
        );
        agg.borrow(_l(c, t), _n(100_000e6, 50_000e6), address(evil), abi.encode(s));
        assertEq(_bal(c, address(agg)), feeUsdc);
        _assertHeld(before, "nothing moved");
    }

    function test_attack_keepingEverything() public {
        (uint256 feeUsdc,,,) = _accrue();
        uint256[4] memory before = _held();
        uint256 owed = agg.quote1(c, 100_000e6);
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, c, feeUsdc, feeUsdc + owed)
        );
        agg.borrow(One.a(c), One.u(100_000e6), address(strat), _data(TestStrategy.Mode.Keep));
        _assertHeld(before, "nothing moved");
    }

    /// From inside a loan, with money in hand, every door is still closed:
    /// rescue, the rate, the adapters' callback, a second loan, and
    /// pulling the tokens straight out.
    function test_attack_everyDoorFromInsideALoan() public {
        _accrue();
        uint256[4] memory before = _held();
        uint256 amount = 100_000e6;
        uint256 owed = agg.quote1(c, amount);
        usdc.mint(address(evil), owed - amount);

        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](10);
        s[0] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (c, address(evil), 1)), false);
        s[1] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (NATIVE, address(evil), 1)), false);
        s[2] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.rescue, (w1, address(evil), 1)), false);
        s[3] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.setAggregatorFee, (0)), false);
        s[4] = ScriptedStrategy.Call(address(agg), 0, abi.encodeCall(agg.onLoan, (address(evil), "")), false);
        s[5] = ScriptedStrategy.Call(
            address(agg), 0, abi.encodeCall(agg.borrow, (One.a(t), One.u(1e6), address(evil), "")), false
        );
        s[6] = ScriptedStrategy.Call(
            c, 0, abi.encodeWithSignature("transferFrom(address,address,uint256)", address(agg), address(evil), 1), false
        );
        s[7] = ScriptedStrategy.Call(
            w1, 0, abi.encodeWithSignature("transferFrom(address,address,uint256)", address(agg), address(evil), 1), false
        );
        s[8] = ScriptedStrategy.Call(address(agg), 0, abi.encodeWithSignature("transferOwnership(address)", evil), false);
        s[9] = _send(c, owed);
        agg.borrow(One.a(c), One.u(amount), address(evil), abi.encode(s));

        for (uint256 i; i < 9; ++i) assertFalse(evil.succeeded(i), "a door was open");
        assertEq(evil.results(0), abi.encodeWithSelector(FlashAggregator.NotOwner.selector));
        assertEq(evil.results(4), abi.encodeWithSelector(FlashAggregator.NoActiveLoan.selector));
        assertEq(evil.results(5), abi.encodeWithSelector(FlashAggregator.Busy.selector));
        assertEq(agg.aggregatorFee(), MAX);
        assertEq(agg.owner(), owner);
        before[0] += _own(amount);
        _assertHeld(before, "only this loan's fee was added");
    }

    function test_attack_reenterAndForgedCallbackStillFail() public {
        _accrue();
        uint256[4] memory before = _held();
        _fundStrategy(c, 1_000e6);
        vm.expectRevert(FlashAggregator.Busy.selector);
        agg.borrow(One.a(c), One.u(100_000e6), address(strat), _data(TestStrategy.Mode.Reenter));
        vm.expectRevert(FlashAggregator.NoActiveLoan.selector);
        agg.borrow(
            One.a(c), One.u(100_000e6), address(strat), abi.encode(TestStrategy.Mode.FakeCallback, address(0), bytes("x"))
        );
        // called cold, by anyone: the callback pays nobody
        vm.prank(mallory);
        vm.expectRevert(FlashAggregator.NoActiveLoan.selector);
        agg.onLoan(mallory, "");
        _assertHeld(before, "nothing moved");
    }

    /// Other people's loans, of the same token or another, leave the fees
    /// held where they are and only add their own.
    function test_feesHeld_surviveEveryoneElsesLoans() public {
        (uint256 feeUsdc, uint256 feeUsdt, uint256 feeW1, uint256 feeEth) = _accrue();
        uint256[] memory own = _honest(_l(w1, NATIVE, c), _n(60 ether, 90 ether, 1_500_000e6));
        _honest(One.a(w2), One.u(50 ether));
        assertEq(_bal(c, address(agg)), feeUsdc + own[2]);
        assertEq(_bal(t, address(agg)), feeUsdt);
        assertEq(_bal(w1, address(agg)), feeW1 + own[0]);
        assertEq(address(agg).balance, feeEth + own[1]);
    }

    /// Any mix of honest loans and cheats, at any rate: what the aggregator
    /// holds only ever goes up, and by exactly the fee of each loan that went
    /// through.
    function testFuzz_feesHeldOnlyGrowByExactlyTheFee(uint256 seed, uint256 rate) public {
        _setFee(bound(rate, 0, MAX));
        uint256[4] memory expected;
        address[4] memory coins = [c, t, w1, NATIVE];
        uint256[4] memory most = [uint256(1_500_000e6), 250_000e6, 100 ether, 140 ether];

        for (uint256 step; step < 8; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 k = seed % 4;
            uint256 amount = bound(seed >> 8, 1, most[k]);
            uint256 owed = agg.quote1(coins[k], amount);
            uint256 kind = (seed >> 200) % 3;

            if (kind == 0) {
                // honest
                if (coins[k] == NATIVE) vm.deal(address(evil), owed - amount);
                else _give(coins[k], address(evil), owed - amount);
                agg.borrow(One.a(coins[k]), One.u(amount), address(evil), _script1(_send(coins[k], owed)));
                expected[k] += _own(amount);
            } else if (kind == 1) {
                // short by up to everything the aggregator holds of that coin
                uint256 shortBy = bound(seed >> 100, 1, expected[k] == 0 ? 1 : expected[k]);
                if (shortBy > owed) shortBy = owed;
                if (coins[k] == NATIVE) vm.deal(address(evil), owed - amount);
                else _give(coins[k], address(evil), owed - amount);
                vm.expectRevert(
                    abi.encodeWithSelector(
                        FlashAggregator.StrategyDidNotRepay.selector,
                        coins[k],
                        expected[k] + owed - shortBy,
                        expected[k] + owed
                    )
                );
                agg.borrow(One.a(coins[k]), One.u(amount), address(evil), _script1(_send(coins[k], owed - shortBy)));
                // take the unused fee money back out of the attacker, so the next step starts clean
                if (coins[k] == NATIVE) vm.deal(address(evil), 0);
                else evil.run(coins[k], abi.encodeWithSignature("transfer(address,uint256)", address(1), owed - amount));
            } else {
                // a stranger tries the owner's functions
                vm.startPrank(mallory);
                vm.expectRevert(FlashAggregator.NotOwner.selector);
                agg.rescue(coins[k], mallory, 1);
                vm.expectRevert(FlashAggregator.NotOwner.selector);
                agg.setAggregatorFee(0);
                vm.stopPrank();
            }
            _assertHeld(expected, "held = the fees of the loans that went through");
        }

        // and all of it is the owner's to take out
        vm.startPrank(owner);
        for (uint256 k; k < 4; ++k) {
            agg.rescue(coins[k], treasury, expected[k]);
            assertEq(_balance(coins[k], treasury), expected[k]);
        }
        vm.stopPrank();
        uint256[4] memory nothing;
        _assertHeld(nothing, "taken out");
    }
}
