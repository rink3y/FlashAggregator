// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, Vm, console} from "forge-std/Test.sol";

import {Deploy} from "../../script/Deploy.s.sol";
import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {RepayOnly} from "./MainnetSeveral.t.sol";

interface IWrapped {
    function deposit() external payable;
    function transfer(address, uint256) external returns (bool);
}

/// Runs the deploy script with each chain's file in config/ on a fork of that
/// chain: every source must register against the live contracts, a second run
/// must do nothing, and every token must then be borrowable.
///
/// Run with `npm run test:fork`. A chain is skipped when its RPC is not set.
contract ConfigsForkTest is Test {
    function test_fork_config_ethereum() public {
        _check("ETH_RPC_URL", "config/ethereum.json");
    }

    function test_fork_config_base() public {
        _check("BASE_RPC_URL", "config/base.json");
    }

    function test_fork_config_bsc() public {
        _check("BSC_RPC_URL", "config/bsc.json");
    }

    function test_fork_config_arbitrum() public {
        _check("ARBITRUM_RPC_URL", "config/arbitrum.json");
    }

    function test_fork_config_optimism() public {
        _check("OPTIMISM_RPC_URL", "config/optimism.json");
    }

    function test_fork_config_polygon() public {
        _check("POLYGON_RPC_URL", "config/polygon.json");
    }

    function test_fork_config_sonic() public {
        _check("SONIC_RPC_URL", "config/sonic.json");
    }

    function _check(string memory rpcEnv, string memory file) internal {
        string memory url = vm.envOr(rpcEnv, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(url);
        string memory config = vm.readFile(file);
        assertEq(vm.parseJsonUint(config, ".chainId"), block.chainid, "the file is for this chain");

        Deploy script = new Deploy();
        (FlashAggregator agg, string memory record) = script.sync(config, "", address(script));
        _assertAllRegistered(agg, config);

        vm.recordLogs();
        (FlashAggregator again, string memory record2) = script.sync(config, record, address(script));
        assertEq(address(again), address(agg));
        assertEq(record2, record);
        assertEq(vm.getRecordedLogs().length, 0, "the second run changes nothing");
        assertEq(script.pruneWith(config, record, address(script)), 0, "and there is nothing to prune");

        _borrowEach(agg, config, ".wrappedNative", true);
        _borrowEach(agg, config, ".tokens", false);
        _borrowHalf(agg, "native", address(0), false);
    }

    function _assertAllRegistered(FlashAggregator agg, string memory config) internal view {
        (uint256 listed, uint256 native) = _sourcesIn(config);
        address[] memory tokens = agg.tokens();
        uint256 registered = agg.sourceCount(address(0));
        assertEq(registered, native, "every lender of native ETH");
        for (uint256 i; i < tokens.length; ++i) registered += agg.sourceCount(tokens[i]);
        assertEq(registered, listed, "every source in the file");
    }

    function _borrowEach(FlashAggregator agg, string memory config, string memory key, bool wrapped) internal {
        string[] memory symbols = vm.parseJsonKeys(config, key);
        for (uint256 i; i < symbols.length; ++i) {
            _borrowHalf(agg, symbols[i], vm.parseJsonAddress(config, string.concat(key, ".", symbols[i], ".address")), wrapped);
        }
    }

    function _sourcesIn(string memory config) internal view returns (uint256 all, uint256 native) {
        string[] memory labels = vm.parseJsonKeys(config, ".adapters");
        for (uint256 a; a < labels.length; ++a) {
            for (uint256 i;; ++i) {
                string memory item = string.concat(".adapters.", labels[a], ".sources[", vm.toString(i), "]");
                if (!vm.keyExistsJson(config, item)) break;
                string[] memory symbols = vm.parseJsonStringArray(config, string.concat(item, ".tokens"));
                all += symbols.length;
                for (uint256 s; s < symbols.length; ++s) {
                    if (keccak256(bytes(symbols[s])) == keccak256("NATIVE")) ++native;
                }
            }
        }
    }

    /// Half of everything the chain's lenders hold of one token, in one loan.
    function _borrowHalf(FlashAggregator agg, string memory symbol, address token, bool wrapped) internal {
        uint256 amount = agg.available(token) / 2;
        assertGt(amount, 0, string.concat(symbol, ": nothing to lend"));

        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = token;
        amounts[0] = amount;
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(tokens, amounts);

        RepayOnly strategy = new RepayOnly();
        if (token == address(0)) {
            vm.deal(address(strategy), fees[0]);
        } else if (wrapped) {
            vm.deal(address(this), fees[0]);
            IWrapped(token).deposit{value: fees[0]}();
            IWrapped(token).transfer(address(strategy), fees[0]);
        } else if (fees[0] != 0) {
            deal(token, address(strategy), fees[0]);
        }
        agg.borrowWith(tokens, amounts, address(strategy), "", fees, new address[](0));
        console.log(symbol, "borrowed", amount);
        console.log("   lenders used", legs.length);
    }
}
