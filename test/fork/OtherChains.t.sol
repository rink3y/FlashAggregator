// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {PancakeInfinityAdapter} from "../../src/adapters/PancakeInfinityAdapter.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {ScriptedStrategy} from "../mocks/Attackers.sol";
import {ForkHarness, IERC20Bal, IVaultLike} from "./ForkHarness.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

/// The adapters for protocols that are not on Ethereum mainnet, each against
/// the live contracts on its own chain: Solidly-style pools (Aerodrome on Base,
/// Velodrome on Optimism, Thena on BNB Chain), Algebra pools (QuickSwap V3 on
/// Polygon, Thena Fusion on BNB Chain, Camelot V3 on Arbitrum) and PancakeSwap
/// Infinity (BNB Chain and Base).
///
///   npm run test:fork
///
/// Each chain's tests are skipped unless its RPC is set: BASE_RPC_URL,
/// OPTIMISM_RPC_URL, BSC_RPC_URL, POLYGON_RPC_URL, ARBITRUM_RPC_URL.
contract OtherChainsForkTest is ForkHarness {
    // =========================================================================
    // Base: Aerodrome (Solidly-style) and PancakeSwap Infinity
    // =========================================================================

    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
    address internal constant AERODROME_FACTORY = 0x420DD381b31aEf6683db6B902084cB0FFECe40Da;
    address internal constant INFINITY_VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4; // same on BNB Chain

    function test_fork_base_aerodrome() public {
        if (!_fork("BASE_RPC_URL")) return;
        address solidly = _solidly(AERODROME_FACTORY);
        address volatile_ = _pool(AERODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", BASE_WETH, BASE_USDC, false));
        address stable = _pool(AERODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", BASE_USDC, BASE_USDBC, true));
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);
        _token(BASE_USDBC, false);

        _exercise("Aerodrome WETH/USDC volatile: WETH", BASE_WETH, solidly, volatile_, 0);
        _exercise("Aerodrome WETH/USDC volatile: USDC", BASE_USDC, solidly, volatile_, 0);
        _exercise("Aerodrome USDC/USDbC stable: USDC", BASE_USDC, solidly, stable, 0);
        _exercise("Aerodrome USDC/USDbC stable: USDbC", BASE_USDBC, solidly, stable, 0);
        _assertSwapFeeIsTight(solidly, volatile_, BASE_USDC, 0);
        _assertSwapFeeIsTight(solidly, stable, BASE_USDC, 0);

        // native mode: borrowed as WETH, handed over as ETH
        _add(BASE_WETH, solidly, volatile_, 0);
        _loan(address(0), agg.available(address(0)));
        assertEq(strat.lastValue(), strat.lastAmount(), "strategy was paid in native ETH");
    }

    /// The Uniswap V2 adapter can drive the same pools when it is told the
    /// fee, but then the fee is fixed; see test_fork_base_feeChange.
    function test_fork_base_aerodrome_throughTheV2Adapter() public {
        if (!_fork("BASE_RPC_URL")) return;
        address volatile_ = _pool(AERODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", BASE_WETH, BASE_USDC, false));
        address stable = _pool(AERODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", BASE_USDC, BASE_USDBC, true));
        _token(BASE_USDC, false);
        _exercise("Aerodrome volatile via V2 adapter (0.30%)", BASE_USDC, v2, volatile_, 3000);
        _exercise("Aerodrome stable via V2 adapter (0.05%)", BASE_USDC, v2, stable, 500);
    }

    /// Aerodrome's fee manager changes a pool's fee. The Solidly adapter
    /// follows it; the V2 adapter, told the old fee, makes the pool revert.
    function test_fork_base_feeChange() public {
        if (!_fork("BASE_RPC_URL")) return;
        address solidly = _solidly(AERODROME_FACTORY);
        address pool = _pool(AERODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", BASE_WETH, BASE_USDC, false));
        _token(BASE_USDC, false);
        uint256 amount = 10_000e6;

        _add(BASE_USDC, solidly, pool, 0);
        uint256 feeBefore = _loan(BASE_USDC, amount);
        assertEq(feeBefore, (amount * 10_000 + 9969) / 9970 - amount, "0.30%");

        (, bytes memory ret) = AERODROME_FACTORY.staticcall(abi.encodeWithSignature("feeManager()"));
        vm.prank(abi.decode(ret, (address)));
        (bool ok,) = AERODROME_FACTORY.call(abi.encodeWithSignature("setCustomFee(address,uint256)", pool, 100));
        assertTrue(ok, "could not change the fee");

        uint256 feeAfter = _loan(BASE_USDC, amount);
        assertEq(feeAfter, (amount * 10_000 + 9899) / 9900 - amount, "1.00%");

        vm.prank(owner);
        agg.removeSource(BASE_USDC, pool);
        _add(BASE_USDC, v2, pool, 3000); // the fee it used to be
        _fund(BASE_USDC, address(strat), feeAfter);
        vm.expectRevert();
        vm.prank(alice);
        agg.borrow1(BASE_USDC, amount, address(strat), abi.encode(TestStrategy.Mode.Repay, address(0), bytes("")));
    }

    function test_fork_base_pancakeInfinity() public {
        if (!_fork("BASE_RPC_URL")) return;
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);
        _exercise("PancakeSwap Infinity (Base): USDC", BASE_USDC, infinity, INFINITY_VAULT, 0);
        _exercise("PancakeSwap Infinity (Base): WETH", BASE_WETH, infinity, INFINITY_VAULT, 0);
    }

    // =========================================================================
    // Optimism: Velodrome V2 (Solidly-style)
    // =========================================================================

    address internal constant OP_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant OP_USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address internal constant OP_USDCE = 0x7F5c764cBc14f9669B88837ca1490cCa17c31607;
    address internal constant VELODROME_FACTORY = 0xF1046053aa5682b4F9a81b5481394DA16BE5FF5a;

    function test_fork_optimism_velodrome() public {
        if (!_fork("OPTIMISM_RPC_URL")) return;
        address solidly = _solidly(VELODROME_FACTORY);
        address volatile_ = _pool(VELODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", OP_WETH, OP_USDC, false));
        address stable = _pool(VELODROME_FACTORY, abi.encodeWithSignature("getPool(address,address,bool)", OP_USDC, OP_USDCE, true));
        _token(OP_WETH, true);
        _token(OP_USDC, false);
        _token(OP_USDCE, false);

        _exercise("Velodrome WETH/USDC volatile: WETH", OP_WETH, solidly, volatile_, 0);
        _exercise("Velodrome WETH/USDC volatile: USDC", OP_USDC, solidly, volatile_, 0);
        _exercise("Velodrome USDC/USDC.e stable: USDC", OP_USDC, solidly, stable, 0);
        _exercise("Velodrome USDC/USDC.e stable: USDC.e", OP_USDCE, solidly, stable, 0);
        _assertSwapFeeIsTight(solidly, volatile_, OP_USDC, 0);
        _assertSwapFeeIsTight(solidly, stable, OP_USDC, 0);
    }

    // =========================================================================
    // BNB Chain: PancakeSwap Infinity, Thena (Solidly-style) and Thena Fusion (Algebra)
    // =========================================================================

    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant BSC_USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address internal constant THENA_FACTORY = 0xAFD89d21BdB66d00817d4153E055830B1c2B3970;
    address internal constant THENA_FUSION_FACTORY = 0x306F06C147f064A010530292A1EB6737c3e378e4;

    function _bscTokens() internal {
        _token(WBNB, true);
        _token(BSC_USDT, false);
        _token(BSC_USDC, false);
    }

    function test_fork_bsc_pancakeInfinity() public {
        if (!_fork("BSC_RPC_URL")) return;
        _bscTokens();
        _exercise("PancakeSwap Infinity: USDT", BSC_USDT, infinity, INFINITY_VAULT, 0);
        _exercise("PancakeSwap Infinity: USDC", BSC_USDC, infinity, INFINITY_VAULT, 0);
        _exercise("PancakeSwap Infinity: WBNB", WBNB, infinity, INFINITY_VAULT, 0);

        // native mode: borrowed as WBNB, handed over as BNB
        _add(WBNB, infinity, INFINITY_VAULT, 0);
        uint256 vaultBnb = INFINITY_VAULT.balance;
        assertEq(_loan(address(0), agg.available(address(0))), 0, "free");
        assertEq(strat.lastValue(), strat.lastAmount(), "strategy was paid in native BNB");
        assertEq(INFINITY_VAULT.balance, vaultBnb, "the vault's own BNB was not touched");
    }

    /// The Vault is open to everyone while its loan runs. Taking more and not
    /// giving it back must sink the whole transaction.
    function test_fork_bsc_pancakeInfinity_takingExtraWhileUnlocked() public {
        if (!_fork("BSC_RPC_URL")) return;
        _bscTokens();
        _add(BSC_USDT, infinity, INFINITY_VAULT, 0);
        vm.prank(makeAddr("flashaggregator fork attacker"));
        ScriptedStrategy evil = new ScriptedStrategy();
        uint256 held = IERC20Bal(BSC_USDT).balanceOf(INFINITY_VAULT);
        uint256 amount = held / 2;

        address[3] memory wanted = [BSC_USDT, BSC_USDC, address(0)];
        for (uint256 i; i < wanted.length; ++i) {
            ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](2);
            c[0] = ScriptedStrategy.Call(
                INFINITY_VAULT, 0, abi.encodeCall(IVaultLike.take, (wanted[i], address(evil), 1 ether)), true
            );
            c[1] = ScriptedStrategy.Call(BSC_USDT, 0, abi.encodeWithSelector(0xa9059cbb, address(agg), amount), true);
            vm.expectRevert(bytes4(keccak256("CurrencyNotSettled()")));
            agg.borrow1(BSC_USDT, amount, address(evil), abi.encode(c));
        }
        assertEq(IERC20Bal(BSC_USDT).balanceOf(INFINITY_VAULT), held);
        assertEq(IERC20Bal(BSC_USDT).balanceOf(address(evil)), 0);

        // and nobody but the Vault, mid-loan, can make the adapter act
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        PancakeInfinityAdapter(payable(infinity)).lockAcquired(abi.encode(BSC_USDT, amount, uint256(0), bytes("")));
    }

    function test_fork_bsc_thena() public {
        if (!_fork("BSC_RPC_URL")) return;
        _bscTokens();
        address solidly = _solidly(THENA_FACTORY);
        address volatile_ = _pool(THENA_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", WBNB, BSC_USDT, false));
        address stable = _pool(THENA_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", BSC_USDT, BSC_USDC, true));

        _exercise("Thena WBNB/USDT volatile: WBNB", WBNB, solidly, volatile_, 0);
        _exercise("Thena WBNB/USDT volatile: USDT", BSC_USDT, solidly, volatile_, 0);
        _exercise("Thena USDT/USDC stable: USDT", BSC_USDT, solidly, stable, 0);
        _exercise("Thena USDT/USDC stable: USDC", BSC_USDC, solidly, stable, 0);
        _assertSwapFeeIsTight(solidly, volatile_, BSC_USDT, 0);
        _assertSwapFeeIsTight(solidly, stable, BSC_USDT, 0);
    }

    function test_fork_bsc_thenaFusion() public {
        if (!_fork("BSC_RPC_URL")) return;
        _bscTokens();
        address wbnbUsdt = _pool(THENA_FUSION_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", WBNB, BSC_USDT));
        address usdtUsdc = _pool(THENA_FUSION_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", BSC_USDT, BSC_USDC));

        _exercise("Thena Fusion WBNB/USDT: WBNB", WBNB, algebra, wbnbUsdt, 0);
        _exercise("Thena Fusion WBNB/USDT: USDT", BSC_USDT, algebra, wbnbUsdt, 0);
        _exercise("Thena Fusion USDT/USDC: USDT", BSC_USDT, algebra, usdtUsdc, 0);
        _exercise("Thena Fusion USDT/USDC: USDC", BSC_USDC, algebra, usdtUsdc, 0);
        _assertFlashFeeIsThePoolsOwn(algebra, wbnbUsdt, BSC_USDT);
        _assertFlashFeeIsThePoolsOwn(algebra, usdtUsdc, BSC_USDT);
    }

    /// Everything on BNB Chain in one loan per token, cheapest first.
    function test_fork_bsc_wholeBook() public {
        if (!_fork("BSC_RPC_URL")) return;
        _bscTokens();
        address solidly = _solidly(THENA_FACTORY);
        address tv = _pool(THENA_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", WBNB, BSC_USDT, false));
        address ts = _pool(THENA_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", BSC_USDT, BSC_USDC, true));
        address fv = _pool(THENA_FUSION_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", WBNB, BSC_USDT));
        address fs = _pool(THENA_FUSION_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", BSC_USDT, BSC_USDC));
        _add(BSC_USDT, infinity, INFINITY_VAULT, 0);
        _add(BSC_USDT, solidly, tv, 0);
        _add(BSC_USDT, solidly, ts, 0);
        _add(BSC_USDT, algebra, fv, 0);
        _add(BSC_USDT, algebra, fs, 0);
        _add(WBNB, infinity, INFINITY_VAULT, 0);
        _add(WBNB, solidly, tv, 0);
        _add(WBNB, algebra, fv, 0);

        address[3] memory tokens = [BSC_USDT, WBNB, address(0)];
        for (uint256 i; i < tokens.length; ++i) {
            uint256 max = agg.available(tokens[i]);
            (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(tokens[i], max);
            console.log("legs", legs.length, "amount", max);
            console.log("total fee", totalFee);
            assertEq(legs[0].lender, INFINITY_VAULT, "the free lender goes first");
            for (uint256 k = 1; k < legs.length; ++k) {
                assertGe(legs[k].fee * 1e18 / legs[k].amount + 1, legs[k - 1].fee * 1e18 / legs[k - 1].amount, "cheapest first");
            }
            uint256 g = gasleft();
            _loan(tokens[i], max);
            console.log("gas", g - gasleft());
        }
        _assertNothingLeftBehind(BSC_USDT);
        _assertNothingLeftBehind(WBNB);
    }

    // =========================================================================
    // Polygon: QuickSwap V3 (Algebra)
    // =========================================================================

    address internal constant WPOL = 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270;
    address internal constant POLYGON_USDCE = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;
    address internal constant POLYGON_WETH = 0x7ceB23fD6bC0adD59E62ac25578270cFf1b9f619;
    address internal constant QUICKSWAP_V3_FACTORY = 0x411b0fAcC3489691f28ad58c47006AF5E3Ab3A28;

    function test_fork_polygon_quickswapV3() public {
        if (!_fork("POLYGON_RPC_URL")) return;
        address polUsdc = _pool(QUICKSWAP_V3_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", WPOL, POLYGON_USDCE));
        address ethUsdc = _pool(QUICKSWAP_V3_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", POLYGON_WETH, POLYGON_USDCE));
        _token(WPOL, true);
        _token(POLYGON_USDCE, false);
        _token(POLYGON_WETH, false);

        _exercise("QuickSwap V3 WPOL/USDC.e: WPOL", WPOL, algebra, polUsdc, 0);
        _exercise("QuickSwap V3 WPOL/USDC.e: USDC.e", POLYGON_USDCE, algebra, polUsdc, 0);
        _exercise("QuickSwap V3 WETH/USDC.e: WETH", POLYGON_WETH, algebra, ethUsdc, 0);
        _exercise("QuickSwap V3 WETH/USDC.e: USDC.e", POLYGON_USDCE, algebra, ethUsdc, 0);
        _assertFlashFeeIsThePoolsOwn(algebra, polUsdc, POLYGON_USDCE);
        _assertFlashFeeIsThePoolsOwn(algebra, ethUsdc, POLYGON_USDCE);

        // The Uniswap V3 adapter cannot read a fee from an Algebra pool...
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, polUsdc, "not a V3 pool"));
        vm.prank(owner);
        agg.addSource(POLYGON_USDCE, v3, polUsdc, 0);
    }

    // =========================================================================
    // Arbitrum: Camelot V3 (Algebra with a fixed flash fee)
    // =========================================================================

    address internal constant ARB_WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant CAMELOT_V3_FACTORY = 0x1a3c9B1d2F0529D97f2afC5136Cc23e58f1FD35B;

    function test_fork_arbitrum_camelotV3() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        address pool = _pool(CAMELOT_V3_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", ARB_WETH, ARB_USDC));
        _token(ARB_WETH, true);
        _token(ARB_USDC, false);

        // Camelot charges a flat 0.01% on flash loans, whatever its swap fee is
        _exercise("Camelot V3 WETH/USDC: WETH", ARB_WETH, algebra, pool, 100);
        _exercise("Camelot V3 WETH/USDC: USDC", ARB_USDC, algebra, pool, 100);
        _fixedFee = 100;
        _assertFlashFeeIsThePoolsOwn(algebra, pool, ARB_USDC);
        _assertFlashFeeIsThePoolsOwn(algebra, pool, ARB_WETH);
    }

    address internal constant CAMELOT_V2_FACTORY = 0x6EcCab422D763aC031210895C81787E87B43A652;

    /// Camelot's older pairs are Uniswap V2 pairs with a fee per token that
    /// Camelot can change. The V2 adapter drives them when told the fee.
    function test_fork_arbitrum_camelotV2() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        address pair = _pool(CAMELOT_V2_FACTORY, abi.encodeWithSignature("getPair(address,address)", ARB_WETH, ARB_USDC));
        _token(ARB_WETH, true);
        _token(ARB_USDC, false);
        (, bytes memory ret) = pair.staticcall(abi.encodeWithSignature("token1FeePercent()"));
        uint96 feePpm = uint96(abi.decode(ret, (uint256)) * 10); // Camelot counts in 1/100,000
        console.log("Camelot V2 fee (ppm)", feePpm);

        _exercise("Camelot V2 WETH/USDC: USDC", ARB_USDC, v2, pair, feePpm);
        (, ret) = pair.staticcall(abi.encodeWithSignature("token0FeePercent()"));
        _exercise("Camelot V2 WETH/USDC: WETH", ARB_WETH, v2, pair, uint96(abi.decode(ret, (uint256)) * 10));
        _assertSwapFeeIsTight(v2, pair, ARB_USDC, feePpm);
    }
}
