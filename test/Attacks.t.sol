// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Protocols} from "./Protocols.t.sol";
import {IV2PairLike} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {MorphoAdapter} from "../src/adapters/MorphoAdapter.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {One, OneLoanStrategy} from "./mocks/One.sol";

using One for FlashAggregator;
import {
    ScriptedStrategy,
    GuardedStrategy,
    HookToken,
    DoubleCallbackLender,
    AbsurdAdapter,
    ForceSend
} from "./mocks/Attackers.sol";

interface ISync {
    function sync() external;
}

/// What someone with no privileges can try: any caller, any strategy, any call
/// into the aggregator, the adapters or the lenders, at any moment.
contract AttacksTest is Protocols {
    ScriptedStrategy internal evil;
    address internal mallory = makeAddr("mallory");

    function setUp() public override {
        super.setUp();
        _addEverything();
        evil = new ScriptedStrategy();
    }

    // ---- script building ----------------------------------------------------

    function _call(address target, bytes memory data, bool mustSucceed)
        internal
        pure
        returns (ScriptedStrategy.Call memory)
    {
        return ScriptedStrategy.Call(target, 0, data, mustSucceed);
    }

    function _pay(address t, address to, uint256 amount) internal pure returns (ScriptedStrategy.Call memory) {
        return _call(t, abi.encodeWithSignature("transfer(address,uint256)", to, amount), true);
    }

    /// The bytes an adapter really passes through its lender for a one-leg loan.
    function _genuinePayload(FlashAggregator.Leg[] memory legs, uint256 amount, uint256 totalFee, bytes memory data)
        internal
        view
        returns (bytes memory payload, bytes memory ctx)
    {
        ctx = abi.encode(
            uint256(0), FlashAggregator.Loan(
                address(this), address(evil), One.a(token), One.u(amount), One.u(totalFee), legs, data
            )
        );
        payload = abi.encode(token, legs[0].amount, legs[0].fee, ctx);
    }

    function _sumOfLenders() internal view returns (uint256) {
        return _totalHeldByLenders();
    }

    function _totalHeldByLenders() internal view returns (uint256 sum) {
        sum = usdc.balanceOf(pairU) + usdc.balanceOf(poolU) + usdc.balanceOf(vault2) + usdc.balanceOf(morpho)
            + usdc.balanceOf(address(vault3)) + usdc.balanceOf(address(lender3156)) + usdc.balanceOf(_aToken());
        if (manager != address(0)) sum += usdc.balanceOf(manager);
    }

    // =========================================================================
    // Forging callbacks with the real lenders
    // =========================================================================

    /// Several lenders let the CALLER choose who receives the loan and the
    /// callback. Point them at our adapters, with a perfectly formed payload.
    function _pointLendersAtAdapters(bytes memory payload) internal view returns (ScriptedStrategy.Call[] memory c) {
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = token;
        amounts[0] = 1000e6;
        bool usdcIs0 = IPairTokens(pairU).token0() == token;

        c = new ScriptedStrategy.Call[](5);
        c[0] = _call(
            pairU,
            abi.encodeWithSelector(
                IV2PairLike.swap.selector, usdcIs0 ? 1000e6 : 0, usdcIs0 ? 0 : 1000e6, address(v2), payload
            ),
            false
        );
        c[1] = _call(
            vault2,
            abi.encodeWithSignature("flashLoan(address,address[],uint256[],bytes)", address(bal2), tokens, amounts, payload),
            false
        );
        c[2] = _call(
            address(aavePool),
            abi.encodeWithSignature(
                "flashLoanSimple(address,address,uint256,bytes,uint16)", address(aave), token, 1000e6, payload, 0
            ),
            false
        );
        c[3] = _call(
            address(lender3156),
            abi.encodeWithSignature("flashLoan(address,address,uint256,bytes)", address(erc3156), token, 1000e6, payload),
            false
        );
        // and the plain direct route
        c[4] = _call(
            address(morphoAdapter), abi.encodeWithSignature("onMorphoFlashLoan(uint256,bytes)", 1000e6, payload), false
        );
    }

    function _assertAllRejected(address caller) internal view {
        address[5] memory lenders = [pairU, vault2, address(aavePool), address(lender3156), caller];
        for (uint256 i; i < 5; ++i) {
            assertFalse(evil.succeeded(i), "a forged callback went through");
            assertEq(
                evil.results(i),
                abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, lenders[i]),
                "rejected for the wrong reason"
            );
        }
    }

    function test_attack_forgedCallbacks_whileNoLoanIsRunning() public {
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(token, 1000e6);
        (bytes memory payload,) = _genuinePayload(legs, 1000e6, fee, "");
        ScriptedStrategy.Call[] memory c = _pointLendersAtAdapters(payload);

        uint256 lenders = _totalHeldByLenders();
        evil.execute(address(0), One.a(address(0)), One.u(0), One.u(0), abi.encode(c)); // run the script directly, no loan
        _assertAllRejected(address(evil));
        assertEq(_totalHeldByLenders(), lenders);
    }

    /// The same, from inside a strategy: a loan is open (from Morpho only, so
    /// the other lenders are not locked and really do call the adapters).
    function test_attack_forgedCallbacks_fromInsideALoan() public {
        uint256 amount = 2_000_000e6; // Morpho alone covers it
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(token, amount);
        assertEq(legs.length, 1);
        assertEq(legs[0].lender, morpho);

        // the script needs its own bytes to build the payload, so do it in two steps
        (bytes memory payload,) = _genuinePayload(legs, amount, fee, "");
        ScriptedStrategy.Call[] memory forged = _pointLendersAtAdapters(payload);
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](6);
        for (uint256 i; i < 5; ++i) c[i] = forged[i];
        c[5] = _pay(token, address(agg), amount);

        uint256 lenders = _totalHeldByLenders();
        agg.borrow1(token, amount, address(evil), abi.encode(c));
        _assertAllRejected(address(evil));
        assertEq(_totalHeldByLenders(), lenders, "nothing moved");
        assertEq(usdc.balanceOf(address(evil)), 0);
    }

    function test_attack_callingTheAggregatorsCallbackDirectly() public {
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(token, 1000e6);
        (, bytes memory ctx) = _genuinePayload(legs, 1000e6, fee, "");

        // outside a loan
        vm.prank(mallory);
        vm.expectRevert(FlashAggregator.NoActiveLoan.selector);
        agg.onLoan(mallory, ctx);

        // inside a loan, with the exact context of that very loan
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](2);
        c[0] = _call(address(agg), abi.encodeCall(agg.onLoan, (address(evil), ctx)), false);
        c[1] = _pay(token, address(agg), 1000e6);
        (, ctx) = _genuinePayload(legs, 1000e6, fee, abi.encode(c));
        c[0] = _call(address(agg), abi.encodeCall(agg.onLoan, (address(evil), ctx)), false);
        agg.borrow1(token, 1000e6, address(evil), abi.encode(c));
        assertEq(evil.results(0), abi.encodeWithSelector(FlashAggregator.NoActiveLoan.selector));
    }

    /// "Repay" the aggregator with money flash-borrowed from an idle pool,
    /// sent straight to the aggregator. The idle pool then wants it back.
    function test_attack_repayingWithAnotherFlashLoan() public {
        (address idlePool,) = _v3Pool(token, 3000, 500_000e6); // not registered
        bool usdcIs0 = IPairTokens(idlePool).token0() == token;
        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](1);
        c[0] = _call(
            idlePool,
            abi.encodeWithSignature(
                "flash(address,uint256,uint256,bytes)", address(agg), usdcIs0 ? 1000e6 : 0, usdcIs0 ? 0 : 1000e6, ""
            ),
            false
        );
        // the pool's own balance check fails, so the strategy has repaid nothing
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, token, 0, 1000e6));
        agg.borrow1(token, 1000e6, address(evil), abi.encode(c));
    }

    // =========================================================================
    // Odd choices of strategy
    // =========================================================================

    function test_attack_strategyThatIsNotAStrategy() public {
        address[7] memory targets =
            [address(agg), address(v2), address(morphoAdapter), token, pairU, vault2, mallory];
        for (uint256 i; i < targets.length; ++i) {
            vm.prank(mallory);
            (bool ok,) = address(agg).call(One.borrowCall(token, 1000e6, targets[i], ""));
            assertFalse(ok, "borrow with a non-strategy went through");

            vm.prank(mallory);
            (ok,) = address(agg).call(One.borrowCall(address(0), 1 ether, targets[i], ""));
            assertFalse(ok, "native borrow with a non-strategy went through");
        }
        assertEq(usdc.balanceOf(mallory), 0);
        assertEq(mallory.balance, 0);
    }

    function test_attack_strangerCannotUseAGuardedStrategy() public {
        GuardedStrategy good = new GuardedStrategy(address(agg));
        usdc.mint(address(good), 50_000e6); // its own capital

        // a stranger names it as the strategy of an expensive loan
        uint256 everything = agg.available(token);
        vm.prank(mallory);
        vm.expectRevert(bytes("not my loan"));
        agg.borrow1(token, everything, address(good), "");
        assertEq(usdc.balanceOf(address(good)), 50_000e6);

        good.go(token, 1_000_000e6); // its own loan works
    }

    /// Why the guard matters: a strategy without it pays for a stranger's loan.
    function test_attack_strangerDrainsAnUnguardedStrategy() public {
        usdc.mint(address(strat), 50_000e6); // TestStrategy only checks msg.sender
        uint256 everything = agg.available(token);
        uint256 fee = agg.quote1(token, everything) - everything;
        assertGt(fee, 0);

        vm.prank(mallory);
        agg.borrow1(token, everything, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(address(strat)), 50_000e6 - fee, "the victim paid the fees");
        assertEq(usdc.balanceOf(mallory), 0, "the stranger gained nothing, the lenders did");
    }

    // =========================================================================
    // Overflow and underflow
    // =========================================================================

    function test_overflow_hugeAmountsFailCleanly() public {
        uint256 max = agg.available(token);
        uint256[4] memory huge = [type(uint256).max, type(uint256).max - 1, uint256(1) << 255, max + 1];
        for (uint256 i; i < huge.length; ++i) {
            bytes memory expected = abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, token, huge[i], max);
            vm.expectRevert(expected);
            agg.borrow1(token, huge[i], address(strat), "");
            vm.expectRevert(expected);
            agg.quote1(token, huge[i]);
            vm.expectRevert(expected);
            agg.plan1(token, huge[i]);
            vm.expectRevert(expected);
            agg.borrowWith1(token, huge[i], address(strat), "", type(uint256).max, new address[](0));
        }
        uint256 maxNative = agg.available(address(0));
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, address(0), type(uint256).max, maxNative)
        );
        agg.borrow1(address(0), type(uint256).max, address(strat), "");
    }

    /// The smallest amounts and the amounts right at every tier boundary, where
    /// rounding and off-by-one mistakes live.
    function test_underflow_tinyAndBoundaryAmounts() public {
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(token, agg.available(token));
        uint256 lenders = _totalHeldByLenders();
        uint256 paid;

        uint256 edge;
        for (uint256 i; i < legs.length; ++i) {
            edge += legs[i].amount;
            for (uint256 d; d < 3; ++d) {
                uint256 amount = edge + d - 1; // one below, exactly at, one above each boundary
                if (amount == 0 || amount > agg.available(token)) continue;
                paid += _honestLoan(amount);
            }
        }
        for (uint256 amount = 1; amount <= 5; ++amount) paid += _honestLoan(amount);

        // lenders together hold what they held, plus every fee, minus Aave's rounding dust
        uint256 dust = usdc.balanceOf(address(aave));
        assertEq(_totalHeldByLenders() + dust, lenders + paid);
        assertEq(usdc.balanceOf(address(agg)), 0);
    }

    function _honestLoan(uint256 amount) internal returns (uint256 fee) {
        fee = agg.quote1(token, amount) - amount;
        _fundStrategy(token, fee);
        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(address(strat)), 0, "strategy paid exactly the fee");
    }

    function test_overflow_maxFeeEdges() public {
        // 0 is a real ceiling: fine while the loan is free, refused once it is not
        agg.borrowWith1(token, 1_000_000e6, address(strat), _data(TestStrategy.Mode.Repay), 0, new address[](0));
        uint256 everything = agg.available(token);
        uint256 fee = agg.quote1(token, everything) - everything;
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.FeeAboveMax.selector, token, fee, 0));
        agg.borrowWith1(token, everything, address(strat), "", 0, new address[](0));
    }

    /// A source reporting absurd numbers (the largest possible liquidity, a fee
    /// of half the largest possible number) must not wrap the aggregator's sums
    /// or stop the honest sources from being used.
    function test_overflow_absurdSourceIsDroppedNotTrusted() public {
        uint256 honest = agg.available(token);
        uint256 honestCost = agg.quote1(token, honest);

        AbsurdAdapter absurd = new AbsurdAdapter(address(agg));
        vm.startPrank(owner);
        agg.addSource(token, address(absurd), address(0xA1), 0);
        agg.addSource(token, address(absurd), address(0xA2), 0);
        vm.stopPrank();

        // its fee on any real amount is above the amount itself: dropped
        assertEq(agg.quote1(token, honest), honestCost);
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(token, honest);
        for (uint256 i; i < legs.length; ++i) assertTrue(legs[i].adapter != address(absurd));
        _honestLoan(honest);

        // asked for more than exists, the answer is still a clean error
        vm.expectRevert();
        agg.quote1(token, type(uint256).max);
    }

    // =========================================================================
    // Griefing
    // =========================================================================

    /// 1 wei sent to an empty lender makes it look like a source, and every
    /// lender in a loan costs gas. The owner's minimum-liquidity setting ends it.
    function test_grief_dustDonationAddsALeg_untilMinLiquidityIsSet() public {
        address emptyMorpho = deployCode("Morpho.sol:Morpho", abi.encode(owner));
        _add(address(morphoAdapter), emptyMorpho);
        uint256 amount = agg.available(token);
        (FlashAggregator.Leg[] memory legs,) = agg.plan1(token, amount);
        uint256 legsBefore = legs.length;

        vm.prank(mallory);
        usdc.mint(emptyMorpho, 1); // the attack: 1 wei

        (legs,) = agg.plan1(token, amount + 1);
        assertEq(legs.length, legsBefore + 1, "the dust became a leg");
        _honestLoan(amount + 1); // annoying, but the loan still works

        uint256 withDust = agg.available(token);
        vm.prank(owner);
        agg.setMinLiquidity(token, 100e6);
        assertEq(agg.minLiquidity(token), 100e6);
        assertEq(agg.available(token), withDust - 1, "dust no longer counted");
        (legs,) = agg.plan1(token, withDust - 1);
        assertEq(legs.length, legsBefore);
        _honestLoan(withDust - 1);
    }

    function test_grief_strayFundsEverywhereChangeNothing() public {
        address[9] memory places = [
            address(agg),
            address(v2),
            address(v3),
            address(v4),
            address(bal2),
            address(bal3),
            address(aave),
            address(erc3156),
            address(morphoAdapter)
        ];
        for (uint256 i; i < places.length; ++i) usdc.mint(places[i], 777e6 + i);

        uint256 everything = agg.available(token);
        _honestLoan(everything);
        _honestLoan(123_456_789);

        // every stray token is exactly where it was put, and the owner can collect it
        for (uint256 i; i < places.length; ++i) {
            uint256 dust = places[i] == address(aave) ? 2 : 0;
            assertGe(usdc.balanceOf(places[i]), 777e6 + i);
            assertLe(usdc.balanceOf(places[i]), 777e6 + i + dust);
        }
        vm.startPrank(owner);
        agg.rescue(token, owner, 777e6);
        for (uint256 i = 1; i < places.length; ++i) BaseAdapter(places[i]).rescue(token, owner, 777e6 + i);
        vm.stopPrank();
        assertEq(usdc.balanceOf(owner), 777e6 * 9 + 36);
    }

    function test_grief_forcedEthChangesNothing() public {
        vm.deal(address(this), 10 ether);
        new ForceSend{value: 1 ether}(payable(address(agg)));
        new ForceSend{value: 1 ether}(payable(address(v2)));
        new ForceSend{value: 1 ether}(payable(address(morphoAdapter)));

        _honestLoan(1_000_000e6);

        // native mode too: forced ETH can neither pay a strategy's debt nor get lost
        address pair = _v2Pair(address(weth1), 50 ether);
        _addV2(address(weth1), pair);
        uint256 fee = agg.quote1(address(0), 10 ether) - 10 ether;
        _fundStrategy(address(0), fee);
        vm.expectRevert(
            abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, address(0), 11 ether + fee - 1, 11 ether + fee)
        );
        agg.borrow1(address(0), 10 ether, address(strat), _data(TestStrategy.Mode.Short));

        agg.borrow1(address(0), 10 ether, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(address(agg).balance, 1 ether, "forced ETH untouched");
        assertEq(address(v2).balance, 1 ether);
    }

    /// Donating to a pair, with or without sync(), never breaks a loan from it.
    function test_grief_donatingToAPair() public {
        usdc.mint(pairU, 50_000e6); // unsynced: balance above reserves
        uint256 everything = agg.available(token);
        _honestLoan(everything);

        usdc.mint(pairU, 50_000e6);
        ISync(pairU).sync(); // synced: the gift is now lendable
        assertGt(agg.available(token), everything);
        _honestLoan(agg.available(token));
    }

    /// A failed loan leaves nothing behind: the next one works.
    function test_grief_failedLoansLeaveNoState() public {
        for (uint256 i; i < 3; ++i) {
            TestStrategy.Mode mode = [TestStrategy.Mode.Keep, TestStrategy.Mode.Short, TestStrategy.Mode.Reenter][i];
            // called the way a contract with try/catch would, so the failure is swallowed
            (bool ok,) = address(evil).call(
                abi.encodeCall(
                    evil.run, (address(agg), One.borrowCall(token, 1000e6, address(strat), _data(mode)))
                )
            );
            assertTrue(ok);
        }
        _honestLoan(agg.available(token));
        vm.prank(owner);
        agg.setMinLiquidity(token, 0); // would revert with Busy if a loan were stuck open
    }

    /// A lender that calls back twice gets nothing for the second call.
    function test_attack_lenderCallingBackTwice() public {
        MockERC20 other = new MockERC20("OTHER", 18);
        DoubleCallbackLender twice = new DoubleCallbackLender();
        other.mint(address(twice), 1000e18);
        vm.startPrank(owner);
        agg.addToken(address(other), false);
        agg.addSource(address(other), address(morphoAdapter), address(twice), 0);
        vm.stopPrank();

        agg.borrow1(address(other), 400e18, address(strat), _data(TestStrategy.Mode.Repay));

        assertFalse(twice.secondCallOk());
        assertEq(
            twice.secondCallRevert(), abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(twice))
        );
        assertEq(other.balanceOf(address(twice)), 1000e18);
        assertEq(other.balanceOf(address(agg)) + other.balanceOf(address(morphoAdapter)), 0);
    }

    // =========================================================================
    // A token that runs code on every transfer (ERC-777 style hooks)
    // =========================================================================

    /// Tokens are registered by the owner, but assume one turns out to call an
    /// attacker on every transfer. That gives the attacker a turn at moments a
    /// strategy never gets: while a lender's callback is still awaited.
    function test_attack_tokenWithTransferHooks() public {
        HookToken hook = new HookToken();
        address pair = _v2Pair(address(hook), 1000e18);
        hook.mint(morpho, 500e18);
        UniswapV2Adapter v2_ = v2;
        vm.startPrank(owner);
        agg.addToken(address(hook), false);
        agg.addSource(address(hook), address(morphoAdapter), morpho, 0);
        agg.addSource(address(hook), address(v2_), pair, 0);
        vm.stopPrank();

        uint256 amount = 900e18; // Morpho, then the pair
        (FlashAggregator.Leg[] memory legs, uint256 fee) = agg.plan1(address(hook), amount);
        assertEq(legs.length, 2);
        bytes memory stratData = _data(TestStrategy.Mode.Repay);
        hook.mint(address(strat), fee);

        // the exact context the aggregator is waiting for from each leg
        FlashAggregator.Loan memory loan =
            FlashAggregator.Loan(
            address(this), address(strat), One.a(address(hook)), One.u(amount), One.u(fee), legs, stratData
        );
        bytes[5] memory payloads = [
            abi.encodeCall(agg.onLoan, (mallory, abi.encode(uint256(0), loan))),
            abi.encodeCall(agg.onLoan, (mallory, abi.encode(uint256(1), loan))),
            One.borrowCall(address(hook), 1e18, address(strat), stratData),
            abi.encodeWithSignature("removeSource(address,address)", address(hook), pair),
            abi.encodeWithSignature("rescue(address,address,uint256)", address(hook), mallory, 1)
        ];

        for (uint256 i; i < payloads.length; ++i) {
            uint256 snap = vm.snapshotState();
            hook.setHook(address(agg), payloads[i]);
            agg.borrow1(address(hook), amount, address(strat), stratData);

            assertGt(hook.hookCalls(), 5, "the hook ran on every transfer");
            assertEq(hook.hooksThatSucceeded(), 0, "a hook call got through");
            assertEq(hook.balanceOf(morpho), 500e18, "lender whole");
            assertEq(hook.balanceOf(pair), 1000e18 + legs[1].fee, "lender whole + fee");
            assertEq(hook.balanceOf(address(agg)), 0);
            assertEq(hook.balanceOf(mallory), 0);
            if (i < 2) {
                // right context, right moment, wrong caller
                assertGt(
                    hook.hooksRevertedWith(
                        abi.encodeWithSelector(
                            FlashAggregator.NotAdapter.selector, address(hook), legs[i].adapter
                        )
                    ),
                    0,
                    "the open window was never probed"
                );
            }
            vm.revertToState(snap);
        }

        // and against the adapters' own callbacks
        hook.setHook(
            address(morphoAdapter),
            abi.encodeWithSignature("onMorphoFlashLoan(uint256,bytes)", 1, abi.encode(address(hook), 1, 0, bytes("")))
        );
        agg.borrow1(address(hook), amount, address(strat), stratData);
        assertEq(hook.hooksThatSucceeded(), 0);
        assertEq(
            hook.hooksRevertedWith(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(hook))),
            hook.hookCalls()
        );
    }
}

interface IPairTokens {
    function token0() external view returns (address);
}
