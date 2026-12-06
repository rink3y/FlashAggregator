// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IEulerVault {
    function asset() external view returns (address);
    function cash() external view returns (uint256);
    function hookConfig() external view returns (address hookTarget, uint32 hookedOps);
    function flashLoan(uint256 amount, bytes calldata data) external;
}

/// Euler V2. Every vault lends its one asset for free, as long as it is back
/// before flashLoan() returns.
///
/// lender = the vault. A vault holds a single token, so it can only be added
///          for that token.
/// param  = unused (0).
contract EulerV2Adapter is BaseAdapter {
    using SafeToken for address;

    /// The bit a vault's governor sets to switch flash loans off, or to route
    /// them through a hook contract. Either way we leave that vault alone.
    uint32 private constant OP_FLASHLOAN = 1 << 12;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address vault, address token, uint96) external view returns (uint96) {
        _requireContract(vault);
        try IEulerVault(vault).asset() returns (address asset) {
            if (asset != token) revert BadSource(vault, "vault does not hold this token");
        } catch {
            revert BadSource(vault, "not an Euler V2 vault");
        }
        try IEulerVault(vault).hookConfig() returns (address, uint32) {}
        catch {
            revert BadSource(vault, "not an Euler V2 vault");
        }
        return 0;
    }

    /// What the vault counts as its cash, and really holds.
    function liquidity(address vault, address token, uint96) external view returns (uint256 available, uint256) {
        (, uint32 hookedOps) = IEulerVault(vault).hookConfig();
        if ((hookedOps & OP_FLASHLOAN) != 0) return (0, 0);
        available = IEulerVault(vault).cash();
        uint256 held = token.balanceOf(vault);
        if (held < available) available = held;
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function _borrow(address vault, address, uint96, uint256 amount, bytes memory data) internal override {
        IEulerVault(vault).flashLoan(amount, data); // the vault sends the tokens here
    }

    function onFlashLoan(bytes calldata data) external {
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        token.safeTransfer(core, amount);
        _handoff(msg.sender, ctx); // the aggregator repays the vault directly
    }
}
