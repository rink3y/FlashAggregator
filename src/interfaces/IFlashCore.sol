// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// What an adapter needs from the aggregator.
interface IFlashCore {
    function owner() external view returns (address);

    /// Called by an adapter from inside its lender's callback, once the borrowed
    /// funds are in the aggregator. The aggregator opens the next loan (or runs
    /// the strategy) and, before returning, sends `amount + fee` to `repayTo`.
    ///
    /// repayTo = where this lender's repayment has to land: the lender itself
    ///     when it just checks its balance (Uniswap V2/V3, Balancer), or the
    ///     adapter when the lender pulls the money from its borrower (Aave,
    ///     ERC-3156, Morpho) or needs extra calls around the payment (Uniswap V4).
    /// ctx     = the bytes the aggregator passed to IFlashAdapter.borrow, unchanged.
    function onLoan(address repayTo, bytes calldata ctx) external;
}
