// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";

/// Helpers for tests that borrow several tokens in one loan: building the
/// lists, and the checks every such plan and loan must pass.
abstract contract Several is Base {
    // ---- list building ------------------------------------------------------

    function _l(address a, address b) internal pure returns (address[] memory r) {
        r = new address[](2);
        (r[0], r[1]) = (a, b);
    }

    function _l(address a, address b, address d) internal pure returns (address[] memory r) {
        r = new address[](3);
        (r[0], r[1], r[2]) = (a, b, d);
    }

    function _l(address a, address b, address d, address e) internal pure returns (address[] memory r) {
        r = new address[](4);
        (r[0], r[1], r[2], r[3]) = (a, b, d, e);
    }

    function _n(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        (r[0], r[1]) = (a, b);
    }

    function _n(uint256 a, uint256 b, uint256 d) internal pure returns (uint256[] memory r) {
        r = new uint256[](3);
        (r[0], r[1], r[2]) = (a, b, d);
    }

    function _n(uint256 a, uint256 b, uint256 d, uint256 e) internal pure returns (uint256[] memory r) {
        r = new uint256[](4);
        (r[0], r[1], r[2], r[3]) = (a, b, d, e);
    }

    function _none() internal pure returns (address[] memory) {}

    function _noLimit() internal pure returns (uint256[] memory) {}

    function _balance(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : _bal(token, who);
    }

    // ---- what every plan and every loan must satisfy ---------------------------

    /// The legs cover each amount exactly, add up to each fee, come grouped in
    /// the order the tokens were asked for, lend the right token, and no
    /// lender appears twice.
    function _assertPlanIsSane(
        address[] memory tokens,
        uint256[] memory amounts,
        FlashAggregator.Leg[] memory legs,
        uint256[] memory fees
    ) internal view {
        assertEq(fees.length, tokens.length);
        uint256[] memory covered = new uint256[](tokens.length);
        uint256[] memory fee = new uint256[](tokens.length);
        for (uint256 i; i < legs.length; ++i) {
            uint256 r = legs[i].index;
            covered[r] += legs[i].amount;
            fee[r] += legs[i].fee;
            if (i > 0) assertGe(r, legs[i - 1].index, "legs are grouped by token, in order");
            if (tokens[r] == address(0)) {
                assertTrue(
                    legs[i].token == address(0) || agg.isWrappedNative(legs[i].token),
                    "native comes from a lender of native ETH or from a WETH"
                );
            }
            else assertEq(legs[i].token, tokens[r], "leg lends the token it is for");
            for (uint256 j; j < i; ++j) assertTrue(legs[j].lender != legs[i].lender, "a lender is used once");
        }
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(covered[r], amounts[r], "legs cover the amount");
            assertEq(fee[r], fees[r], "legs add up to the fee");
        }
    }

    /// One honest loan of several tokens, with the strategy holding exactly the
    /// fees beforehand. Every lender ends with what it had plus its fee, the
    /// strategy with nothing, the aggregator with nothing.
    function _loan(address[] memory tokens, uint256[] memory amounts, address[] memory skip)
        internal
        returns (FlashAggregator.Leg[] memory legs, uint256[] memory fees)
    {
        (legs, fees) = agg.planWith(tokens, amounts, skip);
        _assertPlanIsSane(tokens, amounts, legs, fees);
        uint256[] memory repay = agg.quoteWith(tokens, amounts, skip);

        uint256[] memory lenderHad = new uint256[](legs.length);
        for (uint256 i; i < legs.length; ++i) {
            lenderHad[i] = _balance(legs[i].token, _holder(legs[i].lender, legs[i].token));
        }
        uint256[] memory stratHad = new uint256[](tokens.length);
        uint256 native;
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(repay[r], amounts[r] + fees[r], "quote = amount + fee");
            _fundStrategy(tokens[r], fees[r]);
            stratHad[r] = _balance(tokens[r], address(strat));
            if (tokens[r] == address(0)) native = amounts[r];
        }

        uint256 calls = strat.calls();
        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _data(TestStrategy.Mode.Repay), fees, skip);

        assertEq(strat.calls(), calls + 1, "the strategy is called once, with everything");
        assertEq(strat.lastInitiator(), alice);
        assertEq(strat.lastCount(), tokens.length);
        assertEq(strat.lastValue(), native, "native arrives as the value of the call");
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(strat.lastTokens(r), tokens[r]);
            assertEq(strat.lastAmounts(r), amounts[r]);
            assertEq(strat.lastFees(r), fees[r]);
            assertEq(strat.balancesDuringLoan(r), stratHad[r] + amounts[r], "held the whole amount during the loan");
            assertEq(_balance(tokens[r], address(strat)), stratHad[r] - fees[r], "paid exactly the fee");
            assertEq(_balance(tokens[r], address(agg)), 0, "nothing left in the aggregator");
        }
        for (uint256 i; i < legs.length; ++i) {
            assertApproxEqAbs(
                _balance(legs[i].token, _holder(legs[i].lender, legs[i].token)),
                lenderHad[i] + legs[i].fee,
                _slack(legs[i].lender),
                "lender has its money and its fee"
            );
            assertEq(_balance(legs[i].token, address(agg)), 0);
        }
        assertEq(address(agg).balance, 0);
    }

    function _skip1(address lender) internal pure returns (address[] memory skip) {
        skip = new address[](1);
        skip[0] = lender;
    }

    /// Where a lender keeps the token, when that is not the lender itself.
    function _holder(address lender, address) internal view virtual returns (address) {
        return lender;
    }

    /// How far a lender's income may be from the planned fee (rounding).
    function _slack(address) internal view virtual returns (uint256) {
        return 0;
    }
}
