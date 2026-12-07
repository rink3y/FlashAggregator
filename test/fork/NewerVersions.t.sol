// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {BancorV3Adapter} from "../../src/adapters/BancorV3Adapter.sol";
import {EulerV2Adapter} from "../../src/adapters/EulerV2Adapter.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {ForkHarness, IERC20Bal} from "./ForkHarness.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

/// The newer versions and remaining variants of the supported protocols, each
/// against the live contracts on the chain where it runs:
///
///   - concentrated-liquidity forks of Uniswap V3 whose fee moves: Aerodrome
///     Slipstream (Base), Velodrome Slipstream (Optimism), Shadow (Sonic)
///   - Algebra Integral: Camelot V4 (Arbitrum), SwapX (Sonic)
///   - more Solidly forks: Equalizer (Base), Velodrome V1 (Optimism), and
///     Ramses, which is refused
///   - Euler V2, Bancor V3 and Aave's GHO flash minter (Ethereum)
///   - the current deployments of Uniswap V3 / V4, PancakeSwap V2 / V3,
///     Aave V3, Morpho and Balancer V2 / V3 on Base, Arbitrum and BNB Chain
///
///   npm run test:fork
contract NewerVersionsForkTest is ForkHarness {
    function _repay() internal pure returns (bytes memory) {
        return abi.encode(TestStrategy.Mode.Repay, address(0), bytes(""));
    }

    /// Everything registered for `token`, in one loan.
    function _wholeBook(string memory name, address token) internal {
        uint256 max = agg.available(token);
        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(token, max);
        console.log(name, "legs", legs.length);
        console.log("   amount / fee", max, totalFee);
        uint256 g = gasleft();
        _loan(token, max);
        console.log("   gas", g - gasleft());
    }

    // =========================================================================
    // Base
    // =========================================================================

    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant AERO_SLIPSTREAM_FACTORY = 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A;
    address internal constant EQUALIZER_FACTORY = 0xEd8db60aCc29e14bC867a497D94ca6e3CeB5eC04;
    address internal constant BASE_UNI_V3_FACTORY = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
    address internal constant BASE_UNI_V4 = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant BASE_AAVE_V3 = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb; // same on every chain
    address internal constant BALANCER_V2 = 0xBA12222222228d8Ba445958a75a0704d566BF2C8; // same on every chain
    address internal constant BALANCER_V3 = 0xbA1333333333a1BA1108E8412f11850A5C319bA9; // same on every chain

    function _slipstream(address factory, address a, address b) internal view returns (address) {
        return _pool(factory, abi.encodeWithSignature("getPool(address,address,int24)", a, b, int24(100)));
    }

    /// Aerodrome's concentrated pools: Uniswap V3 pools whose fee the DEX
    /// changes continuously. The V3 adapter reads it for every loan.
    function test_fork_base_aerodromeSlipstream() public {
        if (!_fork("BASE_RPC_URL")) return;
        address pool = _slipstream(AERO_SLIPSTREAM_FACTORY, BASE_WETH, BASE_USDC);
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);

        _exercise("Aerodrome Slipstream WETH/USDC: USDC", BASE_USDC, v3, pool, 0);
        _exercise("Aerodrome Slipstream WETH/USDC: WETH", BASE_WETH, v3, pool, 0);
        _assertFlashFeeIsThePoolsOwn(v3, pool, BASE_USDC);

        // the fee moves; the next loan is priced, and charged, at the new one
        _add(BASE_USDC, v3, pool, 0);
        uint256 amount = 1_000_003;
        (, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("fee()"));
        uint256 feeNow = abi.decode(ret, (uint256));
        console.log("Slipstream fee right now (ppm)", feeNow);
        assertEq(_loan(BASE_USDC, amount), (amount * feeNow + 999_999) / 1_000_000);
        vm.mockCall(AERO_SLIPSTREAM_FACTORY, abi.encodeWithSignature("getSwapFee(address)", pool), abi.encode(uint24(7777)));
        assertEq(_loan(BASE_USDC, amount), (amount * 7777 + 999_999) / 1_000_000);
        vm.mockCall(AERO_SLIPSTREAM_FACTORY, abi.encodeWithSignature("getSwapFee(address)", pool), abi.encode(uint24(1)));
        assertEq(_loan(BASE_USDC, amount), 2);
    }

    /// Equalizer reports its fee per pair, as a fraction of 1e18.
    function test_fork_base_equalizer() public {
        if (!_fork("BASE_RPC_URL")) return;
        address solidly = _solidly(EQUALIZER_FACTORY);
        address pair = _pool(EQUALIZER_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", BASE_WETH, BASE_USDC, false));
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);
        _exercise("Equalizer WETH/USDC: USDC", BASE_USDC, solidly, pair, 0);
        _exercise("Equalizer WETH/USDC: WETH", BASE_WETH, solidly, pair, 0);
        _assertSwapFeeIsTight(solidly, pair, BASE_USDC, 0);
    }

    function test_fork_base_currentDeployments() public {
        if (!_fork("BASE_RPC_URL")) return;
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);
        address uni3 = _pool(BASE_UNI_V3_FACTORY, abi.encodeWithSignature("getPool(address,address,uint24)", BASE_WETH, BASE_USDC, uint24(500)));

        _exercise("Uniswap V4 (Base): USDC", BASE_USDC, v4, BASE_UNI_V4, 0);
        _exercise("Uniswap V4 (Base): WETH", BASE_WETH, v4, BASE_UNI_V4, 0);
        _exercise("Uniswap V3 (Base) 0.05%: USDC", BASE_USDC, v3, uni3, 0);
        _exercise("Aave V3 (Base): USDC", BASE_USDC, aave, BASE_AAVE_V3, 0, _aToken(BASE_AAVE_V3, BASE_USDC));
        _exercise("Aave V3 (Base): WETH", BASE_WETH, aave, BASE_AAVE_V3, 0, _aToken(BASE_AAVE_V3, BASE_WETH));
        _exercise("Morpho (Base): USDC", BASE_USDC, morpho, MORPHO, 0);
        _exercise("Morpho (Base): WETH", BASE_WETH, morpho, MORPHO, 0);
        _exercise("Balancer V3 (Base): USDC", BASE_USDC, bal3, BALANCER_V3, 0);
        _exercise("Balancer V2 (Base): USDC", BASE_USDC, bal2, BALANCER_V2, 0);
    }

    /// Eleven kinds of lender on Base, all emptied by one loan.
    function test_fork_base_wholeBook() public {
        if (!_fork("BASE_RPC_URL")) return;
        _token(BASE_WETH, true);
        _token(BASE_USDC, false);
        address aerodrome = 0x420DD381b31aEf6683db6B902084cB0FFECe40Da;
        address aero = _solidly(aerodrome);
        address eq = _solidly(EQUALIZER_FACTORY);
        address[2] memory tokens = [BASE_USDC, BASE_WETH];
        for (uint256 i; i < 2; ++i) {
            address t = tokens[i];
            _add(t, v4, BASE_UNI_V4, 0);
            _add(t, morpho, MORPHO, 0);
            _add(t, bal3, BALANCER_V3, 0);
            _add(t, bal2, BALANCER_V2, 0);
            _add(t, infinity, 0x238a358808379702088667322f80aC48bAd5e6c4, 0);
            _add(t, aave, BASE_AAVE_V3, 0);
            _add(t, v3, _slipstream(AERO_SLIPSTREAM_FACTORY, BASE_WETH, BASE_USDC), 0);
            _add(t, v3, _pool(BASE_UNI_V3_FACTORY, abi.encodeWithSignature("getPool(address,address,uint24)", BASE_WETH, BASE_USDC, uint24(500))), 0);
            _add(t, aero, _pool(aerodrome, abi.encodeWithSignature("getPool(address,address,bool)", BASE_WETH, BASE_USDC, false)), 0);
            _add(t, eq, _pool(EQUALIZER_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", BASE_WETH, BASE_USDC, false)), 0);
        }
        _wholeBook("Base USDC", BASE_USDC);
        _wholeBook("Base WETH", BASE_WETH);
        _wholeBook("Base native ETH", address(0));
        assertEq(_loan(BASE_USDC, 1_000_000e6), 0, "1M USDC on Base is free");
        _assertNothingLeftBehind(BASE_USDC);
        _assertNothingLeftBehind(BASE_WETH);
    }

    // =========================================================================
    // Optimism
    // =========================================================================

    address internal constant OP_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant OP_USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address internal constant OP_USDCE = 0x7F5c764cBc14f9669B88837ca1490cCa17c31607;
    address internal constant VELO_SLIPSTREAM_FACTORY = 0xCc0bDDB707055e04e497aB22a59c2aF4391cd12F;
    address internal constant VELODROME_V1_FACTORY = 0x25CbdDb98b35ab1FF77413456B31EC81A6B6B746;

    function test_fork_optimism_velodromeSlipstream() public {
        if (!_fork("OPTIMISM_RPC_URL")) return;
        address pool = _slipstream(VELO_SLIPSTREAM_FACTORY, OP_WETH, OP_USDC);
        _token(OP_WETH, true);
        _token(OP_USDC, false);
        _exercise("Velodrome Slipstream WETH/USDC: USDC", OP_USDC, v3, pool, 0);
        _exercise("Velodrome Slipstream WETH/USDC: WETH", OP_WETH, v3, pool, 0);
        _assertFlashFeeIsThePoolsOwn(v3, pool, OP_USDC);
    }

    /// The first Velodrome: one fee per pool type, getFee(stable).
    function test_fork_optimism_velodromeV1() public {
        if (!_fork("OPTIMISM_RPC_URL")) return;
        address solidly = _solidly(VELODROME_V1_FACTORY);
        address pair = _pool(VELODROME_V1_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", OP_WETH, OP_USDCE, false));
        _token(OP_WETH, true);
        _token(OP_USDCE, false);
        _exercise("Velodrome V1 WETH/USDC.e: WETH", OP_WETH, solidly, pair, 0);
        _exercise("Velodrome V1 WETH/USDC.e: USDC.e", OP_USDCE, solidly, pair, 0);
        _assertSwapFeeIsTight(solidly, pair, OP_USDCE, 0);
    }

    // =========================================================================
    // Arbitrum
    // =========================================================================

    address internal constant ARB_WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant CAMELOT_V4_FACTORY = 0xBefC4b405041c5833f53412fF997ed2f697a2f37;
    address internal constant RAMSES_LEGACY_FACTORY = 0xAAA20D08e59F6561f242b08513D36266C5A29415;
    address internal constant ARB_UNI_V4 = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant ARB_AAVE_V3 = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;

    /// Algebra Integral: the adapter recognises it and plans its flat 0.01%.
    function test_fork_arbitrum_camelotV4() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        address pool = _pool(CAMELOT_V4_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", ARB_WETH, ARB_USDC));
        _token(ARB_WETH, true);
        _token(ARB_USDC, false);
        _exercise("Camelot V4 WETH/USDC: USDC", ARB_USDC, algebra, pool, 0);
        _exercise("Camelot V4 WETH/USDC: WETH", ARB_WETH, algebra, pool, 0);
        _assertFlashFeeIsThePoolsOwn(algebra, pool, ARB_USDC);
        _assertFlashFeeIsThePoolsOwn(algebra, pool, ARB_WETH);
    }

    function test_fork_arbitrum_currentDeployments() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        _token(ARB_WETH, true);
        _token(ARB_USDC, false);
        _exercise("Uniswap V4 (Arbitrum): USDC", ARB_USDC, v4, ARB_UNI_V4, 0);
        _exercise("Uniswap V4 (Arbitrum): WETH", ARB_WETH, v4, ARB_UNI_V4, 0);
        _exercise("Aave V3 (Arbitrum): USDC", ARB_USDC, aave, ARB_AAVE_V3, 0, _aToken(ARB_AAVE_V3, ARB_USDC));
        _exercise("Aave V3 (Arbitrum): WETH", ARB_WETH, aave, ARB_AAVE_V3, 0, _aToken(ARB_AAVE_V3, ARB_WETH));
        _exercise("Balancer V2 (Arbitrum): USDC", ARB_USDC, bal2, BALANCER_V2, 0);
        _exercise("Balancer V3 (Arbitrum): USDC", ARB_USDC, bal3, BALANCER_V3, 0);
    }

    /// Ramses's older pairs let a flash swap go without a fee, so planning the
    /// factory's fee for them would overpay. The adapter turns them down.
    function test_fork_arbitrum_ramsesLegacyIsRefused() public {
        if (!_fork("ARBITRUM_RPC_URL")) return;
        address solidly = _solidly(RAMSES_LEGACY_FACTORY);
        address pair = _pool(RAMSES_LEGACY_FACTORY, abi.encodeWithSignature("getPair(address,address,bool)", ARB_WETH, ARB_USDC, false));
        _token(ARB_WETH, true);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pair, "Ramses-style pairs are not supported"));
        vm.prank(owner);
        agg.addSource(ARB_WETH, solidly, pair, 0);

        // what the adapter would have charged, against what the pair accepts
        _fund(ARB_WETH, address(direct), 1 ether);
        direct.flashSwap(pair, ARB_WETH, 0.1 ether, 0.1 ether);
    }

    // =========================================================================
    // BNB Chain
    // =========================================================================

    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant PANCAKE_V2_FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    address internal constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address internal constant BSC_UNI_V4 = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    address internal constant BSC_AAVE_V3 = 0x6807dc923806fE8Fd134338EABCA509979a7e0cB;

    function test_fork_bsc_pancakeV2AndV3() public {
        if (!_fork("BSC_RPC_URL")) return;
        address pair = _pool(PANCAKE_V2_FACTORY, abi.encodeWithSignature("getPair(address,address)", WBNB, BSC_USDT));
        address pool = _pool(PANCAKE_V3_FACTORY, abi.encodeWithSignature("getPool(address,address,uint24)", WBNB, BSC_USDT, uint24(100)));
        _token(WBNB, true);
        _token(BSC_USDT, false);

        // PancakeSwap V2 charges 0.25% and calls back pancakeCall
        _exercise("PancakeSwap V2 WBNB/USDT: USDT", BSC_USDT, v2, pair, 2500);
        _exercise("PancakeSwap V2 WBNB/USDT: WBNB", WBNB, v2, pair, 2500);
        _assertSwapFeeIsTight(v2, pair, BSC_USDT, 2500);

        _exercise("PancakeSwap V3 WBNB/USDT 0.01%: USDT", BSC_USDT, v3, pool, 0);
        _exercise("PancakeSwap V3 WBNB/USDT 0.01%: WBNB", WBNB, v3, pool, 0);
        _assertFlashFeeIsThePoolsOwn(v3, pool, BSC_USDT);
    }

    function test_fork_bsc_currentDeployments() public {
        if (!_fork("BSC_RPC_URL")) return;
        _token(WBNB, true);
        _token(BSC_USDT, false);
        _exercise("Uniswap V4 (BNB Chain): USDT", BSC_USDT, v4, BSC_UNI_V4, 0);
        _exercise("Uniswap V4 (BNB Chain): WBNB", WBNB, v4, BSC_UNI_V4, 0);
        _exercise("Aave V3 (BNB Chain): USDT", BSC_USDT, aave, BSC_AAVE_V3, 0, _aToken(BSC_AAVE_V3, BSC_USDT));
        _exercise("Aave V3 (BNB Chain): WBNB", WBNB, aave, BSC_AAVE_V3, 0, _aToken(BSC_AAVE_V3, WBNB));
    }

    address internal constant BSC_USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address internal constant LISTA_MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;
    address internal constant BSC_USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
    address internal constant LISUSD = 0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5;
    address internal constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;

    /// Lista's Moolah is Morpho Blue with the callback renamed: the Morpho
    /// adapter borrows everything it holds, for free.
    function test_fork_bsc_listaMoolah() public {
        if (!_fork("BSC_RPC_URL")) return;
        _token(WBNB, true);
        _token(BSC_USDT, false);
        _token(BSC_USDC, false);
        _exercise("Lista Moolah: WBNB", WBNB, morpho, LISTA_MOOLAH, 0);
        _exercise("Lista Moolah: USDT", BSC_USDT, morpho, LISTA_MOOLAH, 0);
        _exercise("Lista Moolah: USDC", BSC_USDC, morpho, LISTA_MOOLAH, 0);
        _token(BSC_USD1, false);
        _token(LISUSD, false);
        _token(BTCB, false);
        _exercise("Lista Moolah: USD1", BSC_USD1, morpho, LISTA_MOOLAH, 0);
        _exercise("Lista Moolah: lisUSD", LISUSD, morpho, LISTA_MOOLAH, 0);
        _exercise("Lista Moolah: BTCB", BTCB, morpho, LISTA_MOOLAH, 0);

        _add(WBNB, morpho, LISTA_MOOLAH, 0);
        assertEq(agg.quote1(WBNB, 100_000 ether), 100_000 ether, "100,000 WBNB costs no fee");
    }

    // =========================================================================
    // Sonic
    // =========================================================================

    address internal constant WS = 0x039e2fB66102314Ce7b64Ce5Ce3E5183bc94aD38;
    address internal constant SONIC_USDC = 0x29219dd400f2Bf60E5a23d13Be72B486D4038894;
    address internal constant SWAPX_FACTORY = 0x8121a3F8c4176E9765deEa0B95FA2BDfD3016794;
    address internal constant SHADOW_CL_FACTORY = 0xcD2d0637c94fe77C2896BbCBB174cefFb08DE6d7;

    function test_fork_sonic_swapxAndShadow() public {
        if (!_fork("SONIC_RPC_URL")) return;
        address swapx = _pool(SWAPX_FACTORY, abi.encodeWithSignature("poolByPair(address,address)", WS, SONIC_USDC));
        address shadow = _pool(SHADOW_CL_FACTORY, abi.encodeWithSignature("getPool(address,address,int24)", WS, SONIC_USDC, int24(50)));
        _token(WS, true);
        _token(SONIC_USDC, false);

        // SwapX is Algebra Integral
        _exercise("SwapX wS/USDC: USDC", SONIC_USDC, algebra, swapx, 0);
        _exercise("SwapX wS/USDC: wS", WS, algebra, swapx, 0);
        _assertFlashFeeIsThePoolsOwn(algebra, swapx, SONIC_USDC);

        // Shadow's concentrated pools are Uniswap V3 pools with a moving fee
        _exercise("Shadow wS/USDC: USDC", SONIC_USDC, v3, shadow, 0);
        _exercise("Shadow wS/USDC: wS", WS, v3, shadow, 0);
        _assertFlashFeeIsThePoolsOwn(v3, shadow, SONIC_USDC);
    }

    // =========================================================================
    // Ethereum: Euler V2, Bancor V3, GHO
    // =========================================================================

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant LINK = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address internal constant BNT = 0x1F573D6Fb3F13d689FF844B4cE37794d79a7FF1C;
    address internal constant GHO = 0x40D16FC0246aD3160Ccc09B8D0D3A2cD28aE6C2f;

    address internal constant EULER_VAULT_FACTORY = 0x29a56a1b8214D9Cf7c5561811750D5cBDb45CC8e;
    address internal constant EULER_USDC_VAULT = 0x797DD80692c3b2dAdabCe8e30C07fDE5307D48a9;
    address internal constant EULER_VAULT_WITH_FLASH_LOANS_OFF = 0xd001f0a15D272542687b2677BA627f48A4333b5d;
    address internal constant BANCOR_NETWORK = 0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB;
    address internal constant BANCOR_VAULT = 0x649765821D9f64198c905eC0B2B037a4a52Bc373;
    address internal constant BANCOR_SETTINGS = 0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F;
    address internal constant GHO_FLASH_MINTER = 0xb639D208Bcf0589D54FaC24E655C79EC529762B8;

    /// The Euler vault of `asset` with the most cash, among the first vaults created.
    function _eulerVault(address asset) internal view returns (address best) {
        (bool ok, bytes memory ret) =
            EULER_VAULT_FACTORY.staticcall(abi.encodeWithSignature("getProxyListSlice(uint256,uint256)", 0, 60));
        require(ok, "euler factory");
        address[] memory vaults = abi.decode(ret, (address[]));
        uint256 most;
        for (uint256 i; i < vaults.length; ++i) {
            (, ret) = vaults[i].staticcall(abi.encodeWithSignature("asset()"));
            if (abi.decode(ret, (address)) != asset) continue;
            (, ret) = vaults[i].staticcall(abi.encodeWithSignature("cash()"));
            if (abi.decode(ret, (uint256)) > most) (best, most) = (vaults[i], abi.decode(ret, (uint256)));
        }
        require(best != address(0), "no such vault");
    }

    function test_fork_ethereum_eulerV2() public {
        if (!_fork("ETH_RPC_URL")) return;
        _token(USDC, false);
        _token(WETH, true);
        address wethVault = _eulerVault(WETH);

        _exercise("Euler V2 USDC vault", USDC, euler, EULER_USDC_VAULT, 0);
        _exercise("Euler V2 WETH vault", WETH, euler, wethVault, 0);

        // two vaults of the same token are two lenders
        address other = 0xB93d4928f39fBcd6C89a7DFbF0A867E6344561bE;
        _add(USDC, euler, EULER_USDC_VAULT, 0);
        _add(USDC, euler, other, 0);
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(USDC, agg.available(USDC));
        assertEq(legs.length, 2);
        assertEq(fee, 0);
        _loan(USDC, agg.available(USDC));

        // native mode through a WETH vault
        _add(WETH, euler, wethVault, 0);
        assertEq(_loan(address(0), agg.available(address(0))), 0);
        assertEq(strat.lastValue(), strat.lastAmount(), "strategy was paid in native ETH");

        // a vault only lends its own asset
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, wethVault, "vault does not hold this token"));
        vm.prank(owner);
        agg.addSource(USDC, euler, wethVault, 0);
        // and nobody but the vault, mid-loan, can make the adapter act
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        EulerV2Adapter(euler).onFlashLoan(abi.encode(USDC, uint256(1), uint256(0), bytes("")));
    }

    /// A vault whose governor switched flash loans off still has cash, but
    /// lends nothing, so it is left out instead of breaking the loan.
    function test_fork_ethereum_eulerV2_vaultWithFlashLoansOff() public {
        if (!_fork("ETH_RPC_URL")) return;
        address vault = EULER_VAULT_WITH_FLASH_LOANS_OFF;
        (, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("asset()"));
        address asset = abi.decode(ret, (address));
        (, ret) = vault.staticcall(abi.encodeWithSignature("cash()"));
        assertGt(abi.decode(ret, (uint256)), 0, "the vault has cash");

        // it really refuses
        (bool ok,) = vault.call(abi.encodeWithSignature("flashLoan(uint256,bytes)", 1, ""));
        assertFalse(ok, "flash loans are off on this vault");

        _token(asset, false);
        _add(asset, euler, vault, 0);
        assertEq(agg.available(asset), 0);
    }

    function _bancor() internal returns (address a) {
        vm.prank(makeAddr("flashaggregator fork deployer"));
        a = address(new BancorV3Adapter(address(agg), BANCOR_NETWORK, BANCOR_VAULT, BANCOR_SETTINGS));
        adapters.push(a);
    }

    function test_fork_ethereum_bancorV3() public {
        if (!_fork("ETH_RPC_URL")) return;
        address bancor = _bancor();
        address[5] memory tokens = [LINK, USDC, DAI, WBTC, BNT];
        string[5] memory names = ["Bancor V3: LINK", "Bancor V3: USDC", "Bancor V3: DAI", "Bancor V3: WBTC", "Bancor V3: BNT"];
        for (uint256 i; i < tokens.length; ++i) {
            _token(tokens[i], false);
            _exercise(names[i], tokens[i], bancor, BANCOR_NETWORK, 0, BANCOR_VAULT);
        }

        // Bancor's admin sets a flash-loan fee: the next loan is priced with
        // it, rounded down the way Bancor rounds.
        _add(LINK, bancor, BANCOR_NETWORK, 0);
        assertEq(_loan(LINK, 1_000_003), 0, "no fee today");
        (, bytes memory ret) =
            BANCOR_SETTINGS.staticcall(abi.encodeWithSignature("getRoleMember(bytes32,uint256)", keccak256("ROLE_ADMIN"), 0));
        vm.prank(abi.decode(ret, (address)));
        (bool ok,) = BANCOR_SETTINGS.call(abi.encodeWithSignature("setFlashLoanFeePPM(address,uint32)", LINK, uint32(900)));
        assertTrue(ok, "could not set the fee");
        assertEq(_loan(LINK, 1_000_003), 900, "0.09%, rounded down");
        assertEq(_loan(LINK, 1111), 0, "rounds down to nothing");
        uint256 big = agg.available(LINK);
        assertEq(_loan(LINK, big), (big * 900) / 1_000_000);

        // only the network this adapter was deployed for
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, BANCOR_VAULT, "not this adapter's Bancor network"));
        vm.prank(owner);
        agg.addSource(USDC, bancor, BANCOR_VAULT, 0);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        BancorV3Adapter(payable(bancor)).onFlashLoan(address(this), LINK, 1, 0, abi.encode(LINK, uint256(1), uint256(0), bytes("")));
    }

    /// Aave's GHO flash minter, an ERC-3156 lender that creates GHO on the spot.
    function test_fork_ethereum_ghoFlashMinter() public {
        if (!_fork("ETH_RPC_URL")) return;
        _token(GHO, false);
        uint256 max = _exercise("GHO flash minter", GHO, erc3156, GHO_FLASH_MINTER, 0, address(0));
        assertGt(max, 100_000e18);
        assertEq(IERC20Bal(GHO).allowance(erc3156, GHO_FLASH_MINTER), 0, "approval left behind");
    }
}
