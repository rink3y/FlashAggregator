// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// Implement this in your own contract to receive a loan from FlashAggregator.
///
/// execute() is called once, with everything borrowed already in hand.
/// tokens / amounts / fees are lists of the same length, in the order they were
/// given to borrow(). A loan of one token has lists of length 1.
///
/// initiator = the address that called borrow(). Anyone can call borrow() and
///     name ANY strategy, so your strategy MUST check both, e.g.
///     require(msg.sender == AGGREGATOR && initiator == address(this));
///     otherwise a stranger can make your strategy pay their fees.
///
/// tokens[i] != address(0): amounts[i] of tokens[i] is already in your contract.
///     Before returning, transfer amounts[i] + fees[i] of it to msg.sender.
/// tokens[i] == address(0): amounts[i] of native ETH arrives as msg.value of this call.
///     Before returning, send amounts[i] + fees[i] native ETH to msg.sender, e.g.
///     (bool ok, ) = payable(msg.sender).call{value: amounts[i] + fees[i]}("");
///
/// fees[i] is everything owed on top of amounts[i]: the lenders' fees plus the
///     aggregator's own (at most 0.001% of the amount, and 0 unless its owner set one).
///
/// The fees are decided when the transaction runs, from whatever the cheapest
///     lenders charge at that moment. If your strategy pays them out of its own
///     balance, cap them: borrow with borrowWith(..., maxFees, skip), or
///     require(fees[i] <= ...) here.
///
/// Anything you keep above that is your profit.
interface IFlashStrategy {
    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable;
}
