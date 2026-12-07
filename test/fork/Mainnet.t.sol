// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";
import {MainnetBase, IERC20Min} from "./MainnetBase.sol";

interface IPair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
    function swap(uint256, uint256, address, bytes calldata) external;
}

/// A strategy that really trades: it sells the whole loan on a Uniswap V2
/// style pair and buys it back, then repays. It loses the two swap fees, which
/// it covers from its own pocket.
contract RoundTripStrategy is IFlashStrategy {
    address public immutable aggregator;
    address public immutable pair;
    address public immutable other; // the token on the other side of the pair

    constructor(address aggregator_, address pair_, address other_) {
        aggregator = aggregator_;
        pair = pair_;
        other = other_;
    }

    function execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata)
        external
        payable
    {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        uint256 got = _swap(token, amount);
        _swap(other, got);
        _send(token, msg.sender, amount + fee);
    }

    function go(address token, uint256 amount, uint256 maxFee, address[] calldata skip) external {
        FlashAggregator(payable(aggregator)).borrowWith(token, amount, address(this), "", maxFee, skip);
    }

    function _swap(address tokenIn, uint256 amountIn) private returns (uint256 out) {
        (uint112 r0, uint112 r1,) = IPair(pair).getReserves();
        bool zeroForOne = IPair(pair).token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = zeroForOne ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        out = (amountIn * 997 * rOut) / (rIn * 1000 + amountIn * 997);
        _send(tokenIn, pair, amountIn);
        IPair(pair).swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, address(this), "");
    }

    function _send(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer failed");
    }
}

struct V4PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct V4SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IV4Swap {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(V4PoolKey memory key, V4SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 delta);
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256);
}

/// Sells a token for ETH on a Uniswap V4 pool and buys it back, settling each
/// swap in full with the PoolManager. The pool is ETH (currency0) / token.
abstract contract V4RoundTrip {
    uint160 private constant MIN_PRICE = 4295128739 + 1;
    uint160 private constant MAX_PRICE = 1461446703485210103287273052203988822378723970342 - 1;

    receive() external payable {}

    function _roundTrip(address manager, V4PoolKey memory key, uint256 amountIn) internal returns (uint256 back) {
        address token = key.currency1;
        uint256 ethBefore = address(this).balance;

        // token -> ETH: take the ETH out, pay the token in
        int256 delta = IV4Swap(manager).swap(key, V4SwapParams(false, -int256(amountIn), MAX_PRICE), "");
        uint256 eth = uint256(uint128(int128(delta >> 128)));
        require(eth > 0 && int128(delta) == -int256(amountIn), "v4: first swap");
        IV4Swap(manager).take(address(0), address(this), eth);
        IV4Swap(manager).sync(token);
        _transfer(token, manager, amountIn);
        IV4Swap(manager).settle();

        // ETH -> token: pay the ETH in, take the token out
        delta = IV4Swap(manager).swap(key, V4SwapParams(true, -int256(eth), MIN_PRICE), "");
        back = uint256(uint128(int128(delta)));
        require(back > 0, "v4: second swap");
        IV4Swap(manager).sync(address(0));
        IV4Swap(manager).settle{value: eth}();
        IV4Swap(manager).take(token, address(this), back);
        require(address(this).balance == ethBefore, "v4: ETH left over");
    }

    function _transfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transfer failed");
    }
}

/// What every Uniswap V4 router does: open the PoolManager itself, then trade.
contract V4MiniRouter is V4RoundTrip {
    address public immutable manager;

    constructor(address manager_) {
        manager = manager_;
    }

    /// Takes `amountIn` of the pool's token from the caller (needs an approval)
    /// and sends back what the round trip returns.
    function roundTrip(V4PoolKey calldata key, uint256 amountIn) external {
        IV4Swap(manager).unlock(abi.encode(msg.sender, key, amountIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == manager, "not the manager");
        (address payer, V4PoolKey memory key, uint256 amountIn) = abi.decode(data, (address, V4PoolKey, uint256));
        (bool ok, bytes memory ret) =
            key.currency1.call(abi.encodeWithSelector(0x23b872dd, payer, address(this), amountIn));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "pull failed");
        _transfer(key.currency1, payer, _roundTrip(manager, key, amountIn));
        return "";
    }
}

/// A strategy that trades the whole loan on a Uniswap V4 pool and back: either
/// by calling the PoolManager itself, or through a router.
contract V4Trader is IFlashStrategy, V4RoundTrip {
    address public immutable aggregator;
    address public immutable manager;

    constructor(address aggregator_, address manager_) {
        aggregator = aggregator_;
        manager = manager_;
    }

    function execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        payable
    {
        require(msg.sender == aggregator && initiator == address(this), "not my loan");
        (V4PoolKey memory key, address router) = abi.decode(data, (V4PoolKey, address));
        if (router == address(0)) {
            _roundTrip(manager, key, amount);
        } else {
            (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, router, amount));
            require(ok, "approve failed");
            V4MiniRouter(payable(router)).roundTrip(key, amount);
        }
        _transfer(token, msg.sender, amount + fee);
    }

    function go(address token, uint256 amount, V4PoolKey calldata key, address router, address[] calldata skip)
        external
    {
        FlashAggregator(payable(aggregator)).borrowWith(
            token, amount, address(this), abi.encode(key, router), type(uint256).max, skip
        );
    }
}

interface IBalancerV2Swap {
    struct SingleSwap {
        bytes32 poolId;
        uint8 kind;
        address assetIn;
        address assetOut;
        uint256 amount;
        bytes userData;
    }

    struct FundManagement {
        address sender;
        bool fromInternalBalance;
        address recipient;
        bool toInternalBalance;
    }

    function swap(SingleSwap memory singleSwap, FundManagement memory funds, uint256 limit, uint256 deadline)
        external
        payable
        returns (uint256);
}

/// A strategy that makes one call during its loan and keeps the answer.
contract ProbeStrategy is IFlashStrategy {
    bool public ok;
    bytes public result;

    function execute(address, address token, uint256 amount, uint256 fee, bytes calldata data) external payable {
        (address target, bytes memory call) = abi.decode(data, (address, bytes));
        (ok, result) = target.call(call);
        (bool sent,) = token.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, amount + fee));
        require(sent, "repay failed");
    }
}

/// The aggregator against Ethereum mainnet as it is right now: the real pools,
/// vaults and tokens, with their real balances, fees and quirks.
///
///   FOUNDRY_PROFILE=latest ETH_RPC_URL=<rpc> forge test --match-path "test/fork/*"
///   (npm run test:fork uses a public RPC)
///
/// FORK_BLOCK=<number> pins the block (needs an archive RPC for old blocks).
/// Without ETH_RPC_URL every test here is skipped.
contract MainnetForkTest is MainnetBase {
    // =========================================================================
    // Each protocol on its own
    // =========================================================================

    function test_fork_uniswapV2() public onFork {
        _exercise("UniV2 USDC/WETH: USDC", USDC, v2, UNI2_USDC_WETH, UNI2_USDC_WETH);
        _exercise("UniV2 USDC/WETH: WETH", WETH, v2, UNI2_USDC_WETH, UNI2_USDC_WETH);
        _exercise("UniV2 WETH/USDT: USDT", USDT, v2, UNI2_WETH_USDT, UNI2_WETH_USDT);
        _exercise("UniV2 DAI/WETH: DAI", DAI, v2, UNI2_DAI_WETH, UNI2_DAI_WETH);
    }

    function test_fork_sushiswap() public onFork {
        _exercise("Sushi USDC/WETH: USDC", USDC, v2, SUSHI_USDC_WETH, SUSHI_USDC_WETH);
        _exercise("Sushi USDC/WETH: WETH", WETH, v2, SUSHI_USDC_WETH, SUSHI_USDC_WETH);
        _exercise("Sushi WETH/USDT: USDT", USDT, v2, SUSHI_WETH_USDT, SUSHI_WETH_USDT);
    }

    function test_fork_uniswapV3() public onFork {
        _exercise("UniV3 USDC/WETH 0.05%: USDC", USDC, v3, UNI3_USDC_WETH_005, UNI3_USDC_WETH_005);
        _exercise("UniV3 USDC/WETH 0.05%: WETH", WETH, v3, UNI3_USDC_WETH_005, UNI3_USDC_WETH_005);
        _exercise("UniV3 USDC/WETH 0.30%: WETH", WETH, v3, UNI3_USDC_WETH_030, UNI3_USDC_WETH_030);
        _exercise("UniV3 WETH/USDT 0.05%: USDT", USDT, v3, UNI3_WETH_USDT_005, UNI3_WETH_USDT_005);
        _exercise("UniV3 USDC/USDT 0.01%: USDT", USDT, v3, UNI3_USDC_USDT_001, UNI3_USDC_USDT_001);
        _exercise("UniV3 DAI/USDC 0.01%: DAI", DAI, v3, UNI3_DAI_USDC_001, UNI3_DAI_USDC_001);
    }

    /// A real fork that renamed the callback to pancakeV3FlashCallback.
    function test_fork_pancakeV3() public onFork {
        _exercise("PancakeV3 USDC/WETH 0.05%: USDC", USDC, v3, CAKE3_USDC_WETH_005, CAKE3_USDC_WETH_005);
        _exercise("PancakeV3 USDC/WETH 0.05%: WETH", WETH, v3, CAKE3_USDC_WETH_005, CAKE3_USDC_WETH_005);
    }

    function test_fork_uniswapV4() public onFork {
        _exercise("UniV4: USDC", USDC, v4, UNI4_MANAGER, UNI4_MANAGER);
        _exercise("UniV4: USDT", USDT, v4, UNI4_MANAGER, UNI4_MANAGER);
        _exercise("UniV4: WETH", WETH, v4, UNI4_MANAGER, UNI4_MANAGER);
    }

    function test_fork_balancerV2() public onFork {
        _exercise("BalancerV2: WETH", WETH, bal2, BALANCER_V2, BALANCER_V2);
        _exercise("BalancerV2: USDC", USDC, bal2, BALANCER_V2, BALANCER_V2);
        _exercise("BalancerV2: USDT", USDT, bal2, BALANCER_V2, BALANCER_V2);
        _exercise("BalancerV2: DAI", DAI, bal2, BALANCER_V2, BALANCER_V2);
    }

    function test_fork_balancerV3() public onFork {
        _exercise("BalancerV3: WETH", WETH, bal3, BALANCER_V3, BALANCER_V3);
        _exercise("BalancerV3: USDC", USDC, bal3, BALANCER_V3, BALANCER_V3);
        _exercise("BalancerV3: USDT", USDT, bal3, BALANCER_V3, BALANCER_V3);
    }

    function test_fork_aaveV3() public onFork {
        _exercise("AaveV3: WETH", WETH, aave, AAVE_V3, _aToken(AAVE_V3, WETH));
        _exercise("AaveV3: USDC", USDC, aave, AAVE_V3, _aToken(AAVE_V3, USDC));
        _exercise("AaveV3: USDT", USDT, aave, AAVE_V3, _aToken(AAVE_V3, USDT));
        _exercise("AaveV3: DAI", DAI, aave, AAVE_V3, _aToken(AAVE_V3, DAI));
    }

    /// Spark is an Aave V3 fork.
    function test_fork_spark() public onFork {
        _exercise("Spark: WETH", WETH, aave, SPARK, _aToken(SPARK, WETH));
        _exercise("Spark: DAI", DAI, aave, SPARK, _aToken(SPARK, DAI));
    }

    function test_fork_morpho() public onFork {
        _exercise("Morpho: WETH", WETH, morpho, MORPHO, MORPHO);
        _exercise("Morpho: USDC", USDC, morpho, MORPHO, MORPHO);
        _exercise("Morpho: USDT", USDT, morpho, MORPHO, MORPHO);
        _exercise("Morpho: DAI", DAI, morpho, MORPHO, MORPHO);
    }

    /// MakerDAO's DAI flash mint, an ERC-3156 lender.
    function test_fork_makerFlashMint() public onFork {
        _exercise("Maker flash mint: DAI", DAI, erc3156, MAKER_FLASH, address(0));
    }

    // =========================================================================
    // Everything together
    // =========================================================================

    function _wholeBook(address token) internal {
        uint256 max = agg.available(token);
        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan(token, max);
        console.log("legs", legs.length, "amount", max);
        console.log("total fee", totalFee);
        for (uint256 i = 1; i < legs.length; ++i) {
            assertFalse(legs[i].lender == legs[i - 1].lender, "lender used twice");
        }
        uint256 g = gasleft();
        _loan(token, max);
        console.log("gas", g - gasleft());
    }

    /// Every registered USDC lender on mainnet, emptied in one transaction.
    function test_fork_wholeBook_USDC() public onFork {
        _addAll();
        _wholeBook(USDC);
    }

    function test_fork_wholeBook_WETH() public onFork {
        _addAll();
        _wholeBook(WETH);
    }

    function test_fork_wholeBook_USDT() public onFork {
        _addAll();
        _wholeBook(USDT);
    }

    function test_fork_wholeBook_DAI() public onFork {
        _addAll();
        _wholeBook(DAI);
    }

    /// Native mode: every WETH lender, unwrapped into real ETH and wrapped back.
    function test_fork_wholeBook_nativeETH() public onFork {
        _addAll();
        assertEq(agg.available(address(0)), agg.available(WETH));
        _wholeBook(address(0));
        assertEq(strat.lastValue(), strat.lastAmount(), "strategy was paid in native ETH");
    }

    /// Typical sizes: the cheapest real sources are free, so these cost nothing.
    function test_fork_typicalLoansAreFree() public onFork {
        _addAll();
        assertEq(_loan(USDC, 1_000_000e6), 0, "1M USDC");
        assertEq(_loan(WETH, 500 ether), 0, "500 WETH");
        assertEq(_loan(address(0), 500 ether), 0, "500 ETH");
        assertEq(_loan(DAI, 1_000_000e18), 0, "1M DAI");
        assertEq(_loan(USDT, 1_000_000e6), 0, "1M USDT");
    }

    function testFuzz_fork_anyAmount(uint256 amount, uint8 which) public onFork {
        _addAll();
        address token = [WETH, USDC, USDT, DAI, address(0)][which % 5];
        amount = bound(amount, 1, agg.available(token));
        _loan(token, amount);
    }

    // =========================================================================
    // A strategy that really trades during the loan
    // =========================================================================

    function test_fork_strategyTradesOnAPoolItSkipped() public onFork {
        _add(USDC, v2, UNI2_USDC_WETH);
        _add(USDC, v2, SUSHI_USDC_WETH);
        RoundTripStrategy trader = new RoundTripStrategy(address(agg), UNI2_USDC_WETH, WETH);
        _fund(USDC, address(trader), 10_000e6); // to cover the swap fees it loses

        uint256 amount = 100_000e6;
        address[] memory none = new address[](0);
        address[] memory skip = new address[](1);
        skip[0] = UNI2_USDC_WETH;

        // Uniswap's pair is the bigger one, so it is the lender, and it is
        // locked when the strategy tries to trade on it.
        (FlashAggregator.Leg[] memory legs,) = agg.plan(USDC, amount);
        assertEq(legs[0].lender, UNI2_USDC_WETH);
        vm.expectRevert(bytes("UniswapV2: LOCKED"));
        trader.go(USDC, amount, type(uint256).max, none);

        // Skipping it borrows from Sushi instead, and the trade goes through.
        (legs,) = agg.planWith(USDC, amount, skip);
        assertEq(legs[0].lender, SUSHI_USDC_WETH);
        uint256 before = IERC20Min(USDC).balanceOf(address(trader));
        trader.go(USDC, amount, type(uint256).max, skip);
        uint256 cost = before - IERC20Min(USDC).balanceOf(address(trader));
        console.log("round trip + loan cost (USDC, 6 decimals)", cost);
        assertGt(cost, 0);
        assertLt(cost, 2_000e6, "two 0.30% swaps and a 0.30% loan on 100k");
    }

    // ETH / USDC 0.05% on Uniswap V4, no hooks.
    function _v4EthUsdc() internal pure returns (V4PoolKey memory) {
        return V4PoolKey(address(0), USDC, 500, 10, address(0));
    }

    /// Uniswap V4 keeps every pool in one contract, and that contract is open
    /// for the whole loan. A strategy that talks to it directly can trade on
    /// any of its pools while borrowing from it: nothing to skip.
    function test_fork_strategyTradesOnUniswapV4WhileBorrowingFromIt() public onFork {
        _add(USDC, v4, UNI4_MANAGER);
        V4Trader trader = new V4Trader(address(agg), UNI4_MANAGER);
        _fund(USDC, address(trader), 5_000e6); // to cover the swap fees it loses

        uint256 amount = 100_000e6;
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan(USDC, amount);
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, UNI4_MANAGER);
        assertEq(fee, 0);

        uint256 managerUsdc = IERC20Min(USDC).balanceOf(UNI4_MANAGER);
        uint256 managerEth = UNI4_MANAGER.balance;
        uint256 before = IERC20Min(USDC).balanceOf(address(trader));
        uint256 traderEth = address(trader).balance; // test addresses can hold dust on mainnet

        trader.go(USDC, amount, _v4EthUsdc(), address(0), new address[](0));

        uint256 cost = before - IERC20Min(USDC).balanceOf(address(trader));
        console.log("V4 round trip on 100k USDC while borrowing from V4, cost (6 decimals)", cost);
        assertGt(cost, 0);
        assertLt(cost, 1_000e6, "two 0.05% swaps on 100k, free loan");
        // What the trader lost stayed in the pool; the loan itself left no trace.
        assertEq(IERC20Min(USDC).balanceOf(UNI4_MANAGER), managerUsdc + cost);
        assertEq(UNI4_MANAGER.balance, managerEth);
        assertEq(address(trader).balance, traderEth, "all the ETH it bought went back in");
        _assertNothingLeftBehind(USDC);
    }

    /// A router opens the PoolManager itself, and it cannot be opened twice.
    /// So a strategy that trades through a router has to skip the PoolManager.
    function test_fork_routerOnUniswapV4NeedsThePoolManagerSkipped() public onFork {
        _add(USDC, v4, UNI4_MANAGER);
        _add(USDC, v2, UNI2_USDC_WETH);
        V4Trader trader = new V4Trader(address(agg), UNI4_MANAGER);
        V4MiniRouter router = new V4MiniRouter(UNI4_MANAGER);
        _fund(USDC, address(trader), 5_000e6);

        uint256 amount = 100_000e6;
        address[] memory skip = new address[](1);
        skip[0] = UNI4_MANAGER;

        // Free and big: the PoolManager is the lender unless told otherwise.
        (FlashAggregator.Leg[] memory legs,) = agg.plan(USDC, amount);
        assertEq(legs[0].lender, UNI4_MANAGER);
        vm.expectRevert(abi.encodeWithSignature("AlreadyUnlocked()"));
        trader.go(USDC, amount, _v4EthUsdc(), address(router), new address[](0));

        // Skipped: the loan comes from the V2 pair and the router trades freely.
        assertEq(agg.availableWith(USDC, skip), agg.available(USDC) - IERC20Min(USDC).balanceOf(UNI4_MANAGER));
        uint256 repay = agg.quoteWith(USDC, amount, skip);
        (legs,) = agg.planWith(USDC, amount, skip);
        assertEq(legs[0].lender, UNI2_USDC_WETH);

        uint256 before = IERC20Min(USDC).balanceOf(address(trader));
        uint256 routerUsdc = IERC20Min(USDC).balanceOf(address(router));
        uint256 routerEth = address(router).balance;
        trader.go(USDC, amount, _v4EthUsdc(), address(router), skip);
        uint256 cost = before - IERC20Min(USDC).balanceOf(address(trader));
        console.log("V4 round trip through a router, loan from a V2 pair, cost (6 decimals)", cost);
        assertGt(cost, repay - amount, "the loan fee plus what the swaps lost");
        assertLt(cost, repay - amount + 1_000e6);
        assertEq(IERC20Min(USDC).balanceOf(address(router)), routerUsdc, "the router kept nothing");
        assertEq(address(router).balance, routerEth, "the router kept nothing");
        _assertNothingLeftBehind(USDC);
    }

    /// Balancer V2 is one contract with one lock: while it lends, none of its
    /// pools can be traded. Skipping the Vault is the only way to trade there.
    function test_fork_balancerV2IsLockedAsAWholeWhileItLends() public onFork {
        _add(USDC, bal2, BALANCER_V2);
        _add(USDC, v2, UNI2_USDC_WETH);
        ProbeStrategy probe = new ProbeStrategy();
        _fund(USDC, address(probe), 1_000e6);

        // A swap on a pool that does not exist: the lock is checked before anything else.
        bytes memory swap = abi.encodeCall(
            IBalancerV2Swap.swap,
            (
                IBalancerV2Swap.SingleSwap(bytes32(0), 0, USDC, WETH, 1e6, ""),
                IBalancerV2Swap.FundManagement(address(probe), false, payable(address(probe)), false),
                0,
                type(uint256).max
            )
        );
        bytes memory locked = abi.encodeWithSignature("Error(string)", "BAL#400");
        uint256 amount = 10_000e6;
        address[] memory skip = new address[](1);
        skip[0] = BALANCER_V2;

        (FlashAggregator.Leg[] memory legs,) = agg.plan(USDC, amount);
        assertEq(legs[0].lender, BALANCER_V2);
        vm.prank(alice);
        agg.borrow(USDC, amount, address(probe), abi.encode(BALANCER_V2, swap));
        assertFalse(probe.ok());
        assertEq(probe.result(), locked, "Balancer V2 answers 'reentrancy' to a swap during its own loan");

        vm.prank(alice);
        agg.borrowWith(USDC, amount, address(probe), abi.encode(BALANCER_V2, swap), type(uint256).max, skip);
        assertFalse(probe.ok());
        assertTrue(keccak256(probe.result()) != keccak256(locked), "not locked once it is skipped");
        assertEq(probe.result(), abi.encodeWithSignature("Error(string)", "BAL#500"), "it got as far as the pool lookup");
    }

    // =========================================================================
    // Registration checks against the real contracts
    // =========================================================================

    function test_fork_wrongLendersAreRejected() public onFork {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, UNI3_USDC_WETH_005, "not a V2 pair"));
        agg.addSource(USDC, v2, UNI3_USDC_WETH_005, 0);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, UNI2_USDC_WETH, "not a V3 pool"));
        agg.addSource(USDC, v3, UNI2_USDC_WETH, 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, UNI2_WETH_USDT, "pair does not hold this token")
        );
        agg.addSource(USDC, v2, UNI2_WETH_USDT, 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, MORPHO, "not a Balancer V2 vault")
        );
        agg.addSource(USDC, bal2, MORPHO, 0);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, BALANCER_V2, "not an Aave V3 pool"));
        agg.addSource(USDC, aave, BALANCER_V2, 0);
        agg.addToken(UNI2_USDC_WETH, false); // the pair's own LP token: Aave has no reserve for it
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, AAVE_V3, "pool has no reserve for this token")
        );
        agg.addSource(UNI2_USDC_WETH, aave, AAVE_V3, 0);
        vm.stopPrank();
    }
}
