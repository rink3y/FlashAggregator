// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IInfinityVault {
    function lock(bytes calldata data) external returns (bytes memory);
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
}

/// PancakeSwap Infinity: one Vault holds every pool's tokens and lends them for
/// free until lock() returns. Like Uniswap V4, with different names.
/// lender = the Vault, param = unused (0).
/// Native BNB / ETH: add the Vault as a source of address(0).
contract PancakeInfinityAdapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address vault, address, uint96) external view returns (uint96) {
        _requireContract(vault);
        (bool ok, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("getLocker()"));
        if (!ok || ret.length != 32) revert BadSource(vault, "not a PancakeSwap Infinity vault");
        return 0;
    }

    function liquidity(address vault, address token, uint96) external view returns (uint256 available, uint256) {
        return (_held(token, vault), 0);
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function _borrow(address vault, address, uint96, uint256, bytes memory data) internal override {
        IInfinityVault(vault).lock(data);
    }

    function lockAcquired(bytes calldata data) external returns (bytes memory) {
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        IInfinityVault(msg.sender).take(token, core, amount);
        _handoff(address(this), ctx);
        // sync -> pay -> settle must not be interrupted, so the repayment comes here first
        IInfinityVault(msg.sender).sync(token);
        if (token == address(0)) {
            IInfinityVault(msg.sender).settle{value: amount}();
        } else {
            token.safeTransfer(msg.sender, amount);
            IInfinityVault(msg.sender).settle();
        }
        return "";
    }

    /// The aggregator's repayment of a native loan arrives here.
    receive() external payable {}
}
