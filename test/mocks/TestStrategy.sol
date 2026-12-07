// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";

interface IAggregator {
    function borrow(address[] calldata tokens, uint256[] calldata amounts, address strategy, bytes calldata data)
        external;
    function onLoan(address repayTo, bytes calldata ctx) external;
}

interface IToken {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external;
}

/// A strategy that does nothing with the money except give it back, in several
/// honest and dishonest ways. It pays the fee out of its own pocket.
contract TestStrategy is IFlashStrategy {
    enum Mode {
        Repay,        // send back amount + fee
        Short,        // send back 1 wei too little (of the last token)
        Keep,         // send back nothing
        Reenter,      // try to borrow again from inside the loan
        FakeCallback, // try to call the aggregator's adapter callback
        Probe         // call an arbitrary target, expecting it to revert, then repay
    }

    address public immutable aggregator;

    // what the last execute() saw; the single values are those of the first token
    address public lastInitiator;
    address public lastToken;
    uint256 public lastAmount;
    uint256 public lastFee;
    uint256 public lastValue;
    uint256 public balanceDuringLoan;
    bytes public probeRevert;
    uint256 public calls;
    address[] public lastTokens;
    uint256[] public lastAmounts;
    uint256[] public lastFees;
    uint256[] public balancesDuringLoan;

    function lastCount() external view returns (uint256) {
        return lastTokens.length;
    }

    constructor(address aggregator_) {
        aggregator = aggregator_;
    }

    receive() external payable {}

    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable {
        require(msg.sender == aggregator, "strategy: only aggregator");
        ++calls;
        lastInitiator = initiator;
        lastValue = msg.value;
        lastTokens = tokens;
        lastAmounts = amounts;
        lastFees = fees;
        delete balancesDuringLoan;
        for (uint256 i; i < tokens.length; ++i) {
            balancesDuringLoan.push(
                tokens[i] == address(0) ? address(this).balance : IToken(tokens[i]).balanceOf(address(this))
            );
        }
        lastToken = tokens[0];
        lastAmount = amounts[0];
        lastFee = fees[0];
        balanceDuringLoan = balancesDuringLoan[0];

        (Mode mode, address target, bytes memory call) = abi.decode(data, (Mode, address, bytes));

        if (mode == Mode.Keep) return;
        if (mode == Mode.Reenter) IAggregator(aggregator).borrow(tokens, amounts, address(this), data);
        if (mode == Mode.FakeCallback) IAggregator(aggregator).onLoan(address(this), call);
        if (mode == Mode.Probe) {
            (bool ok, bytes memory ret) = target.call(call);
            require(!ok, "strategy: probe unexpectedly succeeded");
            probeRevert = ret;
        }

        for (uint256 i; i < tokens.length; ++i) {
            uint256 back = amounts[i] + fees[i] - (mode == Mode.Short && i + 1 == tokens.length ? 1 : 0);
            if (tokens[i] == address(0)) {
                (bool ok,) = payable(msg.sender).call{value: back}("");
                require(ok, "strategy: eth repay failed");
            } else {
                // low-level so it also works with USDT-style tokens
                (bool ok,) = tokens[i].call(abi.encodeWithSelector(IToken.transfer.selector, msg.sender, back));
                require(ok, "strategy: repay failed");
            }
        }
    }
}
