// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseAdapter} from "./BaseAdapter.sol";
import {SafeToken} from "../libraries/SafeToken.sol";

interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

/// Morpho Blue: the singleton lends anything it holds, for free.
/// lender = the Morpho contract, param = unused (0).
/// Also drives Lista's Moolah, a fork that only renamed the callback.
contract MorphoAdapter is BaseAdapter {
    using SafeToken for address;

    constructor(address core_) BaseAdapter(core_) {}

    function prepare(address morpho, address token, uint96) external view returns (uint96) {
        _requireContract(morpho);
        _requireToken(morpho, token);
        return 0;
    }

    function liquidity(address morpho, address token, uint96) external view returns (uint256 available, uint256) {
        return (token.balanceOf(morpho), 0);
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function _borrow(address morpho, address token, uint96, uint256 amount, bytes memory data) internal override {
        IMorpho(morpho).flashLoan(token, amount, data);
    }

    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        _onFlashLoan(data);
    }

    function onMoolahFlashLoan(uint256, bytes calldata data) external {
        _onFlashLoan(data);
    }

    function _onFlashLoan(bytes calldata data) private {
        (address token, uint256 amount,, bytes memory ctx) = _begin(data);
        token.safeTransfer(core, amount);
        _handoff(address(this), ctx);
        token.forceApprove(msg.sender, amount);
    }
}
