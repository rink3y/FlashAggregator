// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// One adapter per lending protocol. It is the only code that knows how that
/// protocol's flash loan works; the aggregator only ever talks to this interface.
/// Supporting a new protocol = deploying a new adapter and calling addSource().
///
/// `lender` is the contract that holds the money: a pair/pool for Uniswap V2/V3,
/// the singleton for Uniswap V4 (PoolManager), Balancer (Vault), Aave (Pool)...
/// `param` is a small per-source setting whose meaning belongs to the adapter.
///
/// `token` = address(0) means native ETH itself. Only an adapter whose lender
/// holds native ETH accepts it in prepare(); it then delivers ETH (not a token)
/// to the aggregator and gets ETH back at `repayTo`. Every other adapter
/// rejects address(0).
interface IFlashAdapter {
    /// The aggregator this adapter serves. Only it may call borrow().
    function core() external view returns (address);

    /// Called once when the owner registers a source. Must revert with a clear
    /// reason if `lender` cannot lend `token` through this adapter. Returns the
    /// value the aggregator stores and hands back as `param` from then on, so an
    /// adapter can cache things it would otherwise re-read on every loan.
    function prepare(address lender, address token, uint96 param) external view returns (uint96 stored);

    /// How much of `token` can be borrowed from `lender` right now, and what it
    /// costs per unit borrowed, scaled by 1e18 (0.30% = 3e15). The rate is only
    /// used to rank sources cheapest-first.
    function liquidity(address lender, address token, uint96 param)
        external
        view
        returns (uint256 available, uint256 rate);

    /// Exact fee owed on top of `amount`, rounded the way the lender rounds it.
    function feeOn(address lender, address token, uint96 param, uint256 amount) external view returns (uint256 fee);

    /// Borrow `amount` of `token` from `lender`, deliver it to the aggregator and
    /// call IFlashCore.onLoan(repayTo, ctx) from inside the lender's callback.
    /// When onLoan returns, `amount + fee` is at `repayTo`; finish the repayment.
    function borrow(address lender, address token, uint96 param, uint256 amount, uint256 fee, bytes calldata ctx)
        external;
}
