// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";
import {MockERC20} from "./Tokens.sol";
import {One, OneLoanStrategy} from "./One.sol";

/// A strategy that does whatever its caller scripted: a list of calls, run in
/// order while the loan is open. Repaying is just one of the calls, if the
/// script bothers to. It answers any other call without complaint, so lenders
/// can call it back too.
contract ScriptedStrategy is IFlashStrategy {
    struct Call {
        address target;
        uint256 value;
        bytes data;
        bool mustSucceed;
    }

    bytes[] public results; // revert data (or return data) of each call, in order
    bool[] public succeeded;

    receive() external payable {}

    fallback() external payable {}

    function execute(address, address[] calldata, uint256[] calldata, uint256[] calldata, bytes calldata data)
        external
        payable
    {
        Call[] memory calls = abi.decode(data, (Call[]));
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = calls[i].target.call{value: calls[i].value}(calls[i].data);
            if (!ok && calls[i].mustSucceed) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
            results.push(ret);
            succeeded.push(ok);
        }
    }

    /// Lets a test make this contract call something outside a loan.
    function run(address target, bytes calldata data) external returns (bool ok, bytes memory ret) {
        (ok, ret) = target.call(data);
    }

    function count() external view returns (uint256) {
        return results.length;
    }
}

/// What the interface docs tell you to write: it only accepts loans it asked for.
contract GuardedStrategy is OneLoanStrategy {
    address public immutable aggregator;

    constructor(address aggregator_) {
        aggregator = aggregator_;
    }

    function _execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata)
        internal
        override
    {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        MockERC20(token).transfer(msg.sender, amount + fee);
    }

    function go(address token, uint256 amount) external {
        (bool ok, bytes memory ret) = aggregator.call(One.borrowCall(token, amount, address(this), ""));
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// An ERC-20 that calls out on every transfer, like ERC-777 or a token with
/// transfer hooks. The call's failure is ignored, as a real hook would be
/// isolated, and what it returned is kept for the test to read.
contract HookToken is MockERC20 {
    address public hookTarget;
    bytes public hookData;
    bytes[] public hookResults; // what each hook call returned or reverted with
    uint256 public hooksThatSucceeded;

    constructor() MockERC20("HOOK", 18) {}

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
        delete hookResults;
        hooksThatSucceeded = 0;
    }

    function hookCalls() external view returns (uint256) {
        return hookResults.length;
    }

    /// How many hook calls reverted with exactly this error.
    function hooksRevertedWith(bytes calldata err) external view returns (uint256 n) {
        for (uint256 i; i < hookResults.length; ++i) {
            if (keccak256(hookResults[i]) == keccak256(err)) ++n;
        }
    }

    function _move(address from, address to, uint256 amount) internal override {
        super._move(from, to, amount);
        if (hookTarget != address(0)) {
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            hookResults.push(ret);
            if (ok) ++hooksThatSucceeded;
        }
    }
}

interface IMorphoCallback {
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}

/// A lender that calls its borrower back twice, hoping the second callback is
/// honoured too. Shaped like Morpho so the Morpho adapter drives it.
contract DoubleCallbackLender {
    bytes public secondCallRevert;
    bool public secondCallOk;

    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        MockERC20(token).transfer(msg.sender, assets);
        IMorphoCallback(msg.sender).onMorphoFlashLoan(assets, data);
        (secondCallOk, secondCallRevert) =
            msg.sender.call(abi.encodeCall(IMorphoCallback.onMorphoFlashLoan, (assets, data)));
        MockERC20(token).transferFrom(msg.sender, address(this), assets);
    }
}

/// An adapter whose numbers are absurd, to check the aggregator's own
/// arithmetic never wraps around: it reports the largest possible liquidity
/// and a fee of half the largest possible number.
contract AbsurdAdapter {
    address public immutable core;

    constructor(address core_) {
        core = core_;
    }

    function prepare(address, address, uint96) external pure returns (uint96) {
        return 0;
    }

    function liquidity(address, address, uint96) external pure returns (uint256, uint256) {
        return (type(uint256).max, 1);
    }

    function feeOn(address, address, uint96, uint256 amount) external pure returns (uint256) {
        return amount > 1000 ? type(uint256).max / 2 + 1 : 0;
    }

    function borrow(address, address, uint96, uint256, uint256, bytes calldata) external pure {
        revert("absurd");
    }
}

/// Forces ETH onto an address that has no way to refuse it.
contract ForceSend {
    constructor(address payable to) payable {
        selfdestruct(to);
    }
}
