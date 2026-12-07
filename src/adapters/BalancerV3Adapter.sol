// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IBalancerV3Vault {
    function unlock(bytes calldata data) external returns (bytes memory result);
    function sendTo(address token, address to, uint256 amount) external;
    function settle(address token, uint256 amountHint) external returns (uint256 credit);
    function getReservesOf(address token) external view returns (uint256);
}

/// Balancer V3. Like Uniswap V4: the Vault can be unlocked, anything it holds
/// can be sent out for free, and the debt must be settled before unlock() returns.
///
/// lender = the Vault. Add it once per token you want to borrow from it.
/// param  = unused (0).
contract BalancerV3Adapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address vault, address token, uint96) external view returns (uint96) {
        _requireContract(vault);
        _requireToken(vault, token);
        try IBalancerV3Vault(vault).getReservesOf(token) returns (uint256) {}
        catch {
            revert BadSource(vault, "not a Balancer V3 vault");
        }
        return 0;
    }

    function liquidity(address vault, address token, uint96) external view returns (uint256 available, uint256) {
        return (IBalancerV3Vault(vault).getReservesOf(token), 0);
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function _borrow(address vault, address, uint96, uint256, bytes memory data) internal override {
        // the Vault calls msg.sender back with exactly these bytes
        IBalancerV3Vault(vault).unlock(abi.encodeCall(this.onUnlock, (data)));
    }

    function onUnlock(bytes calldata data) external {
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        IBalancerV3Vault(msg.sender).sendTo(token, core, amount);
        _handoff(msg.sender, ctx); // the aggregator pays the Vault directly...
        IBalancerV3Vault(msg.sender).settle(token, amount); // ...and we book the payment
    }
}
