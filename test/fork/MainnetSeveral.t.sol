// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {MainnetBase, IERC20Min} from "./MainnetBase.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {One} from "../mocks/One.sol";

using One for FlashAggregator;

interface IERC20Pay {
    function transfer(address, uint256) external;
}

/// Gives everything back and does nothing else, so that the gas measured is
/// the aggregator's and the lenders' own.
contract RepayOnly {
    receive() external payable {}

    function execute(
        address,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata
    ) external payable {
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == address(0)) {
                (bool ok,) = payable(msg.sender).call{value: amounts[i] + fees[i]}("");
                require(ok);
            } else {
                // USDT returns nothing
                (bool ok,) = tokens[i].call(abi.encodeCall(IERC20Pay.transfer, (msg.sender, amounts[i] + fees[i])));
                require(ok);
            }
        }
    }
}

/// Several tokens in one loan, against the real lenders on Ethereum mainnet.
///
/// Run with `npm run test:fork`. Skipped when ETH_RPC_URL is not set.
contract MainnetSeveralForkTest is MainnetBase {
    // ---- helpers ------------------------------------------------------------

    function _list(address a, address b) internal pure returns (address[] memory r) {
        r = new address[](2);
        (r[0], r[1]) = (a, b);
    }

    function _list(address a, address b, address c) internal pure returns (address[] memory r) {
        r = new address[](3);
        (r[0], r[1], r[2]) = (a, b, c);
    }

    function _list(address a, address b, address c, address d, address e) internal pure returns (address[] memory r) {
        r = new address[](5);
        (r[0], r[1], r[2], r[3], r[4]) = (a, b, c, d, e);
    }

    function _nums(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        (r[0], r[1]) = (a, b);
    }

    function _nums(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory r) {
        r = new uint256[](3);
        (r[0], r[1], r[2]) = (a, b, c);
    }

    function _nums(uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) internal pure returns (uint256[] memory r) {
        r = new uint256[](5);
        (r[0], r[1], r[2], r[3], r[4]) = (a, b, c, d, e);
    }

    function _none() internal pure returns (address[] memory) {}

    function _repay() internal pure returns (bytes memory) {
        return abi.encode(TestStrategy.Mode.Repay, address(0), bytes(""));
    }

    /// Where a lender keeps the token (nowhere for Maker, which mints it).
    function _holder(FlashAggregator.Leg memory leg) internal view returns (address) {
        if (leg.lender == MAKER_FLASH) return address(0);
        if (leg.lender == BANCOR_NETWORK) return BANCOR_VAULT;
        if (leg.adapter == aave) return _aToken(leg.lender, leg.token);
        return leg.lender;
    }

    /// The legs cover each amount exactly, add up to each fee, come grouped in
    /// the order the tokens were asked for, and no lender appears twice.
    function _assertPlanIsSane(
        address[] memory tokens,
        uint256[] memory amounts,
        FlashAggregator.Leg[] memory legs,
        uint256[] memory fees
    ) internal pure {
        assertEq(fees.length, tokens.length);
        uint256[] memory covered = new uint256[](tokens.length);
        uint256[] memory fee = new uint256[](tokens.length);
        for (uint256 i; i < legs.length; ++i) {
            uint256 r = legs[i].index;
            covered[r] += legs[i].amount;
            fee[r] += legs[i].fee;
            if (i > 0) assertGe(r, legs[i - 1].index, "legs are grouped by token, in order");
            if (tokens[r] == address(0)) {
                assertTrue(legs[i].token == WETH || legs[i].token == NATIVE, "native comes as ETH or as WETH");
            } else {
                assertEq(legs[i].token, tokens[r], "leg lends the token it is for");
            }
            for (uint256 j; j < i; ++j) assertTrue(legs[j].lender != legs[i].lender, "a lender is used once");
        }
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(covered[r], amounts[r], "legs cover the amount");
            assertEq(fee[r], fees[r], "legs add up to the fee");
        }
    }

    /// One honest loan of several tokens, the strategy holding exactly the fees
    /// beforehand, and every book checked afterwards.
    function _loanSeveral(address[] memory tokens, uint256[] memory amounts, address[] memory skip)
        internal
        returns (FlashAggregator.Leg[] memory legs, uint256[] memory fees)
    {
        (legs, fees) = agg.planWith(tokens, amounts, skip);
        _assertPlanIsSane(tokens, amounts, legs, fees);

        uint256[] memory lenderHad = new uint256[](legs.length);
        for (uint256 i; i < legs.length; ++i) {
            address holder = _holder(legs[i]);
            if (holder != address(0)) lenderHad[i] = _bal(legs[i].token, holder);
        }
        uint256[] memory stratHad = new uint256[](tokens.length);
        uint256 native;
        for (uint256 r; r < tokens.length; ++r) {
            _fund(tokens[r], address(strat), fees[r]);
            stratHad[r] = _bal(tokens[r], address(strat));
            if (tokens[r] == address(0)) native = amounts[r];
        }

        uint256 calls = strat.calls();
        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _repay(), fees, skip);

        assertEq(strat.calls(), calls + 1, "the strategy is called once, with everything");
        assertEq(strat.lastCount(), tokens.length);
        assertEq(strat.lastValue(), native, "native arrives as the value of the call");
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(strat.lastTokens(r), tokens[r]);
            assertEq(strat.lastAmounts(r), amounts[r]);
            assertEq(strat.lastFees(r), fees[r]);
            assertEq(strat.balancesDuringLoan(r), stratHad[r] + amounts[r], "held the whole amount during the loan");
            assertEq(_bal(tokens[r], address(strat)), stratHad[r] - fees[r], "paid exactly the fee");
            _assertNothingLeftBehind(tokens[r]);
        }
        for (uint256 i; i < legs.length; ++i) {
            address holder = _holder(legs[i]);
            if (holder == address(0)) continue;
            uint256 has = _bal(legs[i].token, holder);
            if (legs[i].adapter == v2 || legs[i].adapter == v3) {
                assertEq(has, lenderHad[i] + legs[i].fee, "pool has its money and its fee");
            } else {
                assertGe(has, lenderHad[i], "lender ended with less");
                assertLe(has, lenderHad[i] + legs[i].fee, "lender got too much");
            }
        }
    }

    /// The most that can be borrowed of each token when they are borrowed
    /// together in this order, divided by `part`: every token gets what the
    /// lenders not already used by the tokens before it can give.
    function _together(address[] memory tokens, uint256 part) internal view returns (uint256[] memory amounts) {
        amounts = new uint256[](tokens.length);
        address[] memory taken = new address[](0);
        for (uint256 r; r < tokens.length; ++r) {
            amounts[r] = agg.availableWith(tokens[r], taken) / part;
            if (amounts[r] == 0) continue;
            (FlashAggregator.Leg[] memory legs,) = agg.planWith1(tokens[r], amounts[r], taken);
            address[] memory next = new address[](taken.length + legs.length);
            for (uint256 i; i < taken.length; ++i) next[i] = taken[i];
            for (uint256 i; i < legs.length; ++i) next[taken.length + i] = legs[i].lender;
            taken = next;
        }
    }

    // =========================================================================
    // Several tokens, one loan
    // =========================================================================

    /// A million of each stablecoin, 500 WETH and 500 native ETH: five assets,
    /// one transaction, one callback.
    function test_fork_fiveAssetsInOneLoan() public onFork {
        _addAll();
        address[] memory tokens = _list(USDC, WETH, USDT, DAI, address(0));
        uint256[] memory amounts = _nums(1_000_000e6, 500 ether, 1_000_000e6, 1_000_000e18, 500 ether);

        uint256 g = gasleft();
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = _loanSeveral(tokens, amounts, _none());
        console.log("legs", legs.length, "gas", g - gasleft());
        for (uint256 r; r < fees.length; ++r) console.log("fee", r, fees[r]);
        assertGe(legs.length, 5, "at least one lender per asset");
    }

    /// The same five in every rotation: whichever comes first chooses first,
    /// and it always works.
    function test_fork_fiveAssets_anyOrder() public onFork {
        _addAll();
        address[5] memory t = [USDC, WETH, USDT, DAI, address(0)];
        uint256[5] memory a = [uint256(250_000e6), 100 ether, 250_000e6, 250_000e18, 100 ether];
        for (uint256 s; s < 5; ++s) {
            address[] memory tokens = new address[](5);
            uint256[] memory amounts = new uint256[](5);
            for (uint256 i; i < 5; ++i) (tokens[i], amounts[i]) = (t[(i + s) % 5], a[(i + s) % 5]);
            _loanSeveral(tokens, amounts, _none());
        }
    }

    function test_fork_twoAndThreeAssets() public onFork {
        _addAll();
        _loanSeveral(_list(USDC, WETH), _nums(5_000_000e6, 2_000 ether), _none());
        _loanSeveral(_list(DAI, USDT), _nums(3_000_000e18, 3_000_000e6), _none());
        _loanSeveral(_list(address(0), USDC, DAI), _nums(1_000 ether, 2_000_000e6, 2_000_000e18), _none());
        _loanSeveral(_list(WETH, address(0)), _nums(300 ether, 300 ether), _none());
    }

    /// Half of what is there for each asset in its turn, of all four tokens
    /// and native ETH: billions of dollars from dozens of lenders in a single
    /// transaction.
    function test_fork_halfOfEverythingInOneLoan() public onFork {
        _addAll();
        address[] memory tokens = _list(DAI, USDT, USDC, address(0), WETH);
        uint256[] memory amounts = _together(tokens, 2);
        for (uint256 r; r < 5; ++r) {
            console.log("amount", r, amounts[r]);
            assertGt(amounts[r], 0, "something of every asset");
        }

        uint256 g = gasleft();
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = _loanSeveral(tokens, amounts, _none());
        console.log("legs", legs.length, "gas", g - gasleft());
        for (uint256 r; r < 5; ++r) console.log("fee", r, fees[r]);
        assertGt(legs.length, 5, "several lenders per asset");
    }

    // =========================================================================
    // A lender is used once per loan
    // =========================================================================

    /// The Balancer V2 Vault holds both USDC and WETH but lends only one of
    /// them in a loan. With nobody else registered, the second token has no
    /// lender left; with Morpho registered too, each lends one.
    function test_fork_aSharedLenderLendsOneTokenPerLoan() public onFork {
        _add(USDC, bal2, BALANCER_V2);
        _add(WETH, bal2, BALANCER_V2);
        address[] memory tokens = _list(USDC, WETH);
        uint256[] memory amounts = _nums(1_000e6, 1 ether);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, WETH, 1 ether, 0));
        agg.plan(tokens, amounts);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, USDC, 1_000e6, 0));
        agg.plan(_list(WETH, USDC), _nums(1 ether, 1_000e6));

        // alone, either is fine
        _loanSeveral(One.a(USDC), One.u(1_000e6), _none());
        _loanSeveral(One.a(WETH), One.u(1 ether), _none());

        _add(USDC, morpho, MORPHO);
        _add(WETH, morpho, MORPHO);
        (FlashAggregator.Leg[] memory legs,) = _loanSeveral(tokens, amounts, _none());
        assertEq(legs.length, 2);
        assertTrue(legs[0].lender != legs[1].lender, "one token each");
    }

    /// Three Uniswap V3 pools, each holding two of three tokens. All three
    /// tokens are borrowed at once, each pool lending one of its two.
    function test_fork_threePoolsThreeTokens_eachPoolLendsOne() public onFork {
        _add(USDT, v3, UNI3_USDC_USDT_001);
        _add(USDT, v3, UNI3_WETH_USDT_005);
        _add(USDC, v3, UNI3_USDC_USDT_001);
        _add(USDC, v3, UNI3_USDC_WETH_005);
        _add(WETH, v3, UNI3_USDC_WETH_005);
        _add(WETH, v3, UNI3_WETH_USDT_005);

        (FlashAggregator.Leg[] memory legs,) =
            _loanSeveral(_list(USDT, USDC, WETH), _nums(100_000e6, 100_000e6, 50 ether), _none());
        assertEq(legs.length, 3);
        assertEq(legs[0].lender, UNI3_USDC_USDT_001, "USDT chooses first and takes the cheapest pool");
        assertEq(legs[1].lender, UNI3_USDC_WETH_005, "USDC takes its other pool");
        assertEq(legs[2].lender, UNI3_WETH_USDT_005, "WETH takes the one that is left");
    }

    /// Borrowed together, a token gets less than it would alone when the
    /// tokens before it have taken lenders it shares with them. Here USDC
    /// takes everything it can, and WETH gets exactly what the others hold.
    function test_fork_togetherIsLessThanAlone() public onFork {
        _addAll();
        address[] memory tokens = _list(USDC, WETH);
        uint256[] memory amounts = _together(tokens, 1);
        console.log("WETH alone   ", agg.available(WETH));
        console.log("WETH together", amounts[1]);
        assertEq(amounts[0], agg.available(USDC), "the first token has every lender to itself");
        assertGt(amounts[1], 0);
        assertLt(amounts[1], agg.available(WETH), "the second has lost the lenders they share");
        _loanSeveral(tokens, amounts, _none());

        // one wei more of the second token is more than what is left for it
        amounts = _together(tokens, 1);
        amounts[1] += 1;
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, WETH, amounts[1], amounts[1] - 1)
        );
        agg.plan(tokens, amounts);

        // and when the tokens before it leave it no lender at all, it says so
        tokens = _list(USDC, WETH, USDT);
        amounts = _nums(amounts[0], amounts[1] - 1, 1);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, USDT, 1, 0));
        agg.plan(tokens, amounts);
    }

    /// Skipping a lender skips it for every token in the loan.
    function test_fork_skipAppliesToEveryToken() public onFork {
        _addAll();
        address[] memory skip = new address[](3);
        (skip[0], skip[1], skip[2]) = (MORPHO, BALANCER_V2, UNI4_MANAGER);
        (FlashAggregator.Leg[] memory legs,) =
            _loanSeveral(_list(USDC, WETH, USDT), _nums(2_000_000e6, 1_000 ether, 2_000_000e6), skip);
        for (uint256 i; i < legs.length; ++i) {
            assertTrue(legs[i].lender != MORPHO && legs[i].lender != BALANCER_V2 && legs[i].lender != UNI4_MANAGER);
        }
    }

    // =========================================================================
    // Fees, and a strategy that does not pay
    // =========================================================================

    /// Each token has its own fee limit.
    function test_fork_feeLimitPerToken() public onFork {
        _addAll();
        // big enough that the free lenders are not enough for either token
        address[] memory tokens = _list(USDC, USDT);
        uint256[] memory amounts = _together(tokens, 1);
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        assertGt(fees[0], 0);
        assertGt(fees[1], 0);
        _fund(USDC, address(strat), fees[0]);
        _fund(USDT, address(strat), fees[1]);

        uint256[] memory limits = _nums(fees[0], fees[1] - 1);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, USDT, fees[1], fees[1] - 1));
        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _repay(), limits, _none());

        limits = _nums(fees[0] - 1, fees[1]);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, USDC, fees[0], fees[0] - 1));
        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _repay(), limits, _none());

        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(strat), _repay(), _nums(fees[0], fees[1]), _none());
    }

    /// One wei short on one of five assets undoes the whole loan.
    function test_fork_shortOnOneAssetRevertsEverything() public onFork {
        _addAll();
        address[] memory tokens = _list(USDC, address(0), USDT, DAI, WETH);
        uint256[] memory amounts = _nums(1_000_000e6, 500 ether, 1_000_000e6, 1_000_000e18, 500 ether);
        uint256 lenderHad = IERC20Min(USDC).balanceOf(MORPHO);
        // the strategy can pay every fee; it is only the last wei of WETH it holds back
        (, uint256[] memory fees) = agg.plan(tokens, amounts);
        for (uint256 r; r < tokens.length; ++r) _fund(tokens[r], address(strat), fees[r]);
        uint256 owed = 500 ether + fees[4];

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, WETH, owed - 1, owed));
        vm.prank(alice);
        agg.borrow(tokens, amounts, address(strat), abi.encode(TestStrategy.Mode.Short, address(0), bytes("")));

        vm.expectRevert();
        vm.prank(alice);
        agg.borrow(tokens, amounts, address(strat), abi.encode(TestStrategy.Mode.Keep, address(0), bytes("")));

        assertEq(IERC20Min(USDC).balanceOf(MORPHO), lenderHad);
        assertEq(strat.calls(), 0, "nothing of the failed loans remains");
    }

    // =========================================================================
    // What it costs
    // =========================================================================

    /// Gas of borrow() itself, with a strategy that only repays.
    function _gas(string memory name, address[] memory tokens, uint256[] memory amounts) internal {
        RepayOnly lean = new RepayOnly();
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(tokens, amounts);
        for (uint256 r; r < tokens.length; ++r) _fund(tokens[r], address(lean), fees[r]);
        bytes memory call = abi.encodeCall(FlashAggregator.borrow, (tokens, amounts, address(lean), ""));
        vm.prank(alice);
        uint256 g = gasleft();
        (bool ok,) = address(agg).call(call);
        g -= gasleft();
        assertTrue(ok, name);
        console.log(name, "lenders / gas", legs.length, g);
        for (uint256 r; r < tokens.length; ++r) _assertNothingLeftBehind(tokens[r]);
    }

    function test_fork_gas_everyUSDC() public onFork {
        _addAll();
        _gas("every USDC", One.a(USDC), One.u(agg.available(USDC)));
    }

    function test_fork_gas_everyWETH() public onFork {
        _addAll();
        _gas("every WETH", One.a(WETH), One.u(agg.available(WETH)));
    }

    function test_fork_gas_everyNativeETH() public onFork {
        _addAll();
        _gas("every native ETH", One.a(address(0)), One.u(agg.available(address(0))));
    }

    function test_fork_gas_oneMillionUSDC() public onFork {
        _addAll();
        _gas("1M USDC", One.a(USDC), One.u(1_000_000e6));
    }

    function test_fork_gas_fiveAssets() public onFork {
        _addAll();
        _gas(
            "1M USDC + 500 WETH + 1M USDT + 1M DAI + 500 ETH",
            _list(USDC, WETH, USDT, DAI, address(0)),
            _nums(1_000_000e6, 500 ether, 1_000_000e6, 1_000_000e18, 500 ether)
        );
    }

    function test_fork_gas_halfOfEverything() public onFork {
        _addAll();
        address[] memory tokens = _list(DAI, USDT, USDC, address(0), WETH);
        _gas("half of everything, five assets", tokens, _together(tokens, 2));
    }

    // =========================================================================
    // Any mix
    // =========================================================================

    function testFuzz_fork_anyMix(uint256 seed) public onFork {
        _addAll();
        address[5] memory all = [USDC, WETH, USDT, DAI, address(0)];
        // shuffle, then keep the first n
        for (uint256 i = 4; i > 0; --i) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % (i + 1);
            (all[i], all[j]) = (all[j], all[i]);
        }
        uint256 n = 1 + seed % 5;
        address[] memory tokens = new address[](n);
        for (uint256 i; i < n; ++i) tokens[i] = all[i];

        // amounts: any part of what is there for each token in its turn
        uint256[] memory amounts = new uint256[](n);
        address[] memory taken = new address[](0);
        for (uint256 r; r < n; ++r) {
            uint256 max = agg.availableWith(tokens[r], taken);
            vm.assume(max > 0);
            amounts[r] = bound(uint256(keccak256(abi.encode(seed, "amount", r))), 1, max);
            (FlashAggregator.Leg[] memory legs,) = agg.planWith1(tokens[r], amounts[r], taken);
            address[] memory next = new address[](taken.length + legs.length);
            for (uint256 i; i < taken.length; ++i) next[i] = taken[i];
            for (uint256 i; i < legs.length; ++i) next[taken.length + i] = legs[i].lender;
            taken = next;
        }
        _loanSeveral(tokens, amounts, _none());
    }
}
