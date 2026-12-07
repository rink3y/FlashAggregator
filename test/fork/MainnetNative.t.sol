// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {MainnetBase, IERC20Min} from "./MainnetBase.sol";
import {RepayOnly} from "./MainnetSeveral.t.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {One} from "../mocks/One.sol";

using One for FlashAggregator;

/// The mix on Ethereum mainnet: native ETH borrowed straight from the lenders
/// that hold it (Uniswap V4, Bancor V3) together with WETH from everyone else,
/// unwrapped.
///
/// Run with `npm run test:fork`. Skipped when ETH_RPC_URL is not set.
contract MainnetNativeForkTest is MainnetBase {
    function _split(FlashAggregator.Leg[] memory legs) internal pure returns (uint256 direct, uint256 unwrapped) {
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].token == NATIVE) direct += legs[i].amount;
            else unwrapped += legs[i].amount;
        }
    }

    /// The native book with and without the lenders of ETH itself.
    function test_fork_nativeBookIsBiggerWithTheLendersOfETH() public onFork {
        _addAll();
        uint256 mixed = agg.available(NATIVE);

        vm.startPrank(owner);
        agg.removeSource(NATIVE, UNI4_MANAGER);
        agg.removeSource(NATIVE, BANCOR_NETWORK);
        vm.stopPrank();
        uint256 wrappedOnly = agg.available(NATIVE);
        assertEq(wrappedOnly, agg.available(WETH), "without them, native is the WETH book");

        console.log("native ETH available, WETH lenders only  ", wrappedOnly);
        console.log("native ETH available, with the ETH lenders", mixed);
        // V4 lends its ETH instead of its WETH, and Bancor's ETH is added
        uint256 v4Weth = IERC20Min(WETH).balanceOf(UNI4_MANAGER);
        assertEq(mixed, wrappedOnly - v4Weth + UNI4_MANAGER.balance + BANCOR_VAULT.balance);
        assertGt(mixed, wrappedOnly);
    }

    /// Every ETH there is, in one loan: part straight from Uniswap V4 and
    /// Bancor, the rest borrowed as WETH from 15 other lenders and unwrapped.
    function test_fork_wholeNativeBook_mixed() public onFork {
        _addAll();
        uint256 max = agg.available(NATIVE);
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(NATIVE, max);
        (uint256 direct, uint256 unwrapped) = _split(legs);
        console.log("lenders", legs.length, "fee", fee);
        console.log("straight as ETH   ", direct);
        console.log("as WETH, unwrapped", unwrapped);
        assertEq(direct, UNI4_MANAGER.balance + BANCOR_VAULT.balance, "all the ETH of both");
        assertEq(direct + unwrapped, max);
        for (uint256 i; i < legs.length; ++i) {
            for (uint256 j; j < i; ++j) assertTrue(legs[i].lender != legs[j].lender, "lender used twice");
        }

        uint256 inV4 = UNI4_MANAGER.balance;
        uint256 inBancor = BANCOR_VAULT.balance;
        uint256 v4Weth = IERC20Min(WETH).balanceOf(UNI4_MANAGER);
        _loan(NATIVE, max);
        assertEq(strat.lastValue(), max, "one sum of ETH for the strategy");
        assertEq(UNI4_MANAGER.balance, inV4);
        assertEq(BANCOR_VAULT.balance, inBancor);
        assertEq(IERC20Min(WETH).balanceOf(UNI4_MANAGER), v4Weth, "V4's WETH was not touched");
        assertEq(bancor.balance, 0);
    }

    /// Loans of ordinary size are free and come straight from Uniswap V4 as
    /// ETH, with nothing to unwrap. One that is more than V4 holds goes to a
    /// single bigger WETH lender instead of being split in two.
    function test_fork_typicalNativeLoans() public onFork {
        _addAll();
        uint256[4] memory sizes = [uint256(1 ether), 500 ether, 10_000 ether, 60_000 ether];
        for (uint256 i; i < sizes.length; ++i) {
            (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(NATIVE, sizes[i]);
            (uint256 direct,) = _split(legs);
            console.log("ETH asked for", sizes[i] / 1 ether, "lenders", legs.length);
            console.log("   straight as ETH", direct / 1 ether, "fee", fee);
            assertEq(fee, 0, "free");
            assertEq(legs.length, 1, "one lender");
            if (sizes[i] <= UNI4_MANAGER.balance) {
                assertEq(legs[0].lender, UNI4_MANAGER);
                assertEq(direct, sizes[i], "all of it straight as ETH");
            } else {
                assertEq(direct, 0, "more than V4 holds: one WETH lender that covers it");
            }
            _loan(NATIVE, sizes[i]);
        }
    }

    /// Skipping the lenders of ETH gives the old behaviour: everything unwrapped.
    function test_fork_skippingTheLendersOfETH() public onFork {
        _addAll();
        address[] memory skip = new address[](2);
        (skip[0], skip[1]) = (UNI4_MANAGER, BANCOR_NETWORK);
        (FlashAggregator.Leg[] memory legs,) = agg.planWith1(NATIVE, 5_000 ether, skip);
        (uint256 direct, uint256 unwrapped) = _split(legs);
        assertEq(direct, 0);
        assertEq(unwrapped, 5_000 ether);

        _fund(NATIVE, address(strat), 0);
        vm.prank(alice);
        agg.borrowWith1(
            NATIVE, 5_000 ether, address(strat), abi.encode(TestStrategy.Mode.Repay, address(0), bytes("")), 0, skip
        );
        _assertNothingLeftBehind(NATIVE);
    }

    /// WETH and native ETH in one loan: WETH from the WETH lenders, ETH
    /// straight from Uniswap V4, no lender used for both.
    function test_fork_wethAndNativeTogether() public onFork {
        _addAll();
        address[] memory tokens = new address[](3);
        uint256[] memory amounts = new uint256[](3);
        (tokens[0], tokens[1], tokens[2]) = (WETH, NATIVE, USDC);
        (amounts[0], amounts[1], amounts[2]) = (20_000 ether, 20_000 ether, 5_000_000e6);
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(tokens, amounts);
        for (uint256 i; i < legs.length; ++i) {
            for (uint256 j; j < i; ++j) assertTrue(legs[i].lender != legs[j].lender, "lender used twice");
        }
        for (uint256 r; r < 3; ++r) _fund(tokens[r], address(strat), fees[r]);
        uint256 inV4 = UNI4_MANAGER.balance;

        vm.prank(alice);
        agg.borrow(tokens, amounts, address(strat), abi.encode(TestStrategy.Mode.Repay, address(0), bytes("")));
        assertEq(strat.lastValue(), 20_000 ether);
        assertEq(UNI4_MANAGER.balance, inV4);
        for (uint256 r; r < 3; ++r) _assertNothingLeftBehind(tokens[r]);
    }

    // =========================================================================
    // What it costs
    // =========================================================================

    /// Gas of borrow() itself for 1,000 native ETH, with a strategy that only repays.
    function _gas(string memory name) internal {
        RepayOnly lean = new RepayOnly();
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(NATIVE, 1_000 ether);
        assertEq(fee, 0);
        assertEq(legs.length, 1);
        bytes memory call = One.borrowCall(NATIVE, 1_000 ether, address(lean), "");
        vm.prank(alice);
        uint256 g = gasleft();
        (bool ok,) = address(agg).call(call);
        g -= gasleft();
        assertTrue(ok, name);
        console.log(name, g);
        _assertNothingLeftBehind(NATIVE);
    }

    function test_fork_gas_1000ETH_straightFromUniswapV4() public onFork {
        _add(NATIVE, v4, UNI4_MANAGER);
        _gas("1,000 ETH straight from Uniswap V4       ");
    }

    function test_fork_gas_1000ETH_straightFromBancor() public onFork {
        _add(NATIVE, bancor, BANCOR_NETWORK);
        _gas("1,000 ETH straight from Bancor V3        ");
    }

    function test_fork_gas_1000ETH_asWETHFromMorpho() public onFork {
        _add(WETH, morpho, MORPHO);
        _gas("1,000 ETH as WETH from Morpho, unwrapped ");
    }

    function test_fork_gas_1000ETH_asWETHFromBalancerV2() public onFork {
        _add(WETH, bal2, BALANCER_V2);
        _gas("1,000 ETH as WETH from Balancer, unwrapped");
    }
}
