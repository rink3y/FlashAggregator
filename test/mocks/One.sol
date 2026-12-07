// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";

/// The aggregator takes lists of tokens and amounts. Most tests borrow one
/// token at a time; these wrap the one-token case so they stay readable:
///
///   using One for FlashAggregator;
///   agg.borrow1(token, amount, strategy, data);
///
/// Each of them makes exactly one call to the aggregator, so vm.prank and
/// vm.expectRevert in front of one still apply to that call.
library One {
    function a(address x) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = x;
    }

    function u(uint256 x) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = x;
    }

    function borrow1(FlashAggregator agg, address token, uint256 amount, address strategy, bytes memory data)
        internal
    {
        agg.borrow(a(token), u(amount), strategy, data);
    }

    function borrowWith1(
        FlashAggregator agg,
        address token,
        uint256 amount,
        address strategy,
        bytes memory data,
        uint256 maxFee,
        address[] memory skip
    ) internal {
        agg.borrowWith(a(token), u(amount), strategy, data, u(maxFee), skip);
    }

    /// The calldata of a one-token borrow().
    function borrowCall(address token, uint256 amount, address strategy, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(FlashAggregator.borrow, (a(token), u(amount), strategy, data));
    }

    function quote1(FlashAggregator agg, address token, uint256 amount) internal view returns (uint256) {
        return _first(agg.quote(a(token), u(amount)));
    }

    function quoteWith1(FlashAggregator agg, address token, uint256 amount, address[] memory skip)
        internal
        view
        returns (uint256)
    {
        return _first(agg.quoteWith(a(token), u(amount), skip));
    }

    function plan1(FlashAggregator agg, address token, uint256 amount)
        internal
        view
        returns (FlashAggregator.Leg[] memory legs, uint256 totalFee)
    {
        uint256[] memory fees;
        (legs, fees) = agg.plan(a(token), u(amount));
        totalFee = _first(fees);
    }

    function planWith1(FlashAggregator agg, address token, uint256 amount, address[] memory skip)
        internal
        view
        returns (FlashAggregator.Leg[] memory legs, uint256 totalFee)
    {
        uint256[] memory fees;
        (legs, fees) = agg.planWith(a(token), u(amount), skip);
        totalFee = _first(fees);
    }

    // After vm.expectRevert the call "returns" an empty list.
    function _first(uint256[] memory list) private pure returns (uint256) {
        return list.length == 0 ? 0 : list[0];
    }
}

/// A strategy written for one token at a time: it refuses a loan of several,
/// and gets the single token, amount and fee the way a one-token strategy
/// thinks of them.
abstract contract OneLoanStrategy is IFlashStrategy {
    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable virtual {
        require(tokens.length == 1, "strategy: one token at a time");
        _execute(initiator, tokens[0], amounts[0], fees[0], data);
    }

    function _execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        internal
        virtual;
}
