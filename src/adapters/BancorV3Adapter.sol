// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IBancorNetwork {
    function flashLoan(address token, uint256 amount, address recipient, bytes calldata data) external;
}

interface IBancorSettings {
    function flashLoanFeePPM(address token) external view returns (uint32);
    function isTokenWhitelisted(address token) external view returns (bool);
}

/// Bancor V3. Everything the protocol holds sits in one vault, and the network
/// contract lends any whitelisted token out of it.
///
/// The network does not say where its vault and its settings are, so they are
/// given here once, when the adapter is deployed.
///
/// lender = the BancorNetwork contract this adapter was deployed for.
/// param  = unused (0).
///
/// ERC-20 only: the ETH Bancor holds is not borrowed through here.
contract BancorV3Adapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant PPM = 1_000_000;

    address public immutable network;
    address public immutable vault;
    address public immutable settings;

    constructor(address core_, address network_, address vault_, address settings_) BaseAdapter(core_) {
        _requireContract(network_);
        _requireContract(vault_);
        _requireContract(settings_);
        network = network_;
        vault = vault_;
        settings = settings_;
    }

    function prepare(address lender, address token, uint96) external view returns (uint96) {
        if (lender != network) revert BadSource(lender, "not this adapter's Bancor network");
        try IBancorSettings(settings).flashLoanFeePPM(token) returns (uint32) {}
        catch {
            revert BadSource(settings, "not Bancor's network settings");
        }
        return 0;
    }

    /// What the vault holds. Nothing while the token is not whitelisted: the
    /// network refuses those (its own BNT is always allowed, and reports as
    /// not whitelisted, so the loan itself is the check for it).
    function liquidity(address, address token, uint96) external view returns (uint256 available, uint256 rate) {
        available = token.balanceOf(vault);
        rate = uint256(IBancorSettings(settings).flashLoanFeePPM(token)) * 1e12;
    }

    /// fee = floor(amount * fee / 1e6) — Bancor rounds down.
    function feeOn(address, address token, uint96, uint256 amount) external view returns (uint256) {
        return (amount * IBancorSettings(settings).flashLoanFeePPM(token)) / PPM;
    }

    function _borrow(address lender, address token, uint96, uint256 amount, bytes memory data) internal override {
        // the network pays, and calls back, whoever is named as recipient
        IBancorNetwork(lender).flashLoan(token, amount, address(this), data);
    }

    function onFlashLoan(address, address, uint256, uint256 charged, bytes calldata data) external {
        (address token, uint256 amount, uint256 fee, bytes memory ctx) = _begin(data);
        if (charged > fee) revert FeeTooHigh(charged, fee);
        token.safeTransfer(core, amount);
        _handoff(msg.sender, ctx); // the aggregator repays the network directly
    }
}
