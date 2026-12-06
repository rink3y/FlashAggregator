// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IAlgebraPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function liquidity() external view returns (uint128);
    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external;
}

/// Algebra pools (QuickSwap V3, Thena Fusion, Camelot V3 and V4, SwapX, ...).
/// They look like Uniswap V3 pools but have no fixed fee tier: the swap fee
/// moves with the market, and what a flash loan costs depends on the version.
///
/// lender = the pool.
/// param  = 0 when you add the source: the adapter works it out.
///            - Algebra Integral (Camelot V4, SwapX, ...): a flat 0.01%.
///            - Algebra V1 (QuickSwap V3, Thena Fusion): the pool's current
///              swap fee, read from the pool for every loan.
///          Non-zero: a fixed flash fee you name, in parts-per-million. Needed
///          for Camelot V3, a V1 fork that charges a flat 0.01%: use 100.
///          Stored as: bits 0-23 fixed fee ppm (0 = work it out),
///          bit 24 "token is token0".
///
/// If the wrong one is chosen the loan reverts with FeeTooHigh, or pays the
/// pool more than it asked for; it cannot lose more than that fee.
contract AlgebraAdapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant PPM = 1_000_000;
    uint256 private constant INTEGRAL_FLASH_FEE = 100;
    uint96 private constant IS_TOKEN0 = 1 << 24;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address pool, address token, uint96 param) external view returns (uint96) {
        _requireContract(pool);
        if (param >= PPM) revert BadSource(pool, "fee must be below 1000000 ppm");
        try IAlgebraPool(pool).liquidity() returns (uint128) {}
        catch {
            revert BadSource(pool, "not an Algebra pool");
        }
        (bool ok,) = _liveFee(pool);
        if (!ok) revert BadSource(pool, "not an Algebra pool");
        if (IAlgebraPool(pool).token0() == token) return param | IS_TOKEN0;
        if (IAlgebraPool(pool).token1() == token) return param;
        revert BadSource(pool, "pool does not hold this token");
    }

    /// 99.9% of the pool's balance. flash() reverts when there is no in-range
    /// liquidity, so such a pool lends nothing.
    function liquidity(address pool, address token, uint96 param)
        external
        view
        returns (uint256 available, uint256 rate)
    {
        if (IAlgebraPool(pool).liquidity() == 0) return (0, 0);
        available = (token.balanceOf(pool) * 999) / 1000;
        rate = _fee(pool, param) * 1e12;
    }

    /// fee = ceil(amount * fee / 1e6) — the rounding the pool uses.
    function feeOn(address pool, address, uint96 param, uint256 amount) external view returns (uint256) {
        return (amount * _fee(pool, param) + PPM - 1) / PPM;
    }

    function _fee(address pool, uint96 param) private view returns (uint256 fee) {
        fee = param & 0xFFFFFF;
        if (fee != 0) return fee;
        // Only Integral pools have fee(); their flash fee is a constant.
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("fee()"));
        if (ok && ret.length == 32) return INTEGRAL_FLASH_FEE;
        (ok, fee) = _liveFee(pool);
        if (!ok) revert BadSource(pool, "pool does not report its fee");
    }

    /// globalState() starts with (price, tick, fee, ...) on every Algebra version.
    function _liveFee(address pool) private view returns (bool ok, uint256 fee) {
        bytes memory ret;
        (ok, ret) = pool.staticcall(abi.encodeWithSignature("globalState()"));
        if (!ok || ret.length < 96) return (false, 0);
        (,, fee) = abi.decode(ret, (uint256, uint256, uint256));
        ok = fee < PPM;
    }

    function _borrow(address pool, address, uint96 param, uint256 amount, bytes memory data) internal override {
        // the pool pays the aggregator directly and calls us back
        if ((param & IS_TOKEN0) != 0) IAlgebraPool(pool).flash(core, amount, 0, data);
        else IAlgebraPool(pool).flash(core, 0, amount, data);
    }

    function algebraFlashCallback(uint256, uint256, bytes calldata) external {
        _onCallback();
    }

    // forks that renamed the callback but kept its arguments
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
