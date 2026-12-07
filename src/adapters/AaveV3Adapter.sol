// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IAavePool {
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
    function flashLoanSimple(
        address receiverAddress,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;
}

/// Aave V3 and its forks (Spark, ...), using flashLoanSimple.
///
/// lender = the Pool. Add it once per token you want to borrow from it.
/// param  = unused (0).
contract AaveV3Adapter is BaseAdapter {
    using SafeToken for address;

    uint256 private constant BPS = 10_000;
    // bits of the reserve configuration word
    uint256 private constant ACTIVE = 1 << 56;
    uint256 private constant PAUSED = 1 << 60;
    uint256 private constant FLASHLOAN_ENABLED = 1 << 63;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address pool, address token, uint96) external view returns (uint96) {
        _requireContract(pool);
        _requireToken(pool, token);
        try IAavePool(pool).FLASHLOAN_PREMIUM_TOTAL() returns (uint128) {}
        catch {
            revert BadSource(pool, "not an Aave V3 pool");
        }
        (, address aToken) = _reserve(pool, token);
        if (aToken == address(0)) revert BadSource(pool, "pool has no reserve for this token");
        return 0;
    }

    /// What the reserve can pay out, when it allows flash loans. That is the
    /// smallest of three numbers:
    ///  - what sits in the reserve's aToken;
    ///  - the aToken's supply: a reserve nobody has supplied to cannot
    ///    flash-lend (Aave divides the premium by that supply), even if someone
    ///    sent tokens straight to its aToken;
    ///  - on newer Aave versions, the reserve's "virtual" balance, which is what
    ///    Aave itself counts and is a little below the real balance.
    function liquidity(address pool, address token, uint96) external view returns (uint256 available, uint256 rate) {
        (uint256 config, address aToken) = _reserve(pool, token);
        if (aToken == address(0)) return (0, 0);
        if ((config & ACTIVE) == 0 || (config & PAUSED) != 0 || (config & FLASHLOAN_ENABLED) == 0) return (0, 0);
        available = token.balanceOf(aToken);
        uint256 supplied = _totalSupply(aToken);
        if (supplied < available) available = supplied;
        // getVirtualUnderlyingBalance(token): absent on older versions and forks
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(0x6fb07f96, token));
        if (ok && ret.length >= 32) {
            uint256 counted = abi.decode(ret, (uint256));
            if (counted < available) available = counted;
        }
        if (available == 0) return (0, 0);
        rate = uint256(IAavePool(pool).FLASHLOAN_PREMIUM_TOTAL()) * 1e14; // basis points -> 1e18
    }

    /// Rounded up. Aave versions differ on rounding (half-up or up); the pool
    /// only ever pulls what it actually charges, never more than this. When it
    /// charges 1 wei less, that wei stays in this adapter (see rescue()).
    function feeOn(address pool, address, uint96, uint256 amount) external view returns (uint256) {
        return (amount * IAavePool(pool).FLASHLOAN_PREMIUM_TOTAL() + BPS - 1) / BPS;
    }

    /// getReserveData(token): word 0 is the configuration, word 8 the aToken.
    /// Read raw so that it works across V3 versions, whose struct tails differ.
    function _reserve(address pool, address token) private view returns (uint256 config, address aToken) {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(0x35ea6a75, token));
        if (!ok || ret.length < 288) return (0, address(0));
        assembly {
            config := mload(add(ret, 32))
            aToken := mload(add(ret, 288))
        }
    }

    function _totalSupply(address aToken) private view returns (uint256) {
        (bool ok, bytes memory ret) = aToken.staticcall(abi.encodeWithSelector(0x18160ddd));
        return ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
    }

    function _borrow(address pool, address token, uint96, uint256 amount, bytes memory data) internal override {
        IAavePool(pool).flashLoanSimple(address(this), token, amount, data, 0);
    }

    function executeOperation(address asset, uint256 amount, uint256 premium, address, bytes calldata data)
        external
        returns (bool)
    {
        (,, uint256 fee, bytes memory ctx) = _begin(data);
        if (premium > fee) revert FeeTooHigh(premium, fee);
        asset.safeTransfer(core, amount);
        _handoff(address(this), ctx);
        // the pool pulls principal + premium from us right after we return
        asset.forceApprove(msg.sender, amount + premium);
        return true;
    }
}
