// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// Implement this in your own contract to receive a loan from FlashAggregator.
///
/// initiator = the address that called borrow(). Anyone can call borrow() and
///     name ANY strategy, so your strategy MUST check both, e.g.
///     require(msg.sender == AGGREGATOR && initiator == address(this));
///     otherwise a stranger can make your strategy pay their fees.
///
/// token != address(0): `amount` of `token` is already in your contract.
///     Before returning, transfer `amount + fee` of `token` to msg.sender.
/// token == address(0): `amount` of native ETH arrives as msg.value of this call.
///     Before returning, send `amount + fee` native ETH to msg.sender, e.g.
///     (bool ok, ) = payable(msg.sender).call{value: amount + fee}("");
///
/// `fee` is decided when the transaction runs, from whatever the cheapest
///     lenders charge at that moment. If your strategy pays it out of its own
///     balance, cap it: borrow with borrowWith(..., maxFee, skip), or
///     require(fee <= ...) here.
///
/// Anything you keep above that is your profit.
interface IFlashStrategy {
    function execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        payable;
}
