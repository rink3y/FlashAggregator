// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";

import {FlashAggregator} from "../src/FlashAggregator.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";

/// Deploys the aggregator and registers everything listed in a JSON file.
///
///   forge script script/Deploy.s.sol --rpc-url <RPC> --private-key <KEY> --broadcast
///
///   CONFIG=path/to/file.json   which file to read (default config/sources.json)
///   OWNER=0x...                hand ownership to this address when done
///                              (it must call acceptOwnership() afterwards)
///
/// The contracts hold no addresses of their own: this file is the only place
/// where your chain's tokens and pools are written down.
contract Deploy is Script {
    function run() external returns (FlashAggregator agg) {
        string memory json = vm.readFile(vm.envOr("CONFIG", string("config/sources.json")));

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        agg = deploy(json, deployer);

        address newOwner = vm.envOr("OWNER", deployer);
        if (newOwner != deployer) agg.transferOwnership(newOwner);
        vm.stopBroadcast();

        console.log("FlashAggregator:", address(agg));
    }

    /// `owner` must be the caller, since it is the one registering the sources.
    function deploy(string memory json, address owner) public returns (FlashAggregator agg) {
        agg = new FlashAggregator(owner);

        address[] memory wrapped = vm.parseJsonAddressArray(json, ".wrappedNative");
        for (uint256 i; i < wrapped.length; ++i) agg.addToken(wrapped[i], true);
        address[] memory others = vm.parseJsonAddressArray(json, ".otherTokens");
        for (uint256 i; i < others.length; ++i) agg.addToken(others[i], false);

        address[] memory pairs = vm.parseJsonAddressArray(json, ".uniswapV2.pairs");
        if (pairs.length != 0) {
            address adapter = address(new UniswapV2Adapter(address(agg)));
            console.log("UniswapV2Adapter:", adapter);
            uint256[] memory fees = vm.parseJsonUintArray(json, ".uniswapV2.feesPpm");
            _add(agg, adapter, vm.parseJsonAddressArray(json, ".uniswapV2.tokens"), pairs, fees);
        }

        address[] memory pools = vm.parseJsonAddressArray(json, ".uniswapV3.pools");
        if (pools.length != 0) {
            address adapter = address(new UniswapV3Adapter(address(agg)));
            console.log("UniswapV3Adapter:", adapter);
            _add(agg, adapter, vm.parseJsonAddressArray(json, ".uniswapV3.tokens"), pools, new uint256[](pools.length));
        }
    }

    function _add(
        FlashAggregator agg,
        address adapter,
        address[] memory tokens,
        address[] memory lenders,
        uint256[] memory params
    ) private {
        require(tokens.length == lenders.length && params.length == lenders.length, "config: list lengths differ");
        address[] memory adapters = new address[](lenders.length);
        uint96[] memory params96 = new uint96[](lenders.length);
        for (uint256 i; i < lenders.length; ++i) {
            adapters[i] = adapter;
            params96[i] = uint96(params[i]);
        }
        agg.addSources(tokens, adapters, lenders, params96);
    }
}
