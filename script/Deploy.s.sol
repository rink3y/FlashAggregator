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
    function prepare(address lender, address token, uint96 param) external view returns (uint96);
}

/// Brings one chain in line with its file in config/. Run it as often as you
/// like: it deploys and registers only what is missing.
///
///   npm run deploy <chain>        add what the file has and the chain lacks
///   npm run prune <chain>         remove what the chain has and the file lacks
///   npm run deploy:dry <chain>    the same two, sending nothing
///   npm run prune:dry <chain>
///
/// These call this script through script/cli.mjs, which picks config/<chain>.json
/// and the RPC it names. What was deployed is kept in deployed/<chain>.json.
///
/// Run with forge directly, it needs FOUNDRY_PROFILE=deploy and takes:
///   CONFIG=path/to/file.json   the file to use (default: the one in config/
///                              whose "chainId" is the chain of the RPC)
///   OWNER=0x...                hand ownership to this address when done
///                              (it must call acceptOwnership() afterwards)
contract Deploy is Script {
    address[] private _newTokens;
    address[] private _newAdapters;
    address[] private _newLenders;
    uint96[] private _newParams;
    uint256 private _changes;

    // What the file says should be registered, for prune.
    address[] private _fileTokens;
    address[] private _fileLenders;
    address[] private _fileAdapters;
    uint96[] private _fileParams;

    function run() external returns (FlashAggregator agg) {
        _requireCurrentEvm();
        (string memory name, string memory config) = _config();
        string memory path = string.concat("deployed/", name, ".json");
        string memory record = vm.exists(path) ? vm.readFile(path) : "";

        address deployer = _startBroadcast(config);
        (agg, record) = sync(config, record, deployer);

        address newOwner = vm.envOr("OWNER", deployer);
        if (newOwner != deployer && agg.pendingOwner() != newOwner) agg.transferOwnership(newOwner);
        vm.stopBroadcast();

        // A dry run deploys nothing, so it must not leave a record behind.
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            vm.createDir("deployed", true);
            vm.writeFile(path, record);
        }
        console.log("FlashAggregator:", address(agg));
    }

    function prune() external {
        _requireCurrentEvm();
        (string memory name, string memory config) = _config();
        string memory path = string.concat("deployed/", name, ".json");
        require(vm.exists(path), string.concat("Deploy: nothing is deployed yet, there is no ", path));

        address deployer = _startBroadcast(config);
        pruneWith(config, vm.readFile(path), deployer);
        vm.stopBroadcast();
    }

    /// `record` is the content of the deployed/ file, or "" on a first run.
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
            string memory item = string.concat(key, ".", symbols[i]);
            address token = _addressAt(config, item);
            if (!agg.isToken(token)) {
                agg.addToken(token, wrappedNative);
                ++_changes;
                console.log("added token", symbols[i], token);
            }
            _setMinLiquidity(agg, config, item, symbols[i], token);
        }
    }

    /// A token is written "SYM": "0x..." or "SYM": { "address": "0x...", "minLiquidity": "..." }.
    function _addressAt(string memory config, string memory item) private view returns (address) {
        string memory inner = string.concat(item, ".address");
        return vm.parseJsonAddress(config, vm.keyExistsJson(config, inner) ? inner : item);
    }

    /// In the token's smallest units. A token without "minLiquidity" is left alone.
    function _setMinLiquidity(
        FlashAggregator agg,
        string memory config,
        string memory item,
        string memory symbol,
        address token
    ) private {
        string memory key = string.concat(item, ".minLiquidity");
        if (!vm.keyExistsJson(config, key)) return;
        uint256 min = vm.parseJsonUint(config, key);
        require(min <= type(uint128).max, string.concat("Deploy: minLiquidity too large for ", symbol));
        if (min == agg.minLiquidity(token)) return;
        agg.setMinLiquidity(token, uint128(min));
        ++_changes;
        console.log(string.concat("set minLiquidity of ", symbol, " to ", vm.toString(min), " raw = ", _readable(token, min, symbol)));
    }

    /// For the log only: the amount in whole tokens, from the token's own decimals.
    function _readable(address token, uint256 amount, string memory symbol) private view returns (string memory) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || ret.length != 32) return "? (the token reports no decimals)";
        uint256 decimals = abi.decode(ret, (uint256));
        if (decimals > 36) return "? (odd decimals)";
        uint256 unit = 10 ** decimals;
        string memory out = vm.toString(amount / unit);
        uint256 rest = amount % unit;
        if (rest != 0) {
            bytes memory digits = bytes(vm.toString(unit + rest)); // "1" then the fraction, zero-padded
            uint256 end = digits.length;
            while (digits[end - 1] == "0") --end;
            bytes memory frac = new bytes(end - 1);
            for (uint256 i = 1; i < end; ++i) frac[i - 1] = digits[i];
            out = string.concat(out, ".", string(frac));
        }
        return string.concat(out, " ", symbol, " (", vm.toString(decimals), " decimals)");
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
        if (vm.keyExistsJson(config, key)) return _addressAt(config, key);
        key = string.concat(".tokens.", symbol);
        require(vm.keyExistsJson(config, key), string.concat("Deploy: unknown token ", symbol));
        return _addressAt(config, key);
    }

    function _adapterOf(FlashAggregator agg, address token, address lender) private view returns (address) {
        FlashAggregator.Source[] memory list = agg.sources(token);
        for (uint256 i; i < list.length; ++i) {
            if (list[i].lender == lender) return list[i].adapter;
        }
        return address(0);
    }

    // =========================================================================
    // Prune
    // =========================================================================

    /// Removes what is registered and is not in the file, or is in the file
    /// with another adapter, param or wrapped-native flag (deploy adds those
    /// back as the file has them). Never deploys or adds.
    function pruneWith(string memory config, string memory record, address deployer) public returns (uint256 removed) {
        address known = vm.parseJsonAddress(record, ".aggregator");
        require(known.code.length != 0, "Deploy: the recorded aggregator is not on this chain");
        FlashAggregator agg = FlashAggregator(payable(known));
        require(agg.owner() == deployer, "Deploy: the sender is not the aggregator's owner");
        _readFileSources(config, record, known);

        address[] memory listed = agg.tokens();
        for (uint256 i; i < listed.length; ++i) {
            (bool inFile, bool wrapped) = _fileToken(config, listed[i]);
            if (!inFile || wrapped != agg.isWrappedNative(listed[i])) {
                console.log(
                    inFile ? "removing token, its wrapped-native flag changed:" : "removing token, not in the file:",
                    listed[i]
                );
                agg.removeToken(listed[i]);
                ++removed;
            } else {
                removed += _pruneSources(agg, listed[i]);
            }
        }
        removed += _pruneSources(agg, address(0));

        delete _fileTokens;
        delete _fileLenders;
        delete _fileAdapters;
        delete _fileParams;
        if (removed == 0) console.log("nothing to remove");
    }

    function _pruneSources(FlashAggregator agg, address token) private returns (uint256 removed) {
        FlashAggregator.Source[] memory list = agg.sources(token);
        for (uint256 i; i < list.length; ++i) {
            string memory why = _whyRemove(token, list[i]);
            if (bytes(why).length == 0) continue;
            console.log(string.concat("removing source, ", why, ":"), token, list[i].lender);
            agg.removeSource(token, list[i].lender);
            ++removed;
        }
    }

    /// "" when the source is registered exactly as the file has it.
    function _whyRemove(address token, FlashAggregator.Source memory s) private view returns (string memory) {
        for (uint256 i; i < _fileLenders.length; ++i) {
            if (_fileLenders[i] != s.lender || _fileTokens[i] != token) continue;
            if (_fileAdapters[i] != s.adapter) return "its adapter changed";
            try IAdapterCore(s.adapter).prepare(s.lender, token, _fileParams[i]) returns (uint96 stored) {
                return stored == s.param ? "" : "its param changed";
            } catch {
                return ""; // the lender no longer answers: not for this script to judge
            }
        }
        return "not in the file";
    }

    function _readFileSources(string memory config, string memory record, address agg) private {
        string[] memory labels = vm.parseJsonKeys(config, ".adapters");
        for (uint256 a; a < labels.length; ++a) {
            address adapter = _recorded(record, labels[a], agg);
            string memory list = string.concat(".adapters.", labels[a], ".sources[");
            for (uint256 i;; ++i) {
                string memory item = string.concat(list, vm.toString(i), "]");
                if (!vm.keyExistsJson(config, item)) break;
                address lender = vm.parseJsonAddress(config, string.concat(item, ".lender"));
                uint256 param;
                if (vm.keyExistsJson(config, string.concat(item, ".param"))) {
                    param = vm.parseJsonUint(config, string.concat(item, ".param"));
                }
                string[] memory symbols = vm.parseJsonStringArray(config, string.concat(item, ".tokens"));
                for (uint256 j; j < symbols.length; ++j) {
                    _fileTokens.push(_token(config, symbols[j]));
                    _fileLenders.push(lender);
                    _fileAdapters.push(adapter);
                    _fileParams.push(uint96(param));
                }
            }
        }
    }

    function _fileToken(string memory config, address token) private view returns (bool inFile, bool wrapped) {
        for (uint256 k; k < 2; ++k) {
            string memory key = k == 0 ? ".wrappedNative" : ".tokens";
            if (!vm.keyExistsJson(config, key)) continue;
            string[] memory symbols = vm.parseJsonKeys(config, key);
            for (uint256 i; i < symbols.length; ++i) {
                if (_addressAt(config, string.concat(key, ".", symbols[i])) == token) return (true, k == 0);
            }
        }
    }

    // =========================================================================
    // Files
    // =========================================================================

    /// Signs with the key the file names in "key", read from the environment
    /// or .env, so the key is never on a command line. Without one it uses the
    /// wallet given to forge (--ledger, --account, ...).
    function _startBroadcast(string memory config) private returns (address deployer) {
        string memory value;
        if (vm.keyExistsJson(config, ".key")) value = vm.envOr(vm.parseJsonString(config, ".key"), string(""));
        if (bytes(value).length == 0) {
            vm.startBroadcast();
        } else {
            bytes memory v = bytes(value);
            bool prefixed = v.length > 1 && v[0] == "0" && (v[1] == "x" || v[1] == "X");
            vm.startBroadcast(vm.parseUint(prefixed ? value : string.concat("0x", value)));
        }
        (, deployer,) = vm.readCallers();
    }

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
        if (bytes(path).length != 0) {
            json = vm.readFile(path);
            if (vm.keyExistsJson(json, ".chainId")) {
                require(
                    vm.parseJsonUint(json, ".chainId") == block.chainid,
                    string.concat("Deploy: ", path, " is for another chain than this RPC's, ", vm.toString(block.chainid))
                );
            }
            return (_baseName(path), json);
        }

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
