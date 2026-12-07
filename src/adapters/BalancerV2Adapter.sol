// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IBalancerV2Vault {
    function getProtocolFeesCollector() external view returns (address);
    function flashLoan(address recipient, address[] memory tokens, uint256[] memory amounts, bytes memory userData)
        external;
}

interface IProtocolFeesCollector {
    function getFlashLoanFeePercentage() external view returns (uint256);
}

/// Balancer V2 and its forks (Beethoven X, ...). The Vault lends anything it holds.
///
/// lender = the Vault. Add it once per token you want to borrow from it.
/// param  = unused (0).
contract BalancerV2Adapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address vault, address token, uint96) external view returns (uint96) {
        _requireContract(vault);
        _requireToken(vault, token);
        try IBalancerV2Vault(vault).getProtocolFeesCollector() returns (address) {}
        catch {
            revert BadSource(vault, "not a Balancer V2 vault");
        }
        return 0;
    }

    function liquidity(address vault, address token, uint96) external view returns (uint256 available, uint256 rate) {
        return (token.balanceOf(vault), _feePercentage(vault)); // already scaled by 1e18
    }

    /// fee = amount * percentage / 1e18, rounded up — the Vault's mulUp.
    function feeOn(address vault, address, uint96, uint256 amount) external view returns (uint256) {
        uint256 product = amount * _feePercentage(vault);
        return product == 0 ? 0 : (product - 1) / 1e18 + 1;
    }

    function _feePercentage(address vault) private view returns (uint256) {
        return IProtocolFeesCollector(IBalancerV2Vault(vault).getProtocolFeesCollector()).getFlashLoanFeePercentage();
    }

    function _borrow(address vault, address token, uint96, uint256 amount, bytes memory data) internal override {
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = token;
        amounts[0] = amount;
        IBalancerV2Vault(vault).flashLoan(address(this), tokens, amounts, data);
    }

    function receiveFlashLoan(address[] memory, uint256[] memory, uint256[] memory feeAmounts, bytes memory data)
        external
    {
        (address token, uint256 amount, uint256 fee, bytes memory ctx) = _begin(data);
        if (feeAmounts[0] > fee) revert FeeTooHigh(feeAmounts[0], fee);
        token.safeTransfer(core, amount);
        _handoff(msg.sender, ctx); // the aggregator repays the Vault directly
    }
}
