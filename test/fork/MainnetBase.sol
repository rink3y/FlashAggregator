// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {UniswapV2Adapter} from "../../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {BalancerV2Adapter} from "../../src/adapters/BalancerV2Adapter.sol";
import {BalancerV3Adapter} from "../../src/adapters/BalancerV3Adapter.sol";
import {AaveV3Adapter} from "../../src/adapters/AaveV3Adapter.sol";
import {ERC3156Adapter} from "../../src/adapters/ERC3156Adapter.sol";
import {MorphoAdapter} from "../../src/adapters/MorphoAdapter.sol";
import {BancorV3Adapter} from "../../src/adapters/BancorV3Adapter.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
}

interface IWETHMin {
    function deposit() external payable;
    function transfer(address, uint256) external returns (bool);
}

/// Everything the mainnet fork tests share: the real addresses, a fresh
/// deployment of the aggregator and all adapters on the fork, and helpers.
abstract contract MainnetBase is Test {
    // tokens
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;

    // Uniswap V2 and Sushi pairs
    address internal constant UNI2_USDC_WETH = 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc;
    address internal constant UNI2_WETH_USDT = 0x0d4a11d5EEaaC28EC3F61d100daF4d40471f1852;
    address internal constant UNI2_DAI_WETH = 0xA478c2975Ab1Ea89e8196811F51A7B7Ade33eB11;
    address internal constant SUSHI_USDC_WETH = 0x397FF1542f962076d0BFE58eA045FfA2d347ACa0;
    address internal constant SUSHI_WETH_USDT = 0x06da0fd433C1A5d7a4faa01111c044910A184553;

    // Uniswap V3 pools, and a Pancake V3 pool (a fork with a renamed callback)
    address internal constant UNI3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant UNI3_USDC_WETH_030 = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;
    address internal constant UNI3_WETH_USDT_005 = 0x11b815efB8f581194ae79006d24E0d814B7697F6;
    address internal constant UNI3_WETH_USDT_030 = 0x4e68Ccd3E89f51C3074ca5072bbAC773960dFa36;
    address internal constant UNI3_USDC_USDT_001 = 0x3416cF6C708Da44DB2624D63ea0AAef7113527C6;
    address internal constant UNI3_DAI_USDC_001 = 0x5777d92f208679DB4b9778590Fa3CAB3aC9e2168;
    address internal constant CAKE3_USDC_WETH_005 = 0x1ac1A8FEaAEa1900C4166dEeed0C11cC10669D36;

    // singletons
    address internal constant UNI4_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant BALANCER_V2 = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address internal constant BALANCER_V3 = 0xbA1333333333a1BA1108E8412f11850A5C319bA9;
    address internal constant AAVE_V3 = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address internal constant SPARK = 0xC13e21B648A5Ee794902342038FF3aDAB66BE987;
    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant MAKER_FLASH = 0x60744434d6339a6B27d73d9Eda62b6F66a0a04FA;
    address internal constant BANCOR_NETWORK = 0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB;
    address internal constant BANCOR_VAULT = 0x649765821D9f64198c905eC0B2B037a4a52Bc373;
    address internal constant BANCOR_SETTINGS = 0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F;

    /// Native ETH: the "token" its lenders are registered for.
    address internal constant NATIVE = address(0);

    // Not makeAddr("owner"): the private keys of such obvious names are public,
    // and on mainnet that address now carries code that forwards any ETH it
    // receives to someone else.
    address internal owner = makeAddr("flashaggregator fork owner");
    address internal alice = makeAddr("flashaggregator fork alice");
    bool internal live;

    FlashAggregator internal agg;
    TestStrategy internal strat;
    address internal v2;
    address internal v3;
    address internal v4;
    address internal bal2;
    address internal bal3;
    address internal aave;
    address internal erc3156;
    address internal morpho;
    address internal bancor;

    function setUp() public virtual {
        string memory url = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        uint256 pinned = vm.envOr("FORK_BLOCK", uint256(0));
        if (pinned == 0) vm.createSelectFork(url);
        else vm.createSelectFork(url, pinned);
        live = true;

        // Deploy from a fresh address: the default test addresses are so well
        // known that people have sent them real ETH and tokens on mainnet.
        vm.startPrank(makeAddr("flashaggregator fork deployer"));
        agg = new FlashAggregator(owner);
        strat = new TestStrategy(address(agg));
        v2 = address(new UniswapV2Adapter(address(agg)));
        v3 = address(new UniswapV3Adapter(address(agg)));
        v4 = address(new UniswapV4Adapter(address(agg)));
        bal2 = address(new BalancerV2Adapter(address(agg)));
        bal3 = address(new BalancerV3Adapter(address(agg)));
        aave = address(new AaveV3Adapter(address(agg)));
        erc3156 = address(new ERC3156Adapter(address(agg)));
        morpho = address(new MorphoAdapter(address(agg)));
        bancor = address(new BancorV3Adapter(address(agg), BANCOR_NETWORK, BANCOR_VAULT, BANCOR_SETTINGS));
        vm.stopPrank();

        vm.startPrank(owner);
        agg.addToken(WETH, true);
        agg.addToken(USDC, false);
        agg.addToken(USDT, false);
        agg.addToken(DAI, false);
        vm.stopPrank();
    }

    modifier onFork() {
        if (!live) {
            vm.skip(true);
            return;
        }
        _;
    }

    // ---- helpers ------------------------------------------------------------

    function _add(address token, address adapter, address lender) internal {
        vm.prank(owner);
        agg.addSource(token, adapter, lender, 0);
    }

    function _fund(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (token == address(0)) {
            vm.deal(to, to.balance + amount);
        } else if (token == WETH) {
            vm.deal(address(this), amount);
            IWETHMin(WETH).deposit{value: amount}();
            IWETHMin(WETH).transfer(to, amount);
        } else {
            deal(token, to, IERC20Min(token).balanceOf(to) + amount);
        }
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : IERC20Min(token).balanceOf(who);
    }

    function _adapters() internal view returns (address[9] memory) {
        return [v2, v3, v4, bal2, bal3, aave, erc3156, morpho, bancor];
    }

    /// One loan of `amount`, with the strategy holding exactly the fee
    /// beforehand, and the books checked afterwards.
    function _loan(address token, uint256 amount) internal returns (uint256 fee) {
        fee = agg.quote1(token, amount) - amount;
        _fund(token, address(strat), fee);
        uint256 stratBefore = _bal(token, address(strat));

        vm.prank(alice);
        agg.borrow1(token, amount, address(strat), abi.encode(TestStrategy.Mode.Repay, address(0), bytes("")));

        assertEq(strat.balanceDuringLoan(), stratBefore + amount, "strategy held the whole loan");
        assertEq(_bal(token, address(strat)), stratBefore - fee, "strategy paid exactly the quoted fee");
        _assertNothingLeftBehind(token);
    }

    function _assertNothingLeftBehind(address token) internal view {
        assertEq(address(agg).balance, 0, "aggregator holds no ETH");
        address t = token == address(0) ? WETH : token;
        assertEq(IERC20Min(t).balanceOf(address(agg)), 0, "aggregator holds no tokens");
        address[9] memory list = _adapters();
        for (uint256 i; i < list.length; ++i) {
            // Aave rounds the premium to the nearest unit, we plan it rounded up
            assertLe(IERC20Min(t).balanceOf(list[i]), list[i] == aave ? 3 : 0, "adapter holds nothing");
            assertEq(list[i].balance, 0, "adapter holds no ETH");
        }
    }

    /// Registers one source on its own, then borrows a small odd amount, the
    /// whole of it, and a small amount again. `holder` is where the lender
    /// keeps the token; it must never end up with less.
    function _exercise(string memory name, address token, address adapter, address lender, address holder)
        internal
    {
        _add(token, adapter, lender);
        uint256 max = agg.available(token);
        console.log(name, "can lend", max);
        assertGt(max, 0, string.concat(name, ": nothing to lend"));

        uint256 held = holder == address(0) ? 0 : IERC20Min(token).balanceOf(holder);
        uint256 odd = max > 1_000_003 ? 1_000_003 : max / 2 + 1;
        uint256 fees = _loan(token, odd);
        fees += _loan(token, max);
        fees += _loan(token, 1);
        if (holder != address(0)) {
            assertGe(IERC20Min(token).balanceOf(holder), held, string.concat(name, ": lender ended with less"));
            assertLe(IERC20Min(token).balanceOf(holder), held + fees, string.concat(name, ": lender got too much"));
        }

        vm.prank(owner);
        agg.removeSource(token, lender);
    }

    function _aToken(address pool, address token) internal view returns (address a) {
        (, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("getReserveData(address)", token));
        assembly {
            a := mload(add(ret, 288))
        }
    }

    /// Every lender above, registered for every token it holds.
    function _addAll() internal {
        _add(USDC, v2, UNI2_USDC_WETH);
        _add(USDC, v2, SUSHI_USDC_WETH);
        _add(USDC, v3, UNI3_USDC_WETH_005);
        _add(USDC, v3, UNI3_USDC_WETH_030);
        _add(USDC, v3, UNI3_USDC_USDT_001);
        _add(USDC, v3, UNI3_DAI_USDC_001);
        _add(USDC, v3, CAKE3_USDC_WETH_005);
        _add(USDC, v4, UNI4_MANAGER);
        _add(USDC, bal2, BALANCER_V2);
        _add(USDC, bal3, BALANCER_V3);
        _add(USDC, aave, AAVE_V3);
        _add(USDC, morpho, MORPHO);

        _add(WETH, v2, UNI2_USDC_WETH);
        _add(WETH, v2, UNI2_WETH_USDT);
        _add(WETH, v2, UNI2_DAI_WETH);
        _add(WETH, v2, SUSHI_USDC_WETH);
        _add(WETH, v2, SUSHI_WETH_USDT);
        _add(WETH, v3, UNI3_USDC_WETH_005);
        _add(WETH, v3, UNI3_USDC_WETH_030);
        _add(WETH, v3, UNI3_WETH_USDT_005);
        _add(WETH, v3, UNI3_WETH_USDT_030);
        _add(WETH, v3, CAKE3_USDC_WETH_005);
        _add(WETH, v4, UNI4_MANAGER);
        _add(WETH, bal2, BALANCER_V2);
        _add(WETH, bal3, BALANCER_V3);
        _add(WETH, aave, AAVE_V3);
        _add(WETH, aave, SPARK);
        _add(WETH, morpho, MORPHO);

        _add(USDT, v2, UNI2_WETH_USDT);
        _add(USDT, v2, SUSHI_WETH_USDT);
        _add(USDT, v3, UNI3_WETH_USDT_005);
        _add(USDT, v3, UNI3_WETH_USDT_030);
        _add(USDT, v3, UNI3_USDC_USDT_001);
        _add(USDT, v4, UNI4_MANAGER);
        _add(USDT, bal2, BALANCER_V2);
        _add(USDT, aave, AAVE_V3);
        _add(USDT, morpho, MORPHO);

        _add(DAI, v2, UNI2_DAI_WETH);
        _add(DAI, v3, UNI3_DAI_USDC_001);
        _add(DAI, bal2, BALANCER_V2);
        _add(DAI, aave, AAVE_V3);
        _add(DAI, aave, SPARK);
        _add(DAI, morpho, MORPHO);
        _add(DAI, erc3156, MAKER_FLASH);

        _addNativeLenders();
    }

    /// The lenders that hold native ETH itself: borrowed as it is, not unwrapped.
    function _addNativeLenders() internal {
        _add(NATIVE, v4, UNI4_MANAGER);
        _add(NATIVE, bancor, BANCOR_NETWORK);
    }
}
