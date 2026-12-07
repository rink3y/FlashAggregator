// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {MainnetBase} from "./MainnetBase.sol";
import {RepayOnly} from "./MainnetSeveral.t.sol";
import {ScriptedStrategy} from "../mocks/Attackers.sol";
import {One} from "../mocks/One.sol";

using One for FlashAggregator;

/// The aggregator's own fee against the real lenders and the real USDC, USDT,
/// DAI and WETH on Ethereum mainnet.
///
/// Run with `npm run test:fork`. Skipped when ETH_RPC_URL is not set.
contract MainnetFeeForkTest is MainnetBase {
    uint256 internal constant MAX = 1e13; // 0.001%

    address internal mallory = makeAddr("flashaggregator fork mallory");
    address internal treasury = makeAddr("flashaggregator fork treasury");

    function _five() internal pure returns (address[] memory tokens, uint256[] memory amounts) {
        tokens = new address[](5);
        amounts = new uint256[](5);
        (tokens[0], tokens[1], tokens[2], tokens[3], tokens[4]) = (USDC, NATIVE, USDT, DAI, WETH);
        (amounts[0], amounts[1], amounts[2], amounts[3], amounts[4]) =
            (5_000_000e6, 2_000 ether, 1_000_000e6, 1_000_000e18, 1_000 ether);
    }

    function _setFee(uint256 fee) internal {
        vm.prank(owner);
        agg.setAggregatorFee(fee);
    }

    /// One honest loan through a strategy that only repays. Returns the
    /// aggregator's fee on each token, after checking that it is exactly what
    /// the aggregator gained and that the strategy paid no more than quoted.
    function _honest(address[] memory tokens, uint256[] memory amounts) internal returns (uint256[] memory own) {
        RepayOnly lean = new RepayOnly();
        (FlashAggregator.Leg[] memory legs, uint256[] memory fees) = agg.plan(tokens, amounts);
        uint256 n = tokens.length;
        own = new uint256[](n);
        uint256[] memory aggHad = new uint256[](n);
        uint256[] memory leanHad = new uint256[](n);
        for (uint256 r; r < n; ++r) {
            own[r] = (amounts[r] * agg.aggregatorFee()) / 1e18;
            uint256 lenders;
            for (uint256 i; i < legs.length; ++i) {
                if (legs[i].index == r) lenders += legs[i].fee;
            }
            assertEq(fees[r], lenders + own[r], "fee = lenders' fees + the aggregator's");
            aggHad[r] = _bal(tokens[r], address(agg));
            _fund(tokens[r], address(lean), fees[r]);
            leanHad[r] = _bal(tokens[r], address(lean));
        }
        uint256 wethHad = _bal(WETH, address(agg));

        vm.prank(alice);
        agg.borrowWith(tokens, amounts, address(lean), "", fees, new address[](0));

        bool wantsWeth;
        for (uint256 r; r < n; ++r) {
            assertEq(_bal(tokens[r], address(agg)), aggHad[r] + own[r], "the aggregator kept exactly its fee");
            assertEq(_bal(tokens[r], address(lean)), leanHad[r] - fees[r], "the borrower paid exactly the fee quoted");
            if (tokens[r] == WETH) wantsWeth = true;
        }
        if (!wantsWeth) assertEq(_bal(WETH, address(agg)), wethHad, "no WETH stuck from unwrapping");
    }

    function _send(address token, uint256 amount) internal view returns (bytes memory) {
        ScriptedStrategy.Call[] memory s = new ScriptedStrategy.Call[](1);
        s[0] = token == NATIVE
            ? ScriptedStrategy.Call(address(agg), amount, "", true)
            : ScriptedStrategy.Call(
                token, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), amount), true
            );
        return abi.encode(s);
    }

    // =========================================================================

    function test_fork_fee_fiveAssets_atTheCap() public onFork {
        _addAll();
        (address[] memory tokens, uint256[] memory amounts) = _five();
        uint256[] memory free = agg.quote(tokens, amounts);

        _setFee(MAX);
        uint256[] memory withFee = agg.quote(tokens, amounts);
        uint256[] memory own = _honest(tokens, amounts);

        assertEq(own[0], 50e6, "0.001% of 5,000,000 USDC = 50 USDC");
        assertEq(own[1], 0.02 ether, "0.001% of 2,000 ETH = 0.02 ETH, kept as ETH");
        assertEq(own[2], 10e6);
        assertEq(own[3], 10e18);
        assertEq(own[4], 0.01 ether);
        for (uint256 r; r < tokens.length; ++r) {
            assertEq(withFee[r], free[r] + own[r], "the fee is the only difference in the quote");
        }
        console.log("aggregator fee on 5,000,000 USDC (6 dec)", own[0]);
        console.log("aggregator fee on 2,000 native ETH (wei) ", own[1]);
    }

    function test_fork_fee_capCannotBePassed() public onFork {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.AggregatorFeeTooHigh.selector, MAX + 1, MAX));
        agg.setAggregatorFee(MAX + 1);
        agg.setAggregatorFee(MAX);
        vm.stopPrank();
        vm.prank(mallory);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.setAggregatorFee(0);
        assertEq(agg.aggregatorFee(), MAX);
    }

    function test_fork_fee_onlyTheOwnerTakesItOut() public onFork {
        _addAll();
        _setFee(MAX);
        (address[] memory tokens, uint256[] memory amounts) = _five();
        uint256[] memory own = _honest(tokens, amounts);

        for (uint256 r; r < tokens.length; ++r) {
            vm.prank(mallory);
            vm.expectRevert(FlashAggregator.NotOwner.selector);
            agg.rescue(tokens[r], mallory, 1);
            vm.prank(alice);
            vm.expectRevert(FlashAggregator.NotOwner.selector);
            agg.rescue(tokens[r], alice, 1);
        }
        for (uint256 r; r < tokens.length; ++r) {
            uint256 had = _bal(tokens[r], treasury);
            vm.prank(owner);
            agg.rescue(tokens[r], treasury, own[r]);
            assertEq(_bal(tokens[r], treasury), had + own[r], "real USDC, USDT, DAI, WETH and ETH all arrive");
            assertEq(_bal(tokens[r], address(agg)), 0);
        }
    }

    /// With fees of every coin sitting in the aggregator, a borrower who sends
    /// back less by exactly that much (or by one unit) is refused, in real
    /// USDC, real USDT and native ETH.
    function test_fork_fee_feesHeldDoNotRepayALoan() public onFork {
        _addAll();
        _setFee(MAX);
        (address[] memory tokens, uint256[] memory amounts) = _five();
        uint256[] memory own = _honest(tokens, amounts);
        ScriptedStrategy evil = new ScriptedStrategy();

        address[3] memory coins = [USDC, USDT, NATIVE];
        uint256[3] memory sizes = [uint256(2_000_000e6), 500_000e6, 3_000 ether];
        uint256[3] memory held = [own[0], own[2], own[1]];
        uint256 wethHeld = _bal(WETH, address(agg));
        for (uint256 k; k < 3; ++k) {
            uint256 owed = agg.quote1(coins[k], sizes[k]);
            uint256 evilHad = _bal(coins[k], address(evil));
            _fund(coins[k], address(evil), owed - sizes[k]);

            uint256[2] memory shortBy = [held[k], uint256(1)];
            for (uint256 j; j < 2; ++j) {
                vm.expectRevert(
                    abi.encodeWithSelector(
                        FlashAggregator.StrategyDidNotRepay.selector,
                        coins[k],
                        held[k] + owed - shortBy[j],
                        held[k] + owed
                    )
                );
                agg.borrow(One.a(coins[k]), One.u(sizes[k]), address(evil), _send(coins[k], owed - shortBy[j]));
            }
            assertEq(_bal(coins[k], address(agg)), held[k], "the fees held did not move");

            // paid in full it goes through, and the fees held grow by this loan's
            agg.borrow(One.a(coins[k]), One.u(sizes[k]), address(evil), _send(coins[k], owed));
            assertEq(_bal(coins[k], address(agg)), held[k] + sizes[k] / 100_000);
            assertEq(_bal(coins[k], address(evil)), evilHad, "the borrower gained nothing");
        }
        assertEq(_bal(WETH, address(agg)), wethHeld, "the WETH fees held survived the native loans");
    }

    /// Fees held are still all there after other people's loans of every size.
    function test_fork_fee_aQuarterOfEverything() public onFork {
        _addAll();
        _setFee(MAX);
        address[] memory tokens = new address[](4);
        uint256[] memory amounts = new uint256[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (USDC, USDT, DAI, NATIVE);
        // A lender serves one token per loan, so size each token on what the
        // ones before it leave.
        address[] memory taken = new address[](0);
        for (uint256 r; r < 4; ++r) {
            amounts[r] = agg.availableWith(tokens[r], taken) / 4;
            (FlashAggregator.Leg[] memory legs,) = agg.planWith1(tokens[r], amounts[r], taken);
            address[] memory next = new address[](taken.length + legs.length);
            for (uint256 i; i < taken.length; ++i) next[i] = taken[i];
            for (uint256 i; i < legs.length; ++i) next[taken.length + i] = legs[i].lender;
            taken = next;
        }
        uint256[] memory first = _honest(tokens, amounts);
        uint256[] memory second = _honest(tokens, amounts);
        for (uint256 r; r < 4; ++r) {
            assertEq(_bal(tokens[r], address(agg)), first[r] + second[r]);
            assertGt(first[r], 0);
        }
    }

    // Two tests, so that each starts cold like a real transaction.
    function test_fork_fee_gas_withoutFee() public onFork {
        _addAll();
        console.log("gas, 1,000,000 USDC, no fee  ", _gasOf(1_000_000e6));
    }

    function test_fork_fee_gas_withFee() public onFork {
        _addAll();
        _setFee(MAX);
        console.log("gas, 1,000,000 USDC, with fee", _gasOf(1_000_000e6));
    }

    function _gasOf(uint256 amount) internal returns (uint256 used) {
        RepayOnly lean = new RepayOnly();
        uint256 owed = agg.quote1(USDC, amount);
        // one USDC more than the fee, so the borrower's own balance is not
        // zero before and after in one case and not in the other
        _fund(USDC, address(lean), owed - amount + 1e6);
        bytes memory call = abi.encodeCall(FlashAggregator.borrow, (One.a(USDC), One.u(amount), address(lean), ""));
        vm.prank(alice);
        uint256 g = gasleft();
        (bool ok,) = address(agg).call(call);
        used = g - gasleft();
        assertTrue(ok);
    }
}
