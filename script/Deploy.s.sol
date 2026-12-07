// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";

import {FlashAggregator} from "../src/FlashAggregator.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {SolidlyAdapter} from "../src/adapters/SolidlyAdapter.sol";
import {AlgebraAdapter} from "../src/adapters/AlgebraAdapter.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {EulerV2Adapter} from "../src/adapters/EulerV2Adapter.sol";
import {BancorV3Adapter} from "../src/adapters/BancorV3Adapter.sol";
import {BalancerV2Adapter} from "../src/adapters/BalancerV2Adapter.sol";
import {BalancerV3Adapter} from "../src/adapters/BalancerV3Adapter.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {ERC3156Adapter} from "../src/adapters/ERC3156Adapter.sol";
import {MorphoAdapter} from "../src/adapters/MorphoAdapter.sol";

interface IAdapterCore {
    function core() external view returns (address);
}

/// Brings one chain in line with its file in config/. Run it as often as you
/// like: it deploys and registers only what is missing.
///
///   npm run deploy -- --rpc-url <RPC> --private-key <KEY>
///
/// That is `forge script script/Deploy.s.sol --broadcast` with
/// FOUNDRY_PROFILE=deploy. Leave --broadcast out for a dry run.
///
/// The config file is the one whose "chainId" is the chain of the RPC.
/// What was deployed is kept in deployments/<same name>.json.
///
///   CONFIG=path/to/file.json   use this file, whatever its chainId
///   OWNER=0x...                hand ownership to this address when done
///                              (it must call acceptOwnership() afterwards)
contract Deploy is Script {
    address[] private _newTokens;
    address[] private _newAdapters;
    address[] private _newLenders;
    uint96[] private _newParams;
    uint256 private _changes;

    function run() external returns (FlashAggregator agg) {
        _requireCurrentEvm();
        (string memory name, string memory config) = _config();
        string memory path = string.concat("deployments/", name, ".json");
        string memory record = vm.exists(path) ? vm.readFile(path) : "";

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        (agg, record) = sync(config, record, deployer);

        address newOwner = vm.envOr("OWNER", deployer);
        if (newOwner != deployer && agg.pendingOwner() != newOwner) agg.transferOwnership(newOwner);
        vm.stopBroadcast();

        // A dry run deploys nothing, so it must not leave a record behind.
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            vm.createDir("deployments", true);
            vm.writeFile(path, record);
        }
        console.log("FlashAggregator:", address(agg));
    }

    /// `record` is the content of the deployments file, or "" on a first run.
    /// `deployer` must be the caller, and the aggregator's owner once it exists.
    function sync(string memory config, string memory record, address deployer)
        public
        returns (FlashAggregator agg, string memory newRecord)
    {
        _changes = 0;
        agg = _aggregator(record, deployer);
        require(agg.owner() == deployer, "Deploy: the sender is not the aggregator's owner");

        _addTokens(agg, config, ".wrappedNative", true);
        _addTokens(agg, config, ".tokens", false);
        _setFee(agg, config);

        string[] memory labels = vm.parseJsonKeys(config, ".adapters");
        newRecord = string.concat('{\n  "aggregator": "', vm.toString(address(agg)), '",\n  "adapters": {');
        for (uint256 i; i < labels.length; ++i) {
            address adapter = _adapter(agg, config, record, labels[i]);
            _addSources(agg, config, labels[i], adapter);
            newRecord = _entry(newRecord, i == 0, labels[i], adapter);
        }
        newRecord = string.concat(_keepOthers(newRecord, record, labels, address(agg)), "\n  }\n}\n");

        if (_changes == 0) console.log("nothing to do");
    }

    // =========================================================================
    // Aggregator, tokens, adapters, sources
    // =========================================================================

    function _aggregator(string memory record, address deployer) private returns (FlashAggregator agg) {
        if (bytes(record).length != 0) {
            address known = vm.parseJsonAddress(record, ".aggregator");
            if (known.code.length != 0) return FlashAggregator(payable(known));
        }
        agg = new FlashAggregator(deployer);
        ++_changes;
        console.log("deployed FlashAggregator", address(agg));
    }

    function _addTokens(FlashAggregator agg, string memory config, string memory key, bool wrappedNative) private {
        if (!vm.keyExistsJson(config, key)) return;
        string[] memory symbols = vm.parseJsonKeys(config, key);
        for (uint256 i; i < symbols.length; ++i) {
            address token = vm.parseJsonAddress(config, string.concat(key, ".", symbols[i]));
            if (agg.isToken(token)) continue;
            agg.addToken(token, wrappedNative);
            ++_changes;
            console.log("added token", symbols[i], token);
        }
    }

    /// The file decides the fee. A file without "aggregatorFee" leaves it alone.
    function _setFee(FlashAggregator agg, string memory config) private {
        if (!vm.keyExistsJson(config, ".aggregatorFee")) return;
        uint256 fee = vm.parseJsonUint(config, ".aggregatorFee");
        if (fee == agg.aggregatorFee()) return;
        require(fee <= agg.MAX_AGGREGATOR_FEE(), "Deploy: aggregatorFee is above the maximum, 10000000000000 (0.001%)");
        agg.setAggregatorFee(fee);
        ++_changes;
        console.log("set the aggregator fee to", fee);
    }

    function _adapter(FlashAggregator agg, string memory config, string memory record, string memory label)
        private
        returns (address adapter)
    {
        adapter = _recorded(record, label, address(agg));
        if (adapter != address(0)) return adapter;

        string memory key = string.concat(".adapters.", label);
        string memory kind = vm.parseJsonString(config, string.concat(key, ".contract"));
        address[] memory args;
        if (vm.keyExistsJson(config, string.concat(key, ".args"))) {
            args = vm.parseJsonAddressArray(config, string.concat(key, ".args"));
        }
        adapter = _create(kind, address(agg), args);
        ++_changes;
        console.log("deployed adapter", label, adapter);
    }

    /// The adapter recorded under `label`, if it is deployed and belongs to this aggregator.
    function _recorded(string memory record, string memory label, address agg) private view returns (address) {
        if (bytes(record).length == 0) return address(0);
        string memory key = string.concat(".adapters.", label);
        if (!vm.keyExistsJson(record, key)) return address(0);
        address known = vm.parseJsonAddress(record, key);
        if (known.code.length == 0) return address(0);
        try IAdapterCore(known).core() returns (address core) {
            return core == agg ? known : address(0);
        } catch {
            return address(0);
        }
    }

    function _create(string memory kind, address agg, address[] memory args) private returns (address) {
        bytes32 k = keccak256(bytes(kind));
        uint256 expected = k == keccak256("SolidlyAdapter") ? 1 : k == keccak256("BancorV3Adapter") ? 3 : 0;
        require(args.length == expected, string.concat("Deploy: wrong number of args for ", kind));

        if (k == keccak256("UniswapV2Adapter")) return address(new UniswapV2Adapter(agg));
        if (k == keccak256("UniswapV3Adapter")) return address(new UniswapV3Adapter(agg));
        if (k == keccak256("UniswapV4Adapter")) return address(new UniswapV4Adapter(agg));
        if (k == keccak256("SolidlyAdapter")) return address(new SolidlyAdapter(agg, args[0]));
        if (k == keccak256("AlgebraAdapter")) return address(new AlgebraAdapter(agg));
        if (k == keccak256("PancakeInfinityAdapter")) return address(new PancakeInfinityAdapter(agg));
        if (k == keccak256("EulerV2Adapter")) return address(new EulerV2Adapter(agg));
        if (k == keccak256("BancorV3Adapter")) return address(new BancorV3Adapter(agg, args[0], args[1], args[2]));
        if (k == keccak256("BalancerV2Adapter")) return address(new BalancerV2Adapter(agg));
        if (k == keccak256("BalancerV3Adapter")) return address(new BalancerV3Adapter(agg));
        if (k == keccak256("AaveV3Adapter")) return address(new AaveV3Adapter(agg));
        if (k == keccak256("ERC3156Adapter")) return address(new ERC3156Adapter(agg));
        if (k == keccak256("MorphoAdapter")) return address(new MorphoAdapter(agg));
        revert(string.concat("Deploy: unknown adapter contract ", kind));
    }

    function _addSources(FlashAggregator agg, string memory config, string memory label, address adapter) private {
        string memory list = string.concat(".adapters.", label, ".sources[");
        for (uint256 i;; ++i) {
            string memory item = string.concat(list, vm.toString(i), "]");
            if (!vm.keyExistsJson(config, item)) break;

            address lender = vm.parseJsonAddress(config, string.concat(item, ".lender"));
            uint256 param;
            if (vm.keyExistsJson(config, string.concat(item, ".param"))) {
                param = vm.parseJsonUint(config, string.concat(item, ".param"));
                require(param <= type(uint96).max, "Deploy: param too large");
            }
            string[] memory symbols = vm.parseJsonStringArray(config, string.concat(item, ".tokens"));
            for (uint256 j; j < symbols.length; ++j) {
                address token = _token(config, symbols[j]);
                address current = _adapterOf(agg, token, lender);
                if (current == address(0)) {
                    _newTokens.push(token);
                    _newAdapters.push(adapter);
                    _newLenders.push(lender);
                    _newParams.push(uint96(param));
                    console.log("adding source", label, symbols[j], lender);
                } else if (current != adapter) {
                    console.log("left alone, registered with another adapter:", symbols[j], lender);
                }
            }
        }

        if (_newLenders.length == 0) return;
        agg.addSources(_newTokens, _newAdapters, _newLenders, _newParams);
        ++_changes;
        delete _newTokens;
        delete _newAdapters;
        delete _newLenders;
        delete _newParams;
    }

    function _token(string memory config, string memory symbol) private view returns (address) {
        if (keccak256(bytes(symbol)) == keccak256("NATIVE")) return address(0);
        string memory key = string.concat(".wrappedNative.", symbol);
        if (vm.keyExistsJson(config, key)) return vm.parseJsonAddress(config, key);
        key = string.concat(".tokens.", symbol);
        require(vm.keyExistsJson(config, key), string.concat("Deploy: unknown token ", symbol));
        return vm.parseJsonAddress(config, key);
    }

    function _adapterOf(FlashAggregator agg, address token, address lender) private view returns (address) {
        FlashAggregator.Source[] memory list = agg.sources(token);
        for (uint256 i; i < list.length; ++i) {
            if (list[i].lender == lender) return list[i].adapter;
        }
        return address(0);
    }

    // =========================================================================
    // Files
    // =========================================================================

    /// Uniswap V4 and PancakeSwap Infinity use transient storage. On the
    /// default "paris" profile the calls that register them fail with a
    /// misleading BadSource, so stop here with the real reason.
    function _requireCurrentEvm() private {
        address probe = address(uint160(uint256(keccak256("Deploy: evm probe"))));
        vm.etch(probe, hex"60005c00"); // PUSH1 0, TLOAD, STOP
        (bool ok,) = probe.staticcall("");
        require(ok, "Deploy: run with FOUNDRY_PROFILE=deploy (npm run deploy)");
    }

    function _config() private view returns (string memory name, string memory json) {
        string memory path = vm.envOr("CONFIG", string(""));
        if (bytes(path).length != 0) return (_baseName(path), vm.readFile(path));

        VmSafe.DirEntry[] memory files = vm.readDir("config");
        for (uint256 i; i < files.length; ++i) {
            if (files[i].isDir) continue;
            json = vm.readFile(files[i].path);
            if (vm.keyExistsJson(json, ".chainId") && vm.parseJsonUint(json, ".chainId") == block.chainid) {
                return (_baseName(files[i].path), json);
            }
        }
        revert(string.concat("Deploy: no file in config/ has chainId ", vm.toString(block.chainid)));
    }

    /// "some/dir/base.json" -> "base"
    function _baseName(string memory path) private pure returns (string memory) {
        bytes memory p = bytes(path);
        uint256 start;
        uint256 end = p.length;
        for (uint256 i; i < p.length; ++i) {
            if (p[i] == "/" || p[i] == "\\") start = i + 1;
        }
        for (uint256 i = start; i < p.length; ++i) {
            if (p[i] == ".") end = i;
        }
        bytes memory out = new bytes(end - start);
        for (uint256 i; i < out.length; ++i) out[i] = p[start + i];
        return string(out);
    }

    function _entry(string memory json, bool first, string memory label, address adapter)
        private
        pure
        returns (string memory)
    {
        return string.concat(json, first ? "\n" : ",\n", '    "', label, '": "', vm.toString(adapter), '"');
    }

    /// Adapters deployed earlier and no longer in the config stay on record.
    function _keepOthers(string memory json, string memory record, string[] memory labels, address agg)
        private
        view
        returns (string memory)
    {
        if (bytes(record).length == 0 || !vm.keyExistsJson(record, ".adapters")) return json;
        string[] memory old = vm.parseJsonKeys(record, ".adapters");
        uint256 written = labels.length;
        for (uint256 i; i < old.length; ++i) {
            bool listed;
            for (uint256 j; j < labels.length; ++j) {
                if (keccak256(bytes(old[i])) == keccak256(bytes(labels[j]))) listed = true;
            }
            if (listed) continue;
            address adapter = _recorded(record, old[i], agg);
            if (adapter == address(0)) continue;
            json = _entry(json, written == 0, old[i], adapter);
            ++written;
        }
        return json;
    }
}
