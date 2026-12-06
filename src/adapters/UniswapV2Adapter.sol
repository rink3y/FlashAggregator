// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// Uniswap V2 and every fork of it (Sushi, Pancake V2, ...), using flash swaps.
///
/// lender = the pair.
/// param  = the pair's swap fee in parts-per-million when you add the source:
///          0 means 3000 (0.30%); use e.g. 2500 for a 0.25% fork.
///          Stored as: bits 0-23 fee ppm, bit 24 "token is token0".
contract UniswapV2Adapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant PPM = 1_000_000;
    uint96 private constant DEFAULT_FEE_PPM = 3000;
    uint96 private constant IS_TOKEN0 = 1 << 24;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address pair, address token, uint96 param) external view returns (uint96) {
        _requireContract(pair);
        try IV2Pair(pair).getReserves() returns (uint112, uint112, uint32) {}
        catch {
            revert BadSource(pair, "not a V2 pair");
        }
        uint96 fee = param == 0 ? DEFAULT_FEE_PPM : param;
        if (fee >= PPM) revert BadSource(pair, "fee must be below 1000000 ppm");
        if (IV2Pair(pair).token0() == token) return fee | IS_TOKEN0;
        if (IV2Pair(pair).token1() == token) return fee;
        revert BadSource(pair, "pair does not hold this token");
    }

    /// 99.9% of the reserve: swap() needs amountOut strictly below it.
    function liquidity(address pair, address, uint96 param) external view returns (uint256 available, uint256 rate) {
        (uint112 r0, uint112 r1,) = IV2Pair(pair).getReserves();
        uint256 fee = param & 0xFFFFFF;
        available = (uint256((param & IS_TOKEN0) != 0 ? r0 : r1) * 999) / 1000;
        // A "0.30%" pair really costs ~0.3009%: repay = amount * 1000 / 997.
        rate = (fee * 1e18) / (PPM - fee);
    }

    /// The pair's k-check needs repay * (1e6 - fee) >= amount * 1e6,
    /// so repay = ceil(amount * 1e6 / (1e6 - fee)).
    function feeOn(address, address, uint96 param, uint256 amount) external pure returns (uint256) {
        uint256 d = PPM - (param & 0xFFFFFF);
        return (amount * PPM + d - 1) / d - amount;
    }

    function _borrow(address pair, address, uint96 param, uint256 amount, bytes memory data) internal override {
        // non-empty data makes the pair do a flash swap
        if ((param & IS_TOKEN0) != 0) IV2Pair(pair).swap(amount, 0, address(this), data);
        else IV2Pair(pair).swap(0, amount, address(this), data);
    }

    // Forks rename the callback (pancakeCall, sushiCall, ...) but keep its
    // arguments; the fallback catches those. Safety comes from _begin(), which
    // only accepts the pair we are borrowing from.
    function uniswapV2Call(address, uint256, uint256, bytes calldata) external {
        _onCallback();
    }

    fallback() external {
        _onCallback();
    }

    function _onCallback() private {
        (,,, bytes memory data) = abi.decode(msg.data[4:], (address, uint256, uint256, bytes));
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        token.safeTransfer(core, amount);
        _handoff(msg.sender, ctx); // the aggregator repays the pair directly
    }
}
