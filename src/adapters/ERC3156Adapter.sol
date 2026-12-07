// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IERC3156FlashLender {
    function maxFlashLoan(address token) external view returns (uint256);
    function flashFee(address token, uint256 amount) external view returns (uint256);
    function flashLoan(address receiver, address token, uint256 amount, bytes calldata data) external returns (bool);
}

/// Any lender that follows the ERC-3156 flash-loan standard: MakerDAO's DAI
/// flash mint, flash-mintable tokens, many lending markets and vaults.
///
/// lender = the ERC-3156 lender.
/// param  = unused (0).
contract ERC3156Adapter is BaseAdapter {
    using SafeToken for address;

    bytes32 private constant CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address lender, address token, uint96) external view returns (uint96) {
        _requireContract(lender);
        _requireToken(lender, token);
        try IERC3156FlashLender(lender).maxFlashLoan(token) returns (uint256) {}
        catch {
            revert BadSource(lender, "not an ERC-3156 lender");
        }
        return 0;
    }

    function liquidity(address lender, address token, uint96) external view returns (uint256 available, uint256 rate) {
        available = IERC3156FlashLender(lender).maxFlashLoan(token);
        if (available == 0) return (0, 0);
        // A lender that reports a practically unlimited amount (flash mints)
        // is capped, to keep its own fee maths and ours in range.
        if (available > type(uint128).max) available = type(uint128).max;
        // The standard has no "rate", so price the whole amount.
        rate = (IERC3156FlashLender(lender).flashFee(token, available) * 1e18) / available;
    }

    function feeOn(address lender, address token, uint96, uint256 amount) external view returns (uint256) {
        return IERC3156FlashLender(lender).flashFee(token, amount);
    }

    function _borrow(address lender, address token, uint96, uint256 amount, bytes memory data) internal override {
        IERC3156FlashLender(lender).flashLoan(address(this), token, amount, data);
    }

    function onFlashLoan(address, address token, uint256 amount, uint256 charged, bytes calldata data)
        external
        returns (bytes32)
    {
        (,, uint256 fee, bytes memory ctx) = _begin(data);
        if (charged > fee) revert FeeTooHigh(charged, fee);
        token.safeTransfer(core, amount);
        _handoff(address(this), ctx);
        // the lender pulls principal + fee from us right after we return
        token.forceApprove(msg.sender, amount + charged);
        return CALLBACK_SUCCESS;
    }
}
