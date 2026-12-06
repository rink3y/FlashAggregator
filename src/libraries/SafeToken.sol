// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// ERC-20 calls that also work with tokens that return nothing (USDT) and that
/// refuse to change a non-zero allowance to another non-zero value (USDT again).
library SafeToken {
    error TokenCallFailed(address token);

    function balanceOf(address token, address account) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        if (!ok || ret.length < 32) revert TokenCallFailed(token);
        return abi.decode(ret, (uint256));
    }

    function safeTransfer(address token, address to, uint256 amount) internal {
        if (!_call(token, abi.encodeWithSelector(0xa9059cbb, to, amount))) revert TokenCallFailed(token);
    }

    function forceApprove(address token, address spender, uint256 amount) internal {
        bytes memory approve = abi.encodeWithSelector(0x095ea7b3, spender, amount);
        if (_call(token, approve)) return;
        if (!_call(token, abi.encodeWithSelector(0x095ea7b3, spender, 0)) || !_call(token, approve)) {
            revert TokenCallFailed(token);
        }
    }

    /// True when the call succeeded and returned either nothing or `true`.
    function _call(address token, bytes memory data) private returns (bool) {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok) return false;
        if (ret.length == 0) return token.code.length != 0;
        return ret.length >= 32 && abi.decode(ret, (bool));
    }
}
