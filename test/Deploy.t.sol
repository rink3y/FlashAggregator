// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";

/// Runs the deploy script against config/sources.json with stand-ins at the
/// listed addresses, to prove the file and the script agree: every pool lands
/// under the right token, with the right adapter and fee.
contract DeployTest is Test {
    address internal constant WETH1 = 0x82A618305706B14e7bcf2592D4B9324A366b6dAd;
    address internal constant WETH2 = 0x1953cab0E5bFa6D4a9BaD6E05fD46C1CC6527a5a;

    function test_deployScriptRegistersTheConfiguredSources() public {
        string memory json = vm.readFile("config/sources.json");
        _standIn(json, ".uniswapV2.pairs", ".uniswapV2.tokens", 0);
        uint24[4] memory fees = [uint24(100), 100, 500, 3000];
        address[] memory pools = vm.parseJsonAddressArray(json, ".uniswapV3.pools");
        _standIn(json, ".uniswapV3.pools", ".uniswapV3.tokens", 1);
        for (uint256 i; i < pools.length; ++i) {
            vm.mockCall(pools[i], abi.encodeWithSignature("fee()"), abi.encode(fees[i]));
        }

        Deploy script = new Deploy();
        FlashAggregator agg = script.deploy(json, address(script));

        assertEq(agg.owner(), address(script));
        address[] memory tokens = agg.tokens();
        assertEq(tokens.length, 2);
        assertEq(tokens[0], WETH1);
        assertEq(tokens[1], WETH2);
        assertTrue(agg.isWrappedNative(WETH1));
        assertTrue(agg.isWrappedNative(WETH2));
        assertEq(agg.sourceCount(WETH1), 9, "9 V2 pairs on WETH1");
        assertEq(agg.sourceCount(WETH2), 7, "3 V2 pairs + 4 V3 pools on WETH2");

        FlashAggregator.Source[] memory w2 = agg.sources(WETH2);
        for (uint256 i; i < 3; ++i) assertEq(w2[i].param & 0xFFFFFF, 3000, "V2 default 0.30%");
        for (uint256 i; i < 4; ++i) {
            assertEq(w2[3 + i].lender, pools[i]);
            assertEq(w2[3 + i].param & 0xFFFFFF, 0, "V3: no fixed fee stored");
            (bool ok, bytes memory ret) = w2[3 + i].adapter.staticcall(
                abi.encodeWithSignature("feeOn(address,address,uint96,uint256)", pools[i], WETH2, w2[3 + i].param, 1_000_000)
            );
            assertTrue(ok);
            assertEq(abi.decode(ret, (uint256)), fees[i], "V3 fee read from the pool");
            assertTrue(w2[3 + i].adapter != w2[0].adapter, "V3 pools use the V3 adapter");
        }
    }

    /// Makes each listed address answer like a pool holding its listed token.
    function _standIn(string memory json, string memory lendersKey, string memory tokensKey, uint256 kind) internal {
        address[] memory lenders = vm.parseJsonAddressArray(json, lendersKey);
        address[] memory tokens = vm.parseJsonAddressArray(json, tokensKey);
        assertEq(lenders.length, tokens.length);
        for (uint256 i; i < lenders.length; ++i) {
            vm.etch(lenders[i], hex"00");
            vm.mockCall(lenders[i], abi.encodeWithSignature("token0()"), abi.encode(tokens[i]));
            vm.mockCall(lenders[i], abi.encodeWithSignature("token1()"), abi.encode(address(0xdead)));
            if (kind == 0) {
                vm.mockCall(lenders[i], abi.encodeWithSignature("getReserves()"), abi.encode(1, 1, 0));
            } else {
                vm.mockCall(lenders[i], abi.encodeWithSignature("liquidity()"), abi.encode(uint128(1)));
            }
        }
    }
}
