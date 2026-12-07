// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BancorV3Adapter} from "../../src/adapters/BancorV3Adapter.sol";
import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";
import {ForkHarness, ProbeStrategy, IERC20Bal} from "./ForkHarness.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

// ---- Balancer V3 --------------------------------------------------------------

interface IBalancerV3Vault {
    struct VaultSwapParams {
        uint8 kind; // 0 = exact in
        address pool;
        address tokenIn;
        address tokenOut;
        uint256 amountGivenRaw;
        uint256 limitRaw;
        bytes userData;
    }

    function swap(VaultSwapParams memory params) external returns (uint256 calculated, uint256 amountIn, uint256 amountOut);
    function settle(address token, uint256 amountHint) external returns (uint256 credit);
    function sendTo(address token, address to, uint256 amount) external;
}

interface IBalancerV3Router {
    function swapSingleTokenExactIn(
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 exactAmountIn,
        uint256 minAmountOut,
        uint256 deadline,
        bool wethIsEth,
        bytes calldata userData
    ) external payable returns (uint256 amountOut);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// Sells the whole loan on a Balancer V3 pool and buys it back: by calling the
/// Vault itself, or through Balancer's own Router.
contract BalancerV3Trader is OneLoanStrategy {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public immutable aggregator;
    address public immutable vault;

    constructor(address aggregator_, address vault_) {
        aggregator = aggregator_;
        vault = vault_;
    }

    function _execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        internal
        override
    {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        (address pool, address other, address router) = abi.decode(data, (address, address, address));
        if (router == address(0)) {
            uint256 got = _swap(pool, token, other, amount);
            _swap(pool, other, token, got);
        } else {
            _allow(token, router);
            _allow(other, router);
            uint256 got = IBalancerV3Router(router).swapSingleTokenExactIn(
                pool, token, other, amount, 0, type(uint256).max, false, ""
            );
            IBalancerV3Router(router).swapSingleTokenExactIn(pool, other, token, got, 0, type(uint256).max, false, "");
        }
        _send(token, msg.sender, amount + fee);
    }

    function go(address token, uint256 amount, address pool, address other, address router, address[] calldata skip)
        external
    {
        FlashAggregator(payable(aggregator)).borrowWith1(
            token, amount, address(this), abi.encode(pool, other, router), type(uint256).max, skip
        );
    }

    /// One swap on the open Vault, settled in full: pay in, take out.
    function _swap(address pool, address tokenIn, address tokenOut, uint256 amountIn) private returns (uint256 out) {
        (,, out) = IBalancerV3Vault(vault).swap(
            IBalancerV3Vault.VaultSwapParams(0, pool, tokenIn, tokenOut, amountIn, 0, "")
        );
        _send(tokenIn, vault, amountIn);
        IBalancerV3Vault(vault).settle(tokenIn, amountIn);
        IBalancerV3Vault(vault).sendTo(tokenOut, address(this), out);
    }

    function _allow(address token, address router) private {
        (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, PERMIT2, type(uint256).max));
        require(ok, "approve failed");
        IPermit2(PERMIT2).approve(token, router, type(uint160).max, type(uint48).max);
    }

    function _send(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer failed");
    }
}

// ---- PancakeSwap Infinity -------------------------------------------------------

struct InfinityPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

struct InfinitySwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IInfinityCLPoolManager {
    function swap(InfinityPoolKey memory key, InfinitySwapParams memory params, bytes calldata hookData)
        external
        returns (int256 delta);
}

interface IInfinityVaultFull {
    function lock(bytes calldata data) external returns (bytes memory);
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256);
}

/// Sells a token for the native coin on a PancakeSwap Infinity pool and buys
/// it back, settling each swap in full with the Vault. The pool is native
/// (currency0) / token.
abstract contract InfinityRoundTrip {
    uint160 private constant MIN_PRICE = 4295128739 + 1;
    uint160 private constant MAX_PRICE = 1461446703485210103287273052203988822378723970342 - 1;

    receive() external payable {}

    function _roundTrip(address vault, InfinityPoolKey memory key, uint256 amountIn) internal returns (uint256 back) {
        address token = key.currency1;
        IInfinityCLPoolManager pools = IInfinityCLPoolManager(key.poolManager);
        uint256 nativeBefore = address(this).balance;

        int256 delta = pools.swap(key, InfinitySwapParams(false, -int256(amountIn), MAX_PRICE), "");
        uint256 native = uint256(uint128(int128(delta >> 128)));
        require(native > 0 && int128(delta) == -int256(amountIn), "infinity: first swap");
        IInfinityVaultFull(vault).take(address(0), address(this), native);
        IInfinityVaultFull(vault).sync(token);
        _transfer(token, vault, amountIn);
        IInfinityVaultFull(vault).settle();

        delta = pools.swap(key, InfinitySwapParams(true, -int256(native), MIN_PRICE), "");
        back = uint256(uint128(int128(delta)));
        require(back > 0, "infinity: second swap");
        IInfinityVaultFull(vault).sync(address(0));
        IInfinityVaultFull(vault).settle{value: native}();
        IInfinityVaultFull(vault).take(token, address(this), back);
        require(address(this).balance == nativeBefore, "infinity: native coin left over");
    }

    function _transfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer failed");
    }
}

/// What every PancakeSwap Infinity router does: lock the Vault itself, then trade.
contract InfinityMiniRouter is InfinityRoundTrip {
    address public immutable vault;

    constructor(address vault_) {
        vault = vault_;
    }

    function roundTrip(InfinityPoolKey calldata key, uint256 amountIn) external {
        IInfinityVaultFull(vault).lock(abi.encode(msg.sender, key, amountIn));
    }

    function lockAcquired(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == vault, "not the vault");
        (address payer, InfinityPoolKey memory key, uint256 amountIn) =
            abi.decode(data, (address, InfinityPoolKey, uint256));
        (bool ok, bytes memory ret) =
            key.currency1.call(abi.encodeWithSelector(0x23b872dd, payer, address(this), amountIn));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "pull failed");
        _transfer(key.currency1, payer, _roundTrip(vault, key, amountIn));
        return "";
    }
}

contract InfinityTrader is OneLoanStrategy, InfinityRoundTrip {
    address public immutable aggregator;
    address public immutable vault;

    constructor(address aggregator_, address vault_) {
        aggregator = aggregator_;
        vault = vault_;
    }

    function _execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        internal
        override
    {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        (InfinityPoolKey memory key, address router) = abi.decode(data, (InfinityPoolKey, address));
        if (router == address(0)) {
            _roundTrip(vault, key, amount);
        } else {
            (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, router, amount));
            require(ok, "approve failed");
            InfinityMiniRouter(payable(router)).roundTrip(key, amount);
        }
        _transfer(token, msg.sender, amount + fee);
    }

    function go(address token, uint256 amount, InfinityPoolKey calldata key, address router, address[] calldata skip)
        external
    {
        FlashAggregator(payable(aggregator)).borrowWith1(
            token, amount, address(this), abi.encode(key, router), type(uint256).max, skip
        );
    }
}

/// What is locked while each kind of lender has a loan open, and so what a
/// strategy that trades there has to put in `skip`. Every row of the table in
/// the README, against the live contracts.
///
///   npm run test:fork
contract LenderLocksForkTest is ForkHarness {
    ProbeStrategy internal probe;

    function _start(string memory envVar) internal returns (bool) {
        if (!_fork(envVar)) return false;
        probe = new ProbeStrategy();
        return true;
    }

    /// One loan, during which the strategy makes `call` on `target`.
    function _during(address token, uint256 amount, address[] memory skip, address target, bytes memory call)
        internal
        returns (bool ok, bytes memory result)
    {
        vm.prank(alice);
        agg.borrowWith1(token, amount, address(probe), abi.encode(target, call), type(uint256).max, skip);
        return (probe.ok(), probe.result());
    }

    function _none() internal pure returns (address[] memory) {}

    function _skip(address lender) internal pure returns (address[] memory skip) {
        skip = new address[](1);
        skip[0] = lender;
    }

    function _err(string memory reason) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", reason);
    }

    function _approve(address token, address spender) internal {
        vm.prank(address(probe));
        (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, type(uint256).max));
        require(ok, "approve failed");
    }

    function _lender(address token, uint256 amount, address[] memory skip) internal view returns (address) {
        (FlashAggregator.Leg[] memory legs,) = agg.planWith1(token, amount, skip);
        return legs[0].lender;
    }

    /// `a` and `b` are two pools of the same DEX. While `a` lends, a trade on
    /// `a` is refused with `locked`; a trade on `b` gets as far as `open`, the
    /// pool's ordinary complaint about the trade itself. With `a` skipped, `b`
    /// lends and `a` is open too.
    function _assertOnlyTheLenderIsLocked(
        address token,
        uint256 amount,
        address adapter,
        address a,
        address b,
        bytes memory trade,
        bytes memory locked,
        bytes memory open
    ) internal {
        _token(token, false);
        _fund(token, address(probe), amount / 10);
        _add(token, adapter, a, 0);

        (, bytes memory answer) = _during(token, amount, _none(), a, trade);
        assertEq(answer, locked, "the pool that lends refuses a trade during its own loan");
        (, answer) = _during(token, amount, _none(), b, trade);
        assertEq(answer, open, "another pool of the same DEX is not locked");

        _add(token, adapter, b, 0);
        assertEq(_lender(token, amount, _skip(a)), b, "with the pool skipped, the other one lends");
        (, answer) = _during(token, amount, _skip(a), a, trade);
        assertEq(answer, open, "a skipped pool is free to trade on");
        _assertNothingLeftBehind(token);
    }

    // =========================================================================
    // One pool per address: only the pool that lends is locked
    // =========================================================================

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address internal constant LINK = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address internal constant BNT = 0x1F573D6Fb3F13d689FF844B4cE37794d79a7FF1C;
    address internal constant UNI3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant UNI3_USDC_WETH_030 = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;

    /// A swap on a Uniswap V3 style pool with a price limit the pool must
    /// refuse: "LOK" if the pool is locked, "SPL" (bad price limit) if not.
    function _v3Swap() internal view returns (bytes memory) {
        return abi.encodeWithSignature(
            "swap(address,bool,int256,uint160,bytes)", address(probe), true, int256(1), uint160(0), ""
        );
    }

    function test_fork_ethereum_uniswapV3_locksOnlyThePoolThatLends() public {
        if (!_start("ETH_RPC_URL")) return;
        _assertOnlyTheLenderIsLocked(
            USDC, 10_000e6, v3, UNI3_USDC_WETH_005, UNI3_USDC_WETH_030, _v3Swap(), _err("LOK"), _err("SPL")
        );
    }

    function test_fork_polygon_algebra_locksOnlyThePoolThatLends() public {
        if (!_start("POLYGON_RPC_URL")) return;
        address usdc = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174; // USDC.e
        address factory = 0x411b0fAcC3489691f28ad58c47006AF5E3Ab3A28; // QuickSwap V3
        address wpol = 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270;
        address weth = 0x7ceB23fD6bC0adD59E62ac25578270cFf1b9f619;
        address a = _pool(factory, abi.encodeWithSignature("poolByPair(address,address)", wpol, usdc));
        address b = _pool(factory, abi.encodeWithSignature("poolByPair(address,address)", weth, usdc));
        _assertOnlyTheLenderIsLocked(usdc, 1_000e6, algebra, a, b, _v3Swap(), _err("LOK"), _err("SPL"));
    }

    function test_fork_base_aerodrome_locksOnlyThePoolThatLends() public {
        if (!_start("BASE_RPC_URL")) return;
        address usdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
        address factory = 0x420DD381b31aEf6683db6B902084cB0FFECe40Da;
        address weth = 0x4200000000000000000000000000000000000006;
        address usdbc = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
        address a = _pool(factory, abi.encodeWithSignature("getPool(address,address,bool)", weth, usdc, false));
        address b = _pool(factory, abi.encodeWithSignature("getPool(address,address,bool)", usdc, usdbc, true));
        // A swap that asks for nothing: refused for that reason unless the pool is locked.
        bytes memory swap = abi.encodeWithSignature("swap(uint256,uint256,address,bytes)", 0, 0, address(probe), "");
        _assertOnlyTheLenderIsLocked(
            usdc,
            1_000e6,
            _solidly(factory),
            a,
            b,
            swap,
            _err("ReentrancyGuard: reentrant call"),
            abi.encodeWithSignature("InsufficientOutputAmount()")
        );
    }

    address internal constant EULER_USDC_VAULT = 0x797DD80692c3b2dAdabCe8e30C07fDE5307D48a9;
    address internal constant EULER_USDC_VAULT_2 = 0xB93d4928f39fBcd6C89a7DFbF0A867E6344561bE;

    /// Euler V2: each vault has its own lock. A deposit into the vault that
    /// lends is refused; a deposit into another vault goes through.
    function test_fork_ethereum_eulerV2_locksOnlyTheVaultThatLends() public {
        if (!_start("ETH_RPC_URL")) return;
        _token(USDC, false);
        _fund(USDC, address(probe), 1_000e6);
        _approve(USDC, EULER_USDC_VAULT);
        _approve(USDC, EULER_USDC_VAULT_2);
        bytes memory deposit = abi.encodeWithSignature("deposit(uint256,address)", 1e6, address(probe));
        uint256 amount = 1_000e6;

        _add(USDC, euler, EULER_USDC_VAULT, 0);
        (bool ok, bytes memory answer) = _during(USDC, amount, _none(), EULER_USDC_VAULT, deposit);
        assertFalse(ok);
        assertEq(answer, abi.encodeWithSignature("E_Reentrancy()"), "the vault that lends is locked");

        (ok,) = _during(USDC, amount, _none(), EULER_USDC_VAULT_2, deposit);
        assertTrue(ok, "another Euler vault is not locked");
        assertGt(IERC20Bal(EULER_USDC_VAULT_2).balanceOf(address(probe)), 0, "the deposit was real");

        _add(USDC, euler, EULER_USDC_VAULT_2, 0);
        assertEq(_lender(USDC, amount, _skip(EULER_USDC_VAULT)), EULER_USDC_VAULT_2);
        (ok,) = _during(USDC, amount, _skip(EULER_USDC_VAULT), EULER_USDC_VAULT, deposit);
        assertTrue(ok, "a skipped vault takes the deposit");
        assertGt(IERC20Bal(EULER_USDC_VAULT).balanceOf(address(probe)), 0, "the deposit was real");
        _assertNothingLeftBehind(USDC);
    }

    // =========================================================================
    // Every pool at one address, one lock for all of them
    // =========================================================================

    address internal constant BANCOR_NETWORK = 0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB;
    address internal constant BANCOR_VAULT = 0x649765821D9f64198c905eC0B2B037a4a52Bc373;
    address internal constant BANCOR_SETTINGS = 0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F;
    address internal constant AAVE_V3 = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

    /// Bancor V3: while the network lends, it refuses trades, deposits and
    /// further loans in every token. Skipped, it trades as usual.
    function test_fork_ethereum_bancorV3_locksTheWholeNetwork() public {
        if (!_start("ETH_RPC_URL")) return;
        vm.prank(makeAddr("flashaggregator fork deployer"));
        address bancor = address(new BancorV3Adapter(address(agg), BANCOR_NETWORK, BANCOR_VAULT, BANCOR_SETTINGS));
        adapters.push(bancor);
        _token(LINK, false);
        _fund(LINK, address(probe), 100e18);
        _approve(LINK, BANCOR_NETWORK);
        uint256 amount = 10e18;

        bytes memory trade = abi.encodeWithSignature(
            "tradeBySourceAmount(address,address,uint256,uint256,uint256,address)",
            LINK, BNT, 1e18, 1, type(uint256).max, address(probe)
        );
        bytes memory deposit = abi.encodeWithSignature("deposit(address,uint256)", LINK, 1e18);
        bytes memory loan = abi.encodeWithSignature("flashLoan(address,uint256,address,bytes)", DAI, 1e18, address(probe), "");
        bytes memory locked = _err("ReentrancyGuard: reentrant call");

        _add(LINK, bancor, BANCOR_NETWORK, 0);
        (, bytes memory answer) = _during(LINK, amount, _none(), BANCOR_NETWORK, trade);
        assertEq(answer, locked, "no trading while Bancor lends");
        (, answer) = _during(LINK, amount, _none(), BANCOR_NETWORK, deposit);
        assertEq(answer, locked, "no deposits while Bancor lends");
        (, answer) = _during(LINK, amount, _none(), BANCOR_NETWORK, loan);
        assertEq(answer, locked, "no loan of another token while Bancor lends");

        _add(LINK, aave, AAVE_V3, 0);
        assertEq(_lender(LINK, amount, _skip(BANCOR_NETWORK)), AAVE_V3);
        (bool ok,) = _during(LINK, amount, _skip(BANCOR_NETWORK), BANCOR_NETWORK, trade);
        assertTrue(ok, "skipped: the trade goes through");
        assertGt(IERC20Bal(BNT).balanceOf(address(probe)), 0, "the strategy got its BNT");
        (ok,) = _during(LINK, amount, _skip(BANCOR_NETWORK), BANCOR_NETWORK, deposit);
        assertTrue(ok, "skipped: the deposit goes through");
        _assertNothingLeftBehind(LINK);
    }

    // =========================================================================
    // Every pool at one address, open for the length of the loan
    // =========================================================================

    address internal constant BALANCER_V3 = 0xbA1333333333a1BA1108E8412f11850A5C319bA9;
    address internal constant BALANCER_V3_ROUTER = 0xAE563E3f8219521950555F5962419C8919758Ea2;
    address internal constant BALANCER_V3_OSETH_POOL = 0x57c23c58B1D8C3292c15BEcF07c62C5c52457A42;
    address internal constant OSETH = 0xf1C9acDc66974dFB6dEcB12aA385b9cD01190E38;
    address internal constant WA_ETH_WETH = 0x0bfc9d54Fc184518A81162F8fB99c2eACa081202; // the pool's other token

    function _bv3(bytes memory call) internal view returns (bytes memory ret) {
        bool ok;
        (ok, ret) = BALANCER_V3.staticcall(call);
        require(ok, "balancer v3 view failed");
    }

    function _isPaused(address pool) internal view returns (bool) {
        return abi.decode(_bv3(abi.encodeWithSignature("isPoolPaused(address)", pool)), (bool));
    }

    /// Unpauses a pool the way Balancer's own governance would.
    function _unpause(address pool) internal {
        (address pauseManager,,) =
            abi.decode(_bv3(abi.encodeWithSignature("getPoolRoleAccounts(address)", pool)), (address, address, address));
        address authorizer = abi.decode(_bv3(abi.encodeWithSignature("getAuthorizer()")), (address));
        vm.mockCall(authorizer, abi.encodeWithSignature("canPerform(bytes32,address,address)"), abi.encode(true));
        vm.prank(pauseManager == address(0) ? owner : pauseManager);
        (bool ok,) = BALANCER_V3.call(abi.encodeWithSignature("unpausePool(address)", pool));
        vm.clearMockedCalls();
        require(ok && !_isPaused(pool), "could not unpause");
    }

    /// Balancer V3: the Vault is open while it lends, and unlike Uniswap V4 it
    /// may be opened again. A strategy can trade on its pools by calling the
    /// Vault itself or through Balancer's own Router, with nothing skipped.
    ///
    /// Balancer currently has its V3 pools paused, so nobody can trade on
    /// them, loan or no loan. The test shows that, then unpauses one pool in
    /// the fork the way Balancer's governance would, to have a pool to trade on.
    function test_fork_ethereum_balancerV3_tradesWhileItLends() public {
        if (!_start("ETH_RPC_URL")) return;
        address pool = BALANCER_V3_OSETH_POOL;
        _token(OSETH, false);
        _add(OSETH, bal3, BALANCER_V3, 0);
        BalancerV3Trader trader = new BalancerV3Trader(address(agg), BALANCER_V3);
        _fund(OSETH, address(trader), 1 ether); // to cover the swap fees it loses
        uint256 amount = 5 ether;
        assertEq(_lender(OSETH, amount, _none()), BALANCER_V3);

        if (_isPaused(pool)) {
            console.log("Balancer has this V3 pool paused; unpausing it in the fork");
            vm.expectRevert(abi.encodeWithSignature("PoolPaused(address)", pool));
            trader.go(OSETH, amount, pool, WA_ETH_WETH, address(0), _none());
            _unpause(pool);
        }

        address[2] memory routes = [address(0), BALANCER_V3_ROUTER];
        for (uint256 i; i < routes.length; ++i) {
            uint256 vaultOseth = IERC20Bal(OSETH).balanceOf(BALANCER_V3);
            uint256 vaultOther = IERC20Bal(WA_ETH_WETH).balanceOf(BALANCER_V3);
            uint256 before = IERC20Bal(OSETH).balanceOf(address(trader));

            trader.go(OSETH, amount, pool, WA_ETH_WETH, routes[i], _none());

            uint256 cost = before - IERC20Bal(OSETH).balanceOf(address(trader));
            console.log(i == 0 ? "direct on the Vault, cost (osETH wei)" : "through Balancer's Router, cost (osETH wei)", cost);
            assertGt(cost, 0);
            assertLt(cost, amount / 100, "two swaps on a stable pool, free loan");
            // What the trader lost stayed in the pool; the loan left no trace.
            assertEq(IERC20Bal(OSETH).balanceOf(BALANCER_V3), vaultOseth + cost);
            assertEq(IERC20Bal(WA_ETH_WETH).balanceOf(BALANCER_V3), vaultOther);
            assertEq(IERC20Bal(WA_ETH_WETH).balanceOf(address(trader)), 0);
        }
        _assertNothingLeftBehind(OSETH);
    }

    address internal constant INFINITY_VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4;
    address internal constant INFINITY_CL_POOLS = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant PANCAKE_V3_USDT_WBNB = 0x172fcD41E0913e95784454622d1c3724f546f849;

    // BNB / USDT on PancakeSwap Infinity: fee 0.0067%, tick spacing 1, no hooks.
    function _infinityBnbUsdt() internal pure returns (InfinityPoolKey memory) {
        return InfinityPoolKey(address(0), BSC_USDT, address(0), INFINITY_CL_POOLS, 67, bytes32(uint256(1) << 16));
    }

    /// PancakeSwap Infinity: a strategy that calls the pool manager itself can
    /// trade while the Vault lends, with nothing skipped.
    function test_fork_bsc_pancakeInfinity_tradesWhileItLends() public {
        if (!_start("BSC_RPC_URL")) return;
        _token(BSC_USDT, false);
        _add(BSC_USDT, infinity, INFINITY_VAULT, 0);
        InfinityTrader trader = new InfinityTrader(address(agg), INFINITY_VAULT);
        _fund(BSC_USDT, address(trader), 100 ether);
        uint256 amount = 1_000 ether;
        assertEq(_lender(BSC_USDT, amount, _none()), INFINITY_VAULT);

        uint256 vaultUsdt = IERC20Bal(BSC_USDT).balanceOf(INFINITY_VAULT);
        uint256 vaultBnb = INFINITY_VAULT.balance;
        uint256 before = IERC20Bal(BSC_USDT).balanceOf(address(trader));
        uint256 traderBnb = address(trader).balance;

        trader.go(BSC_USDT, amount, _infinityBnbUsdt(), address(0), _none());

        uint256 cost = before - IERC20Bal(BSC_USDT).balanceOf(address(trader));
        console.log("Infinity round trip on 1,000 USDT while borrowing from Infinity, cost (18 decimals)", cost);
        assertGt(cost, 0);
        assertLt(cost, amount / 100, "two 0.0067% swaps, free loan");
        assertEq(IERC20Bal(BSC_USDT).balanceOf(INFINITY_VAULT), vaultUsdt + cost);
        assertEq(INFINITY_VAULT.balance, vaultBnb);
        assertEq(address(trader).balance, traderBnb);
        _assertNothingLeftBehind(BSC_USDT);
    }

    /// A router locks the Vault itself, and the Vault takes one locker at a
    /// time. A strategy that trades through a router has to skip the Vault.
    function test_fork_bsc_pancakeInfinity_routerNeedsTheVaultSkipped() public {
        if (!_start("BSC_RPC_URL")) return;
        _token(BSC_USDT, false);
        _add(BSC_USDT, infinity, INFINITY_VAULT, 0);
        _add(BSC_USDT, v3, PANCAKE_V3_USDT_WBNB, 0);
        InfinityTrader trader = new InfinityTrader(address(agg), INFINITY_VAULT);
        InfinityMiniRouter router = new InfinityMiniRouter(INFINITY_VAULT);
        _fund(BSC_USDT, address(trader), 100 ether);
        uint256 amount = 1_000 ether;

        assertEq(_lender(BSC_USDT, amount, _none()), INFINITY_VAULT, "free: the Vault lends unless told otherwise");
        vm.expectRevert(abi.encodeWithSignature("LockerAlreadySet(address)", infinity));
        trader.go(BSC_USDT, amount, _infinityBnbUsdt(), address(router), _none());

        address[] memory skip = _skip(INFINITY_VAULT);
        assertEq(_lender(BSC_USDT, amount, skip), PANCAKE_V3_USDT_WBNB);
        uint256 fee = agg.quoteWith1(BSC_USDT, amount, skip) - amount;
        uint256 before = IERC20Bal(BSC_USDT).balanceOf(address(trader));
        uint256 routerUsdt = IERC20Bal(BSC_USDT).balanceOf(address(router));
        uint256 routerBnb = address(router).balance;

        trader.go(BSC_USDT, amount, _infinityBnbUsdt(), address(router), skip);

        uint256 cost = before - IERC20Bal(BSC_USDT).balanceOf(address(trader));
        console.log("Infinity round trip through a router, loan from PancakeSwap V3, cost (18 decimals)", cost);
        assertGt(cost, fee, "the loan fee plus what the swaps lost");
        assertLt(cost, fee + amount / 100);
        assertEq(IERC20Bal(BSC_USDT).balanceOf(address(router)), routerUsdt, "the router kept nothing");
        assertEq(address(router).balance, routerBnb, "the router kept nothing");
        _assertNothingLeftBehind(BSC_USDT);
    }

    // =========================================================================
    // Lenders that lock nothing a strategy could want
    // =========================================================================

    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant MAKER_FLASH = 0x60744434d6339a6B27d73d9Eda62b6F66a0a04FA;

    /// Aave and Morpho have no lock: the strategy supplies to Aave during an
    /// Aave loan, and takes a second Morpho loan inside a Morpho loan.
    function test_fork_ethereum_aaveAndMorphoLockNothing() public {
        if (!_start("ETH_RPC_URL")) return;
        _token(USDC, false);
        _fund(USDC, address(probe), 1_000e6);
        _approve(USDC, AAVE_V3);
        _approve(USDC, MORPHO);
        address aUsdc = _aToken(AAVE_V3, USDC);

        _add(USDC, aave, AAVE_V3, 0);
        (bool ok,) = _during(
            USDC,
            10_000e6,
            _none(),
            AAVE_V3,
            abi.encodeWithSignature("supply(address,uint256,address,uint16)", USDC, 100e6, address(probe), 0)
        );
        assertTrue(ok, "Aave takes a deposit during its own loan");
        assertApproxEqAbs(IERC20Bal(aUsdc).balanceOf(address(probe)), 100e6, 2, "the deposit was real");
        vm.prank(owner);
        agg.removeSource(USDC, AAVE_V3);

        _add(USDC, morpho, MORPHO, 0);
        uint256 held = IERC20Bal(USDC).balanceOf(MORPHO);
        (ok,) = _during(
            USDC, 10_000e6, _none(), MORPHO, abi.encodeWithSignature("flashLoan(address,uint256,bytes)", USDC, 100e6, "")
        );
        assertTrue(ok, "Morpho lends again inside its own loan");
        assertEq(IERC20Bal(USDC).balanceOf(MORPHO), held);
    }

    address internal constant MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;

    /// Lista's Moolah, the Morpho fork on BNB Chain, has no lock either.
    function test_fork_bsc_moolahLocksNothing() public {
        if (!_start("BSC_RPC_URL")) return;
        _token(BSC_USDT, false);
        _approve(BSC_USDT, MOOLAH);
        _add(BSC_USDT, morpho, MOOLAH, 0);
        uint256 held = IERC20Bal(BSC_USDT).balanceOf(MOOLAH);
        (bool ok,) = _during(
            BSC_USDT,
            10_000 ether,
            _none(),
            MOOLAH,
            abi.encodeWithSignature("flashLoan(address,uint256,bytes)", BSC_USDT, 100 ether, "")
        );
        assertTrue(ok, "Moolah lends again inside its own loan");
        assertEq(IERC20Bal(BSC_USDT).balanceOf(MOOLAH), held);
    }

    /// Maker's flash mint refuses a second loan inside its own, and that is
    /// all it locks: it has no pools to trade on.
    function test_fork_ethereum_makerFlashLocksOnlyItsOwnLoans() public {
        if (!_start("ETH_RPC_URL")) return;
        _token(DAI, false);
        _approve(DAI, MAKER_FLASH);
        _add(DAI, erc3156, MAKER_FLASH, 0);
        (bool ok, bytes memory answer) = _during(
            DAI,
            10_000e18,
            _none(),
            MAKER_FLASH,
            abi.encodeWithSignature("flashLoan(address,address,uint256,bytes)", address(probe), DAI, 100e18, "")
        );
        assertFalse(ok);
        assertEq(answer, _err("DssFlash/reentrancy-guard"));
    }
}
