// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, Vm} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";

interface IAdapterView {
    function core() external view returns (address);
    function factory() external view returns (address);
    function network() external view returns (address);
}

/// The deploy script against stand-in pools: a first run, then runs after the
/// config grew, each of which must do only what is new.
contract DeployTest is Test {
    address internal constant WETH = address(0xE1);
    address internal constant USDC = address(0xC1);
    address internal constant PAIR_A = address(0xA1);
    address internal constant PAIR_B = address(0xA2);
    address internal constant POOL_A = address(0xB1);
    address internal constant POOL_B = address(0xB2);

    bytes32 internal constant SOURCE_ADDED = keccak256("SourceAdded(address,address,address,uint96)");
    bytes32 internal constant TOKEN_ADDED = keccak256("TokenAdded(address,bool)");
    bytes32 internal constant FEE_SET = keccak256("AggregatorFeeSet(uint256)");
    bytes32 internal constant MIN_SET = keccak256("MinLiquiditySet(address,uint128)");
    bytes32 internal constant SOURCE_REMOVED = keccak256("SourceRemoved(address,address)");
    bytes32 internal constant TOKEN_REMOVED = keccak256("TokenRemoved(address)");

    Deploy internal script;

    string internal constant HEAD = '{"wrappedNative":{"WETH":"0x00000000000000000000000000000000000000E1"},'
        '"tokens":{"USDC":"0x00000000000000000000000000000000000000C1"},"adapters":{';
    string internal constant V2_ONE = '"UniswapV2":{"contract":"UniswapV2Adapter","sources":['
        '{"name":"pair A","lender":"0x00000000000000000000000000000000000000A1","tokens":["WETH","USDC"],"param":2500}]}';
    string internal constant V2_TWO = '"UniswapV2":{"contract":"UniswapV2Adapter","sources":['
        '{"name":"pair A","lender":"0x00000000000000000000000000000000000000A1","tokens":["WETH","USDC"],"param":2500},'
        '{"lender":"0x00000000000000000000000000000000000000A2","tokens":["WETH"]}]}';
    string internal constant V3 = '"UniswapV3":{"contract":"UniswapV3Adapter","sources":['
        '{"lender":"0x00000000000000000000000000000000000000B1","tokens":["USDC","WETH"]},'
        '{"lender":"0x00000000000000000000000000000000000000B2","tokens":["WETH"]}]}';

    function setUp() public {
        script = new Deploy();
        _pair(PAIR_A);
        _pair(PAIR_B);
        _pool(POOL_A);
        _pool(POOL_B);
    }

    function _pair(address pair) internal {
        vm.etch(pair, hex"00");
        vm.mockCall(pair, abi.encodeWithSignature("token0()"), abi.encode(WETH));
        vm.mockCall(pair, abi.encodeWithSignature("token1()"), abi.encode(USDC));
        vm.mockCall(pair, abi.encodeWithSignature("getReserves()"), abi.encode(1, 1, 0));
    }

    function _pool(address pool) internal {
        vm.etch(pool, hex"00");
        vm.mockCall(pool, abi.encodeWithSignature("token0()"), abi.encode(WETH));
        vm.mockCall(pool, abi.encodeWithSignature("token1()"), abi.encode(USDC));
        vm.mockCall(pool, abi.encodeWithSignature("liquidity()"), abi.encode(uint128(1)));
        vm.mockCall(pool, abi.encodeWithSignature("fee()"), abi.encode(uint24(500)));
    }

    function _cfg(string memory adapters) internal pure returns (string memory) {
        return string.concat(HEAD, adapters, "}}");
    }

    function _sync(string memory config, string memory record) internal returns (FlashAggregator, string memory) {
        return script.sync(config, record, address(script));
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) ++n;
        }
    }

    // =========================================================================

    function test_firstRun_deploysAndRegistersEverything() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");

        assertEq(agg.owner(), address(script));
        assertTrue(agg.isToken(WETH));
        assertTrue(agg.isWrappedNative(WETH));
        assertTrue(agg.isToken(USDC));
        assertFalse(agg.isWrappedNative(USDC));
        assertEq(agg.sourceCount(WETH), 1);
        assertEq(agg.sourceCount(USDC), 1);

        FlashAggregator.Source memory s = agg.sources(USDC)[0];
        assertEq(s.lender, PAIR_A);
        assertEq(s.param & 0xFFFFFF, 2500, "the fee from the config");
        assertEq(IAdapterView(s.adapter).core(), address(agg));

        assertEq(vm.parseJsonAddress(record, ".aggregator"), address(agg));
        assertEq(vm.parseJsonAddress(record, ".adapters.UniswapV2"), s.adapter);
    }

    function test_secondRun_doesNothing() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        uint64 nonce = vm.getNonce(address(script));

        vm.recordLogs();
        (FlashAggregator again, string memory record2) = _sync(_cfg(V2_ONE), record);

        assertEq(address(again), address(agg), "the same aggregator");
        assertEq(record2, record, "the record did not change");
        assertEq(vm.getRecordedLogs().length, 0, "no transaction that changes anything");
        assertEq(vm.getNonce(address(script)), nonce, "nothing deployed");
    }

    function test_newSource_onlyThatOneIsAdded() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        address adapter = agg.sources(WETH)[0].adapter;
        uint64 nonce = vm.getNonce(address(script));

        vm.recordLogs();
        (FlashAggregator again, string memory record2) = _sync(_cfg(V2_TWO), record);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(address(again), address(agg));
        assertEq(record2, record);
        assertEq(logs.length, 1, "one event in all");
        assertEq(_count(logs, SOURCE_ADDED), 1, "and it is the new source");
        assertEq(vm.getNonce(address(script)), nonce, "no adapter deployed");
        assertEq(agg.sourceCount(WETH), 2);
        assertEq(agg.sources(WETH)[1].lender, PAIR_B);
        assertEq(agg.sources(WETH)[1].adapter, adapter, "through the adapter already there");
        assertEq(agg.sources(WETH)[1].param & 0xFFFFFF, 3000, "no param in the config = the default");
        assertEq(agg.sourceCount(USDC), 1);
    }

    function test_newAdapter_onlyThatOneIsDeployed() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        address v2 = agg.sources(WETH)[0].adapter;
        uint64 nonce = vm.getNonce(address(script));

        vm.recordLogs();
        (, string memory record2) = _sync(_cfg(string.concat(V2_ONE, ",", V3)), record);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(vm.getNonce(address(script)), nonce + 1, "one contract deployed");
        assertEq(_count(logs, SOURCE_ADDED), 3, "its three sources");
        assertEq(logs.length, 3);
        assertEq(vm.parseJsonAddress(record2, ".aggregator"), address(agg));
        assertEq(vm.parseJsonAddress(record2, ".adapters.UniswapV2"), v2, "the old adapter stays");

        address v3 = vm.parseJsonAddress(record2, ".adapters.UniswapV3");
        assertTrue(v3 != v2 && v3.code.length != 0);
        assertEq(agg.sourceCount(WETH), 3);
        assertEq(agg.sourceCount(USDC), 2);
        assertEq(agg.sources(USDC)[1].lender, POOL_A);
        assertEq(agg.sources(USDC)[1].adapter, v3);

        vm.recordLogs();
        (, string memory record3) = _sync(_cfg(string.concat(V2_ONE, ",", V3)), record2);
        assertEq(vm.getRecordedLogs().length, 0, "and the run after that does nothing");
        assertEq(record3, record2);
    }

    function test_newToken_onlyThatOneIsAdded() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        string memory more = string.concat(
            '{"wrappedNative":{"WETH":"0x00000000000000000000000000000000000000E1"},',
            '"tokens":{"USDC":"0x00000000000000000000000000000000000000C1","DAI":"0x00000000000000000000000000000000000000D1"},',
            '"adapters":{',
            V2_ONE,
            "}}"
        );
        vm.recordLogs();
        _sync(more, record);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(_count(logs, TOKEN_ADDED), 1);
        assertTrue(agg.isToken(address(0xD1)));
        assertEq(agg.tokens().length, 3);
    }

    function _withFee(string memory fee) internal pure returns (string memory) {
        return string.concat('{"aggregatorFee":', fee, ",", '"wrappedNative":{"WETH":"0x00000000000000000000000000000000000000E1"},',
            '"tokens":{"USDC":"0x00000000000000000000000000000000000000C1"},"adapters":{', V2_ONE, "}}");
    }

    function test_aggregatorFee_isSetFromTheConfig() public {
        (FlashAggregator agg, string memory record) = _sync(_withFee("10000000000000"), "");
        assertEq(agg.aggregatorFee(), 1e13, "0.001%");

        vm.recordLogs();
        _sync(_withFee("10000000000000"), record);
        assertEq(vm.getRecordedLogs().length, 0, "the same fee again sends nothing");

        vm.recordLogs();
        _sync(_withFee("5000000000000"), record);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "a new fee is the only change");
        assertEq(_count(logs, FEE_SET), 1);
        assertEq(agg.aggregatorFee(), 5e12);

        _sync(_withFee("0"), record);
        assertEq(agg.aggregatorFee(), 0, "0 switches it off");
    }

    function test_aggregatorFee_notInTheConfig_isLeftAlone() public {
        (FlashAggregator agg, string memory record) = _sync(_withFee("10000000000000"), "");
        vm.recordLogs();
        _sync(_cfg(V2_ONE), record);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(agg.aggregatorFee(), 1e13);
    }

    function test_aggregatorFee_aboveTheMaximum_isRefused() public {
        vm.expectRevert(bytes("Deploy: aggregatorFee is above the maximum, 10000000000000 (0.001%)"));
        _sync(_withFee("10000000000001"), "");
    }

    // =========================================================================
    // minLiquidity, next to its token
    // =========================================================================

    function _withMin(string memory wethMin, string memory usdcEntry) internal pure returns (string memory) {
        return string.concat(
            '{"wrappedNative":{"WETH":{"address":"0x00000000000000000000000000000000000000E1","minLiquidity":"',
            wethMin,
            '"}},"tokens":{"USDC":',
            usdcEntry,
            '},"adapters":{',
            V2_ONE,
            "}}"
        );
    }

    function test_minLiquidity_isSetFromTheConfig() public {
        vm.mockCall(WETH, abi.encodeWithSignature("decimals()"), abi.encode(uint8(18)));
        vm.mockCall(USDC, abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));
        string memory usdc = '{"address":"0x00000000000000000000000000000000000000C1","minLiquidity":"1000000000"}';

        (FlashAggregator agg, string memory record) = _sync(_withMin("1500000000000000000", usdc), "");
        assertEq(agg.minLiquidity(WETH), 1.5 ether, "raw units, as written");
        assertEq(agg.minLiquidity(USDC), 1000e6);
        assertTrue(agg.isWrappedNative(WETH));
        assertEq(agg.sourceCount(USDC), 1, "sources still find the token");

        vm.recordLogs();
        _sync(_withMin("1500000000000000000", usdc), record);
        assertEq(vm.getRecordedLogs().length, 0, "the same numbers again send nothing");

        vm.recordLogs();
        _sync(_withMin("2000000000000000000", usdc), record);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one minimum changed, one transaction");
        assertEq(_count(logs, MIN_SET), 1);
        assertEq(agg.minLiquidity(WETH), 2 ether);
        assertEq(agg.minLiquidity(USDC), 1000e6);
    }

    function test_minLiquidity_notInTheConfig_isLeftAlone() public {
        string memory usdc = '{"address":"0x00000000000000000000000000000000000000C1","minLiquidity":"1000000000"}';
        (FlashAggregator agg, string memory record) = _sync(_withMin("5", usdc), "");

        // no minLiquidity on USDC any more, and the plain "SYM": "0x..." form
        vm.recordLogs();
        _sync(_withMin("5", '"0x00000000000000000000000000000000000000C1"'), record);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(agg.minLiquidity(USDC), 1000e6);
    }

    function test_minLiquidity_tooLarge_isRefused() public {
        vm.expectRevert(bytes("Deploy: minLiquidity too large for WETH"));
        _sync(_withMin("340282366920938463463374607431768211456", '"0x00000000000000000000000000000000000000C1"'), "");
    }

    // =========================================================================
    // Prune
    // =========================================================================

    function _prune(string memory config, string memory record) internal returns (uint256) {
        return script.pruneWith(config, record, address(script));
    }

    function test_prune_nothingToRemove() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(string.concat(V2_TWO, ",", V3)), "");
        vm.recordLogs();
        assertEq(_prune(_cfg(string.concat(V2_TWO, ",", V3)), record), 0);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(agg.sourceCount(WETH), 4);
        assertEq(agg.sourceCount(USDC), 2);
    }

    function test_prune_removesASourceTakenOutOfTheFile() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_TWO), "");
        uint64 nonce = vm.getNonce(address(script));

        vm.recordLogs();
        assertEq(_prune(_cfg(V2_ONE), record), 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length, 1);
        assertEq(_count(logs, SOURCE_REMOVED), 1);
        assertEq(agg.sourceCount(WETH), 1);
        assertEq(agg.sources(WETH)[0].lender, PAIR_A, "the pair still in the file stays");
        assertEq(agg.sourceCount(USDC), 1);
        assertEq(vm.getNonce(address(script)), nonce, "prune deploys nothing");
    }

    function test_prune_removesAWholeAdaptersSources() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(string.concat(V2_ONE, ",", V3)), "");
        assertEq(_prune(_cfg(V2_ONE), record), 3);
        assertEq(agg.sourceCount(WETH), 1);
        assertEq(agg.sourceCount(USDC), 1);
        assertEq(agg.sources(USDC)[0].lender, PAIR_A);
    }

    function test_prune_removesATokenTakenOutOfTheFile() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        string memory noUsdc = string.concat(
            '{"wrappedNative":{"WETH":"0x00000000000000000000000000000000000000E1"},"tokens":{},"adapters":{',
            '"UniswapV2":{"contract":"UniswapV2Adapter","sources":[',
            '{"lender":"0x00000000000000000000000000000000000000A1","tokens":["WETH"],"param":2500}]}}}'
        );
        vm.recordLogs();
        assertEq(_prune(noUsdc, record), 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, TOKEN_REMOVED), 1);
        assertFalse(agg.isToken(USDC));
        assertEq(agg.sourceCount(USDC), 0, "its sources went with it");
        assertTrue(agg.isToken(WETH));
        assertEq(agg.sourceCount(WETH), 1);
    }

    /// A pool whose fee changed in the file: prune removes it, deploy puts it
    /// back with the new fee.
    function test_prune_thenDeploy_changesAPoolsParam() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        assertEq(agg.sources(WETH)[0].param & 0xFFFFFF, 2500);
        string memory changed = _cfg(
            string.concat(
                '"UniswapV2":{"contract":"UniswapV2Adapter","sources":[',
                '{"lender":"0x00000000000000000000000000000000000000A1","tokens":["WETH","USDC"],"param":3000}]}'
            )
        );

        vm.recordLogs();
        _sync(changed, record);
        assertEq(vm.getRecordedLogs().length, 0, "deploy alone leaves a registered pool as it is");
        assertEq(agg.sources(WETH)[0].param & 0xFFFFFF, 2500);

        assertEq(_prune(changed, record), 2, "both of the pair's sources");
        assertEq(agg.sourceCount(WETH) + agg.sourceCount(USDC), 0);

        _sync(changed, record);
        assertEq(agg.sources(WETH)[0].param & 0xFFFFFF, 3000);
        assertEq(agg.sources(USDC)[0].param & 0xFFFFFF, 3000);
        assertEq(_prune(changed, record), 0);
    }

    function test_prune_tokenWhoseWrappedFlagChanged() public {
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), "");
        string memory swapped = string.concat(
            '{"wrappedNative":{"WETH":"0x00000000000000000000000000000000000000E1",',
            '"USDC":"0x00000000000000000000000000000000000000C1"},"tokens":{},"adapters":{',
            V2_ONE,
            "}}"
        );
        assertEq(_prune(swapped, record), 1);
        assertFalse(agg.isToken(USDC));
        _sync(swapped, record);
        assertTrue(agg.isWrappedNative(USDC));
        assertEq(agg.sourceCount(USDC), 1);
    }

    function test_prune_onlyTheOwner() public {
        (, string memory record) = _sync(_cfg(V2_TWO), "");
        Deploy other = new Deploy();
        vm.expectRevert(bytes("Deploy: the sender is not the aggregator's owner"));
        other.pruneWith(_cfg(V2_ONE), record, address(other));
    }

    function test_prune_recordOfAnAggregatorThatIsNotThere() public {
        vm.expectRevert(bytes("Deploy: the recorded aggregator is not on this chain"));
        _prune(_cfg(V2_ONE), '{"aggregator":"0x000000000000000000000000000000000000dEaD","adapters":{}}');
    }

    function test_adapterTakenOutOfTheConfig_staysOnRecord() public {
        (, string memory record) = _sync(_cfg(string.concat(V2_ONE, ",", V3)), "");
        address v3 = vm.parseJsonAddress(record, ".adapters.UniswapV3");

        (, string memory record2) = _sync(_cfg(V2_ONE), record);
        assertEq(vm.parseJsonAddress(record2, ".adapters.UniswapV3"), v3);

        uint64 nonce = vm.getNonce(address(script));
        (, string memory record3) = _sync(_cfg(string.concat(V2_ONE, ",", V3)), record2);
        assertEq(vm.getNonce(address(script)), nonce, "put back, it is not deployed again");
        assertEq(vm.parseJsonAddress(record3, ".adapters.UniswapV3"), v3);
    }

    /// A record left by a run that never reached the chain names addresses
    /// with no code. They are deployed again.
    function test_recordOfContractsThatDoNotExist_isIgnored() public {
        string memory stale = '{"aggregator":"0x000000000000000000000000000000000000dEaD",'
            '"adapters":{"UniswapV2":"0x000000000000000000000000000000000000bEEF"}}';
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), stale);
        assertTrue(address(agg) != address(0xdEaD) && address(agg).code.length != 0);
        address v2 = vm.parseJsonAddress(record, ".adapters.UniswapV2");
        assertTrue(v2 != address(0xbEEF) && v2.code.length != 0);
        assertEq(agg.sourceCount(WETH), 1);
    }

    /// An adapter on record that belongs to another aggregator is not reused.
    function test_adapterOfAnotherAggregator_isNotReused() public {
        (, string memory first) = _sync(_cfg(V2_ONE), "");
        address foreign = vm.parseJsonAddress(first, ".adapters.UniswapV2");

        string memory mixed = string.concat(
            '{"aggregator":"0x000000000000000000000000000000000000dEaD","adapters":{"UniswapV2":"',
            vm.toString(foreign),
            '"}}'
        );
        (FlashAggregator agg, string memory record) = _sync(_cfg(V2_ONE), mixed);
        address v2 = vm.parseJsonAddress(record, ".adapters.UniswapV2");
        assertTrue(v2 != foreign);
        assertEq(IAdapterView(v2).core(), address(agg));
    }

    function test_nativeAndConstructorArgs() public {
        address factory = address(0xFAC);
        vm.etch(factory, hex"00");
        address net = address(0xBA1);
        address vault = address(0xBA2);
        address settings = address(0xBA3);
        vm.etch(net, hex"00");
        vm.etch(vault, hex"00");
        vm.etch(settings, hex"00");
        vm.mockCall(settings, abi.encodeWithSignature("flashLoanFeePPM(address)"), abi.encode(uint32(0)));

        string memory config = _cfg(
            string.concat(
                '"Thena":{"contract":"SolidlyAdapter","args":["0x0000000000000000000000000000000000000FAC"],"sources":[]},',
                '"Bancor":{"contract":"BancorV3Adapter","args":["0x0000000000000000000000000000000000000BA1",',
                '"0x0000000000000000000000000000000000000BA2","0x0000000000000000000000000000000000000BA3"],',
                '"sources":[{"lender":"0x0000000000000000000000000000000000000BA1","tokens":["NATIVE"]}]}'
            )
        );
        (FlashAggregator agg, string memory record) = _sync(config, "");

        assertEq(IAdapterView(vm.parseJsonAddress(record, ".adapters.Thena")).factory(), factory);
        address bancor = vm.parseJsonAddress(record, ".adapters.Bancor");
        assertEq(IAdapterView(bancor).network(), net);
        assertEq(agg.sourceCount(address(0)), 1, "NATIVE = a lender of native ETH");
        assertEq(agg.sources(address(0))[0].adapter, bancor);
    }

    function test_onlyTheOwnerCanRunItAgain() public {
        (, string memory record) = _sync(_cfg(V2_ONE), "");
        Deploy other = new Deploy();
        vm.expectRevert(bytes("Deploy: the sender is not the aggregator's owner"));
        other.sync(_cfg(V2_TWO), record, address(other));
    }

    function test_mistakesInTheConfig_areNamed() public {
        vm.expectRevert(bytes("Deploy: unknown adapter contract NoSuchAdapter"));
        _sync(_cfg('"X":{"contract":"NoSuchAdapter","sources":[]}'), "");

        vm.expectRevert(bytes("Deploy: unknown token DAI"));
        _sync(
            _cfg(
                '"UniswapV2":{"contract":"UniswapV2Adapter","sources":[{"lender":"0x00000000000000000000000000000000000000A1","tokens":["DAI"]}]}'
            ),
            ""
        );

        vm.expectRevert(bytes("Deploy: wrong number of args for SolidlyAdapter"));
        _sync(_cfg('"X":{"contract":"SolidlyAdapter","sources":[]}'), "");
    }

    /// The pools of the contract this project started from.
    function test_originalConfig() public {
        string memory config = vm.readFile("config/original.json");
        address w1 = vm.parseJsonAddress(config, ".wrappedNative.WNATIVE1.address");
        address w2 = vm.parseJsonAddress(config, ".wrappedNative.WNATIVE2.address");
        _standIns(config, ".adapters.UniswapV2.sources[", false);
        _standIns(config, ".adapters.UniswapV3.sources[", true);

        (FlashAggregator agg,) = _sync(config, "");
        assertEq(agg.tokens().length, 2);
        assertTrue(agg.isWrappedNative(w1) && agg.isWrappedNative(w2));
        assertEq(agg.sourceCount(w1), 9, "9 V2 pairs on the first");
        assertEq(agg.sourceCount(w2), 7, "3 V2 pairs + 4 V3 pools on the second");
    }

    function _standIns(string memory config, string memory list, bool v3) internal {
        for (uint256 i;; ++i) {
            string memory item = string.concat(list, vm.toString(i), "]");
            if (!vm.keyExistsJson(config, item)) break;
            address lender = vm.parseJsonAddress(config, string.concat(item, ".lender"));
            string memory symbol = vm.parseJsonStringArray(config, string.concat(item, ".tokens"))[0];
            address token = vm.parseJsonAddress(config, string.concat(".wrappedNative.", symbol, ".address"));
            vm.etch(lender, hex"00");
            vm.mockCall(lender, abi.encodeWithSignature("token0()"), abi.encode(token));
            vm.mockCall(lender, abi.encodeWithSignature("token1()"), abi.encode(address(0xdead)));
            if (v3) {
                vm.mockCall(lender, abi.encodeWithSignature("liquidity()"), abi.encode(uint128(1)));
                vm.mockCall(lender, abi.encodeWithSignature("fee()"), abi.encode(uint24(500)));
            } else {
                vm.mockCall(lender, abi.encodeWithSignature("getReserves()"), abi.encode(1, 1, 0));
            }
        }
    }

    /// Every chain file parses and names only tokens it lists.
    function test_everyChainFile_isWellFormed() public {
        Vm.DirEntry[] memory files = vm.readDir("config");
        assertGe(files.length, 8);
        for (uint256 f; f < files.length; ++f) {
            string memory config = vm.readFile(files[f].path);
            string[] memory labels = vm.parseJsonKeys(config, ".adapters");
            assertGt(labels.length, 0, files[f].path);
            for (uint256 a; a < labels.length; ++a) {
                string memory key = string.concat(".adapters.", labels[a]);
                string memory kind = vm.parseJsonString(config, string.concat(key, ".contract"));
                assertGt(bytes(kind).length, 0);
                for (uint256 i;; ++i) {
                    string memory item = string.concat(key, ".sources[", vm.toString(i), "]");
                    if (!vm.keyExistsJson(config, item)) break;
                    vm.parseJsonAddress(config, string.concat(item, ".lender"));
                    string[] memory symbols = vm.parseJsonStringArray(config, string.concat(item, ".tokens"));
                    assertGt(symbols.length, 0);
                    for (uint256 s; s < symbols.length; ++s) {
                        if (keccak256(bytes(symbols[s])) == keccak256("NATIVE")) continue;
                        assertTrue(
                            vm.keyExistsJson(config, string.concat(".wrappedNative.", symbols[s]))
                                || vm.keyExistsJson(config, string.concat(".tokens.", symbols[s])),
                            string.concat(files[f].path, ": ", symbols[s])
                        );
                    }
                }
            }
        }
    }
}
