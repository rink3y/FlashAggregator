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

/// Algebra pools (QuickSwap V3, Thena Fusion, Camelot V3 / V4, SwapX, ...).
/// lender = the pool.
/// param  = 0: the adapter works the fee out (Integral: a flat 0.01%; V1: the
///          pool's current swap fee, read for every loan). Non-zero: a fixed
///          flash fee in ppm (Camelot V3 needs 100).
///          Stored as: bits 0-23 fee ppm, bit 24 "token is token0".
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

    /// 99.9% of the balance; nothing without in-range liquidity (flash() reverts).
    function liquidity(address pool, address token, uint96 param)
        external
        view
        returns (uint256 available, uint256 rate)
    {
        if (IAlgebraPool(pool).liquidity() == 0) return (0, 0);
        available = (token.balanceOf(pool) * 999) / 1000;
        rate = _fee(pool, param) * 1e12;
    }

    /// Rounded up, as the pool does.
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
        _handoff(msg.sender, ctx);
    }
}
