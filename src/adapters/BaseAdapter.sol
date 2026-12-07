// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IFlashAdapter} from "../interfaces/IFlashAdapter.sol";
import {IFlashCore} from "../interfaces/IFlashCore.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

/// Shared plumbing for every adapter. An adapter keeps no money: what it gets
/// from a lender goes to the aggregator in the same call.
///
/// A new adapter implements prepare / liquidity / feeOn, _borrow (call the
/// lender's flash-loan function with `data`) and the lender's callback, which:
///   1. calls _begin(data) — rejects anyone but the lender being borrowed from
///   2. gets `amount` of `token` to the aggregator
///   3. calls _handoff(repayTo, ctx)
///   4. finishes the repayment if the lender needs more than a plain transfer
abstract contract BaseAdapter is IFlashAdapter {
    using SafeToken for address;

    address public immutable core;

    /// The lender whose callback is expected: set by borrow(), cleared by the callback.
    address private constant NOBODY = address(1);
    address private _expected = NOBODY;

    error NotCore();
    error NotCoreOwner();
    error UnexpectedCallback(address caller);
    error BadSource(address lender, string reason);
    error FeeTooHigh(uint256 charged, uint256 planned);
    error NativeTransferFailed();

    constructor(address core_) {
        if (core_.code.length == 0) revert NotCore();
        core = core_;
    }

    function borrow(address lender, address token, uint96 param, uint256 amount, uint256 fee, bytes calldata ctx)
        external
    {
        if (msg.sender != core) revert NotCore();
        _expected = lender;
        _borrow(lender, token, param, amount, abi.encode(token, amount, fee, ctx));
    }

    /// Start the flash loan on `lender`, passing `data` through to its callback.
    function _borrow(address lender, address token, uint96 param, uint256 amount, bytes memory data)
        internal
        virtual;

    /// First line of every lender callback.
    function _begin(bytes memory data)
        internal
        returns (address token, uint256 amount, uint256 fee, bytes memory ctx)
    {
        if (msg.sender != _expected) revert UnexpectedCallback(msg.sender);
        _expected = NOBODY;
        return abi.decode(data, (address, uint256, uint256, bytes));
    }

    /// When this returns, `amount + fee` has been sent to `repayTo`.
    function _handoff(address repayTo, bytes memory ctx) internal {
        IFlashCore(core).onLoan(repayTo, ctx);
    }

    /// token = address(0) sends native ETH.
    function _send(address token, address to, uint256 amount) internal {
        if (token == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            token.safeTransfer(to, amount);
        }
    }

    function _held(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : token.balanceOf(who);
    }

    /// For the adapters whose lender holds tokens only.
    function _requireToken(address lender, address token) internal pure {
        if (token == address(0)) revert BadSource(lender, "this lender does not lend native ETH");
    }

    function _requireContract(address lender) internal view {
        if (lender.code.length == 0) revert BadSource(lender, "no contract at address");
    }

    /// Recover anything that ended up here. Only the aggregator's owner.
    function rescue(address token, address to, uint256 amount) external {
        if (msg.sender != IFlashCore(core).owner()) revert NotCoreOwner();
        _send(token, to, amount);
    }
}
