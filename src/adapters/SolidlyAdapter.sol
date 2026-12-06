// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface ISolidlyPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function stable() external view returns (bool);
    function getReserves() external view returns (uint256 reserve0, uint256 reserve1, uint256 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// Solidly-style pools (Velodrome, Aerodrome, Thena, Equalizer, ...), volatile
/// and stable, using flash swaps. They work like Uniswap V2 pairs, except that
/// the swap fee is set by the DEX's factory and can be changed at any time, per
/// pool. So the fee is read from the factory for every loan instead of being
/// fixed when the source is added.
///
/// Deploy one of these per DEX, with that DEX's pool factory.
///
/// lender = the pool.
/// param  = unused (0).
///          Stored as: bit 0 "token is token0", bit 1 "stable pool".
///
/// The factory must report the fee in one of the ways these DEXes do:
///   getFee(pool, stable)  in basis points   Velodrome V2, Aerodrome
///   getRealFee(pool)      out of 1e18       Equalizer
///   getFee(stable)        in basis points   Velodrome V1, Thena
/// Ramses-style factories (they have pairFee) are refused: their pairs do not
/// take the fee the way the others do, and this adapter would overpay them.
/// For any other fork, use UniswapV2Adapter with the fee as its param.
contract SolidlyAdapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant BPS = 10_000;
    uint96 private constant IS_TOKEN0 = 1;
    uint96 private constant IS_STABLE = 2;

    address public immutable factory;

    constructor(address core_, address factory_) BaseAdapter(core_) {
        _requireContract(factory_);
        factory = factory_;
    }

    function prepare(address pool, address token, uint96) external view returns (uint96 stored) {
        _requireContract(pool);
        if (!_flag(factory, abi.encodeWithSignature("isPool(address)", pool))
                && !_flag(factory, abi.encodeWithSignature("isPair(address)", pool))) {
            revert BadSource(pool, "not a pool of this adapter's factory");
        }
        try ISolidlyPool(pool).stable() returns (bool isStable) {
            if (isStable) stored = IS_STABLE;
        } catch {
            revert BadSource(pool, "not a Solidly-style pool");
        }
        if (_answers(factory, abi.encodeWithSignature("pairFee(address)", pool))) {
            revert BadSource(pool, "Ramses-style pairs are not supported");
        }
        _fee(pool, stored); // reverts if the factory does not report one
        if (ISolidlyPool(pool).token0() == token) return stored | IS_TOKEN0;
        if (ISolidlyPool(pool).token1() == token) return stored;
        revert BadSource(pool, "pool does not hold this token");
    }

    /// 99.9% of the reserve: swap() needs amountOut strictly below it.
    /// Nothing while the DEX is paused.
    function liquidity(address pool, address, uint96 param) external view returns (uint256 available, uint256 rate) {
        if (_flag(factory, abi.encodeWithSignature("isPaused()"))) return (0, 0);
        (uint256 r0, uint256 r1,) = ISolidlyPool(pool).getReserves();
        (uint256 fee, uint256 one) = _fee(pool, param);
        available = (((param & IS_TOKEN0) != 0 ? r0 : r1) * 999) / 1000;
        rate = (fee * 1e18) / (one - fee);
    }

    /// The pool takes its fee out of what comes in, then requires its balance
    /// not to have dropped: repay - repay * fee >= amount,
    /// so repay = ceil(amount / (1 - fee)).
    function feeOn(address pool, address, uint96 param, uint256 amount) external view returns (uint256) {
        (uint256 fee, uint256 one) = _fee(pool, param);
        uint256 d = one - fee;
        return (amount * one + d - 1) / d - amount;
    }

    /// The pool's fee as a fraction: `fee` out of `one`.
    function _fee(address pool, uint96 param) private view returns (uint256 fee, uint256 one) {
        bool isStable = (param & IS_STABLE) != 0;
        one = BPS;
        (bool ok, bytes memory ret) = factory.staticcall(abi.encodeWithSignature("getFee(address,bool)", pool, isStable));
        if (!ok || ret.length != 32) {
            (ok, ret) = factory.staticcall(abi.encodeWithSignature("getRealFee(address)", pool));
            if (ok && ret.length == 32) one = 1e18;
        }
        if (!ok || ret.length != 32) {
            (ok, ret) = factory.staticcall(abi.encodeWithSignature("getFee(bool)", isStable));
        }
        if (!ok || ret.length != 32) revert BadSource(factory, "factory does not report a fee");
        fee = abi.decode(ret, (uint256));
        if (fee >= one) revert BadSource(factory, "fee must be below 100%");
    }

    function _flag(address target, bytes memory call) private view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(call);
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 1;
    }

    function _answers(address target, bytes memory call) private view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(call);
        return ok && ret.length == 32;
    }

    function _borrow(address pool, address, uint96 param, uint256 amount, bytes memory data) internal override {
        // non-empty data makes the pool call back before it checks its balances
        if ((param & IS_TOKEN0) != 0) ISolidlyPool(pool).swap(amount, 0, address(this), data);
        else ISolidlyPool(pool).swap(0, amount, address(this), data);
    }

    function hook(address, uint256, uint256, bytes calldata) external {
        _onCallback();
    }

    // forks that renamed the callback but kept its arguments
    fallback() external {
        _onCallback();
    }

    function _onCallback() private {
        (,,, bytes memory data) = abi.decode(msg.data[4:], (address, uint256, uint256, bytes));
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        token.safeTransfer(core, amount);
        _handoff(msg.sender, ctx); // the aggregator repays the pool directly
    }
}
