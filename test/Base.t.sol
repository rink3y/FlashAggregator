// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

import {FlashAggregator} from "../src/FlashAggregator.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {MockERC20, MockUSDT, WETH9} from "./mocks/Tokens.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";

interface IV2Factory {
    function createPair(address a, address b) external returns (address);
}

interface IV2PairLike {
    function mint(address to) external returns (uint256);
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256, uint256, address, bytes calldata) external;
}

interface IV3Factory {
    function createPool(address a, address b, uint24 fee) external returns (address);
    function enableFeeAmount(uint24 fee, int24 tickSpacing) external;
}

interface IV3PoolLike {
    function initialize(uint160 sqrtPriceX96) external;
    function tickSpacing() external view returns (int24);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function mint(address recipient, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external
        returns (uint256, uint256);
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

interface IMintable {
    function mint(address to, uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
}

/// Deploys the aggregator next to the REAL Uniswap V2 and V3 contracts (their
/// published bytecode, from the Uniswap npm packages) and gives every test a
/// few helpers to create funded pairs and pools.
abstract contract Base is Test {
    string internal constant V2_FACTORY = "node_modules/@uniswap/v2-core/build/UniswapV2Factory.json";
    string internal constant V3_FACTORY =
        "node_modules/@uniswap/v3-core/artifacts/contracts/UniswapV3Factory.sol/UniswapV3Factory.json";

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");

    FlashAggregator internal agg;
    UniswapV2Adapter internal v2;
    UniswapV3Adapter internal v3;
    TestStrategy internal strat;

    WETH9 internal weth1;
    WETH9 internal weth2;
    MockERC20 internal usdc;
    MockUSDT internal usdt;

    IV2Factory internal v2Factory;
    IV3Factory internal v3Factory;

    function setUp() public virtual {
        agg = new FlashAggregator(owner);
        v2 = new UniswapV2Adapter(address(agg));
        v3 = new UniswapV3Adapter(address(agg));
        strat = new TestStrategy(address(agg));

        weth1 = new WETH9();
        weth2 = new WETH9();
        usdc = new MockERC20("USDC", 6);
        usdt = new MockUSDT();

        v2Factory = IV2Factory(_deploy(_artifact(V2_FACTORY), abi.encode(address(this))));
        v3Factory = IV3Factory(_deploy(_artifact(V3_FACTORY), ""));
        v3Factory.enableFeeAmount(100, 1); // the 0.01% tier

        vm.startPrank(owner);
        agg.addToken(address(weth1), true);
        agg.addToken(address(weth2), true);
        agg.addToken(address(usdc), false);
        agg.addToken(address(usdt), false);
        vm.stopPrank();
    }

    // ---- deploying published bytecode ---------------------------------------

    /// Creation bytecode from a Hardhat/Waffle artifact (string, with or without 0x).
    function _artifact(string memory path) internal view returns (bytes memory) {
        string memory hexCode = vm.parseJsonString(vm.readFile(path), ".bytecode");
        bytes memory raw = bytes(hexCode);
        if (raw.length >= 2 && raw[0] == "0" && raw[1] == "x") return vm.parseBytes(hexCode);
        return vm.parseBytes(string.concat("0x", hexCode));
    }

    function _deploy(bytes memory code, bytes memory args) internal returns (address a) {
        bytes memory init = bytes.concat(code, args);
        assembly {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "deploy failed");
    }

    /// Replaces every occurrence of a 4-byte selector — how we turn the real
    /// Uniswap bytecode into a "fork that renamed its callback".
    function _swapSelector(bytes memory code, bytes4 from, bytes4 to) internal pure returns (bytes memory) {
        uint256 hits;
        for (uint256 i; i + 4 <= code.length; ++i) {
            if (code[i] == from[0] && code[i + 1] == from[1] && code[i + 2] == from[2] && code[i + 3] == from[3]) {
                code[i] = to[0];
                code[i + 1] = to[1];
                code[i + 2] = to[2];
                code[i + 3] = to[3];
                ++hits;
            }
        }
        require(hits == 1, "selector not found exactly once");
        return code;
    }

    // ---- funding ------------------------------------------------------------

    function _give(address token, address to, uint256 amount) internal {
        if (token == address(weth1) || token == address(weth2)) {
            vm.deal(address(this), address(this).balance + amount);
            WETH9(payable(token)).deposit{value: amount}();
            WETH9(payable(token)).transfer(to, amount);
        } else {
            IMintable(token).mint(to, amount);
        }
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return IMintable(token).balanceOf(who);
    }

    /// A real V2 pair holding `amount` of `token` against a throwaway token.
    function _v2Pair(IV2Factory factory, address token, uint256 amount) internal returns (address pair) {
        MockERC20 other = new MockERC20("OTHER", 18);
        pair = factory.createPair(token, address(other));
        _give(token, pair, amount);
        other.mint(pair, 1_000_000e18);
        IV2PairLike(pair).mint(address(this));
    }

    function _v2Pair(address token, uint256 amount) internal returns (address) {
        return _v2Pair(v2Factory, token, amount);
    }

    /// A real V3 pool with full-range liquidity. Returns how much of `token` it holds.
    function _v3Pool(IV3Factory factory, address token, uint24 fee, uint128 liq)
        internal
        returns (address pool, uint256 held)
    {
        MockERC20 other = new MockERC20("OTHER", 18);
        pool = factory.createPool(token, address(other), fee);
        IV3PoolLike(pool).initialize(uint160(1 << 96)); // price 1
        int24 spacing = IV3PoolLike(pool).tickSpacing();
        int24 maxTick = (887272 / spacing) * spacing;
        IV3PoolLike(pool).mint(address(this), -maxTick, maxTick, liq, abi.encode(token, address(other)));
        held = _bal(token, pool);
    }

    function _v3Pool(address token, uint24 fee, uint128 liq) internal returns (address pool, uint256 held) {
        return _v3Pool(v3Factory, token, fee, liq);
    }

    function uniswapV3MintCallback(uint256 owed0, uint256 owed1, bytes calldata data) external {
        (address token, address other) = abi.decode(data, (address, address));
        address t0 = IV3PoolLike(msg.sender).token0();
        _give(token, msg.sender, t0 == token ? owed0 : owed1);
        MockERC20(other).mint(msg.sender, t0 == token ? owed1 : owed0);
    }

    // ---- registry shortcuts -------------------------------------------------

    function _addV2(address token, address pair) internal {
        vm.prank(owner);
        agg.addSource(token, address(v2), pair, 0);
    }

    function _addV3(address token, address pool) internal {
        vm.prank(owner);
        agg.addSource(token, address(v3), pool, 0);
    }

    function _data(TestStrategy.Mode mode) internal pure returns (bytes memory) {
        return abi.encode(mode, address(0), bytes(""));
    }

    function _fundStrategy(address token, uint256 amount) internal {
        if (token == address(0)) vm.deal(address(strat), address(strat).balance + amount);
        else _give(token, address(strat), amount);
    }
}
