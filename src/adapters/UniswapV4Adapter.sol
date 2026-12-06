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

/// Uniswap V4. All pools live in one PoolManager, and anything it holds can be
/// taken for free as long as it is back before unlock() returns.
///
/// lender = the PoolManager. Add it once per token you want to borrow from it.
/// param  = unused (0).
///
/// ERC-20 only: native ETH held by V4 pools is not borrowed through here.
contract UniswapV4Adapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address manager, address, uint96) external view returns (uint96) {
        _requireContract(manager);
        return 0;
    }

    function liquidity(address manager, address token, uint96) external view returns (uint256 available, uint256) {
        return (token.balanceOf(manager), 0);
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
        // Paying the PoolManager is sync -> transfer -> settle, with nothing in
        // between, so the repayment comes here first.
        IPoolManager(msg.sender).sync(token);
        token.safeTransfer(msg.sender, amount);
        IPoolManager(msg.sender).settle();
        return "";
    }
}
