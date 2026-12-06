// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function liquidity() external view returns (uint128);
    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external;
}

/// Uniswap V3 and forks that kept flash() (Pancake V3, Aerodrome and Velodrome
/// Slipstream, Ramses / Shadow concentrated pools, ...).
///
/// lender = the pool.
/// param  = 0 when you add the source: the fee is what the pool's fee() says,
///          read for every loan. On Uniswap it never changes; on forks such as
///          Slipstream it moves from minute to minute.
///          Non-zero overrides it, in parts-per-million, for a fork whose flash
///          fee is not what fee() returns.
///          Stored as: bits 0-23 fixed fee ppm (0 = read it live),
///          bit 24 "token is token0".
contract UniswapV3Adapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant PPM = 1_000_000;
    uint96 private constant IS_TOKEN0 = 1 << 24;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address pool, address token, uint96 param) external view returns (uint96) {
        _requireContract(pool);
        uint96 fee = param;
        if (fee == 0) {
            try IV3Pool(pool).fee() returns (uint24) {}
            catch {
                revert BadSource(pool, "not a V3 pool");
            }
        }
        if (fee >= PPM) revert BadSource(pool, "fee must be below 1000000 ppm");
        try IV3Pool(pool).liquidity() returns (uint128) {}
        catch {
            revert BadSource(pool, "not a V3 pool");
        }
        if (IV3Pool(pool).token0() == token) return fee | IS_TOKEN0;
        if (IV3Pool(pool).token1() == token) return fee;
        revert BadSource(pool, "pool does not hold this token");
    }

    /// 99.9% of the pool's balance. flash() reverts when there is no in-range
    /// liquidity, so such a pool lends nothing.
    function liquidity(address pool, address token, uint96 param)
        external
        view
        returns (uint256 available, uint256 rate)
    {
        if (IV3Pool(pool).liquidity() == 0) return (0, 0);
        available = (token.balanceOf(pool) * 999) / 1000;
        rate = _fee(pool, param) * 1e12;
    }

    /// fee = ceil(amount * fee / 1e6) — the rounding the pool uses.
    function feeOn(address pool, address, uint96 param, uint256 amount) external view returns (uint256) {
        return (amount * _fee(pool, param) + PPM - 1) / PPM;
    }

    function _fee(address pool, uint96 param) private view returns (uint256 fee) {
        fee = param & 0xFFFFFF;
        if (fee == 0) fee = IV3Pool(pool).fee();
    }

    function _borrow(address pool, address, uint96 param, uint256 amount, bytes memory data) internal override {
        // the pool pays the aggregator directly and calls us back
        if ((param & IS_TOKEN0) != 0) IV3Pool(pool).flash(core, amount, 0, data);
        else IV3Pool(pool).flash(core, 0, amount, data);
    }

    // Forks rename the callback (pancakeV3FlashCallback, ...) but keep its
    // arguments; the fallback catches those.
    function uniswapV3FlashCallback(uint256, uint256, bytes calldata) external {
        _onCallback();
    }

    fallback() external {
        _onCallback();
    }

    function _onCallback() private {
        (uint256 fee0, uint256 fee1, bytes memory data) = abi.decode(msg.data[4:], (uint256, uint256, bytes));
        (,, uint256 fee, bytes memory ctx) = _begin(data);
        // only one side was borrowed, so the other fee is 0
        if (fee0 + fee1 > fee) revert FeeTooHigh(fee0 + fee1, fee);
        _handoff(msg.sender, ctx); // the aggregator repays the pool directly
    }
}
