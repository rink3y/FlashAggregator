// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
}

/// Uniswap V4: the PoolManager holds every pool's tokens and lends them for free
/// until unlock() returns.
/// lender = the PoolManager, param = unused (0).
/// Native ETH: add the PoolManager as a source of address(0).
contract UniswapV4Adapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address manager, address, uint96) external view returns (uint96) {
        _requireContract(manager);
        return 0;
    }

    function liquidity(address manager, address token, uint96) external view returns (uint256 available, uint256) {
        return (_held(token, manager), 0);
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function _borrow(address manager, address, uint96, uint256, bytes memory data) internal override {
        IPoolManager(manager).unlock(data);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        IPoolManager(msg.sender).take(token, core, amount);
        _handoff(address(this), ctx);
        // sync -> pay -> settle must not be interrupted, so the repayment comes here first
        IPoolManager(msg.sender).sync(token);
        if (token == address(0)) {
            IPoolManager(msg.sender).settle{value: amount}();
        } else {
            token.safeTransfer(msg.sender, amount);
            IPoolManager(msg.sender).settle();
        }
        return "";
    }

    /// The aggregator's repayment of a native loan arrives here.
    receive() external payable {}
}
