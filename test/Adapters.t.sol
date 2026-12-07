// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Protocols, IBalancerVaultLike, IFeesCollectorLike} from "./Protocols.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {MockAavePool, MockAToken, MockMoolah} from "./mocks/Lenders.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {One, OneLoanStrategy} from "./mocks/One.sol";

using One for FlashAggregator;


/// Every other adapter.
///   Real published bytecode: Uniswap V4 PoolManager, Balancer V2 Vault, Morpho Blue.
///   Mocks written from the protocol source: Aave V3, ERC-3156, Balancer V3.
contract AdaptersTest is Protocols {
    function _roundTrip(address lender, address holder, uint256 amount, uint256 expectedFee) internal {
        uint256 before = usdc.balanceOf(holder);
        assertEq(agg.quote1(token, amount), amount + expectedFee, "quote");
        _fundStrategy(token, expectedFee);

        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.balanceDuringLoan(), amount + expectedFee, "strategy got the loan");
        assertEq(usdc.balanceOf(address(strat)), 0, "strategy paid exactly the fee");
        assertEq(usdc.balanceOf(holder), before + expectedFee, "lender made whole + fee");
        assertEq(usdc.balanceOf(address(agg)), 0, "aggregator keeps nothing");
        lender;
    }

    // =========================================================================
    // Uniswap V4 (real PoolManager; needs a Cancun EVM)
    // =========================================================================

    function test_uniswapV4() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        _add(address(v4), manager);
        assertEq(agg.available(token), 1_500_000e6);
        _roundTrip(manager, manager, 1_500_000e6, 0);
        assertEq(usdc.balanceOf(address(v4)), 0);
    }

    function test_uniswapV4_strategyCannotLeaveTheManagerUnsettled() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        _add(address(v4), manager);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.StrategyDidNotRepay.selector, address(usdc), 0, 1000e6));
        agg.borrow1(token, 1000e6, address(strat), _data(TestStrategy.Mode.Keep));
    }

    // =========================================================================
    // Balancer V2 (real Vault)
    // =========================================================================

    function test_balancerV2_free() public {
        _add(address(bal2), vault2);
        assertEq(agg.available(token), 2_000_000e6);
        _roundTrip(vault2, vault2, 2_000_000e6, 0);
    }

    function test_balancerV2_withProtocolFee() public {
        _add(address(bal2), vault2);
        IFeesCollectorLike(IBalancerVaultLike(vault2).getProtocolFeesCollector()).setFlashLoanFeePercentage(3e14); // 0.03%

        // the Vault forwards the fee to its collector, so the Vault itself ends flat
        uint256 amount = 1_234_567_891;
        uint256 fee = (amount * 3e14 + 1e18 - 1) / 1e18;
        address collector = IBalancerVaultLike(vault2).getProtocolFeesCollector();
        _roundTrip(vault2, collector, amount, fee);
        assertEq(usdc.balanceOf(vault2), 2_000_000e6);
    }

    function test_balancerV2_rejectsNonVault() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseAdapter.BadSource.selector, address(usdc), "not a Balancer V2 vault")
        );
        agg.addSource(token, address(bal2), address(usdc), 0);
    }

    // =========================================================================
    // Morpho Blue (real contract)
    // =========================================================================

    function test_morpho() public {
        _add(address(morphoAdapter), morpho);
        assertEq(agg.available(token), 3_000_000e6);
        _roundTrip(morpho, morpho, 3_000_000e6, 0);
        assertEq(usdc.balanceOf(address(morphoAdapter)), 0);
    }

    function test_morpho_usdtStyleToken() public {
        // the repayment is pulled with transferFrom, so this exercises forceApprove
        usdt.mint(morpho, 1_000_000e6);
        vm.prank(owner);
        agg.addSource(address(usdt), address(morphoAdapter), morpho, 0);

        for (uint256 i; i < 2; ++i) {
            agg.borrow1(address(usdt), 400_000e6, address(strat), _data(TestStrategy.Mode.Repay));
        }
        assertEq(usdt.balanceOf(morpho), 1_000_000e6);
        assertEq(usdt.balanceOf(address(strat)), 0);
    }

    // =========================================================================
    // Lista Moolah (a Morpho fork that renamed the callback)
    // =========================================================================

    function test_moolah() public {
        address moolah = address(new MockMoolah());
        usdc.mint(moolah, 2_000_000e6);
        _add(address(morphoAdapter), moolah);
        assertEq(agg.available(token), 2_000_000e6);
        _roundTrip(moolah, moolah, 2_000_000e6, 0);
        assertEq(usdc.balanceOf(address(morphoAdapter)), 0);
        assertEq(usdc.allowance(address(morphoAdapter), moolah), 0, "no approval left");
    }

    function test_moolah_callbackFromAStrangerIsRefused() public {
        bytes memory payload = abi.encode(token, uint256(1000e6), uint256(0), bytes(""));
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.UnexpectedCallback.selector, address(this)));
        morphoAdapter.onMoolahFlashLoan(1000e6, payload);
    }

    // =========================================================================
    // Aave V3 (mock of FlashLoanLogic)
    // =========================================================================

    function test_aaveV3() public {
        _add(address(aave), address(aavePool));
        address aToken = aavePool.getReserveData(token).aTokenAddress;
        assertEq(agg.available(token), 4_000_000e6);
        _roundTrip(address(aavePool), aToken, 1_000_000e6, 500e6); // 0.05%
        assertEq(usdc.balanceOf(address(aave)), 0);
    }

    function test_aaveV3_oddAmountsRoundInTheLendersFavour() public {
        _add(address(aave), address(aavePool));
        address aToken = aavePool.getReserveData(token).aTokenAddress;
        // 0.05% of 1001 = 0.5005 -> Aave rounds half-up to 1, we plan ceil = 1
        uint256 planned = agg.quote1(token, 1001) - 1001;
        assertEq(planned, 1);
        _fundStrategy(token, planned);
        agg.borrow1(token, 1001, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(aToken), 4_000_000e6 + 1);

        // 0.05% of 999 = 0.4995 -> Aave charges 0, we planned 1: the spare wei
        // stays in the adapter, where the owner can collect it
        planned = agg.quote1(token, 999) - 999;
        assertEq(planned, 1);
        _fundStrategy(token, planned);
        agg.borrow1(token, 999, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(aToken), 4_000_000e6 + 1);
        assertEq(usdc.balanceOf(address(aave)), 1);
    }

    function test_aaveV3_reserveThatCannotFlashLendsNothing() public {
        _add(address(aave), address(aavePool));
        aavePool.setConfig(token, true, true, true); // paused
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, true, false, false); // flash loans disabled
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, false, false, true); // inactive
        assertEq(agg.available(token), 0);
        aavePool.setConfig(token, true, false, true);
        assertEq(agg.available(token), 4_000_000e6);
    }

    function test_aaveV3_premiumRaisedAfterPlanningIsCaught() public {
        _add(address(aave), address(aavePool));
        vm.mockCall(address(aavePool), abi.encodeWithSignature("FLASHLOAN_PREMIUM_TOTAL()"), abi.encode(uint128(1)));
        // the adapter plans with 0.01% but the pool charges 0.05%
        _fundStrategy(token, 1000e6);
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.FeeTooHigh.selector, 500e6, 100e6));
        agg.borrow1(token, 1_000_000e6, address(strat), _data(TestStrategy.Mode.Repay));
    }

    /// A reserve nobody supplied to cannot flash-lend in real Aave, whatever
    /// sits in its aToken — so a 1 wei gift must not turn it into a source.
    function test_aaveV3_tokensSentToAnEmptyReserveAreNotLendable() public {
        MockAavePool empty = new MockAavePool();
        address aToken = empty.initReserve(token);
        _add(address(aave), address(empty));
        assertEq(agg.available(token), 0);

        usdc.mint(aToken, 1); // the gift
        assertEq(agg.available(token), 0, "still nothing to lend");

        MockAToken(aToken).supplied(500e6); // real suppliers: lendable up to what they supplied
        usdc.mint(aToken, 800e6);
        assertEq(agg.available(token), 500e6);
    }

    /// Found on mainnet: current Aave keeps its own count of the reserve, a
    /// little below the aToken's real balance, and panics above it.
    function test_aaveV3_newerVersionsLendOnlyTheirCountedBalance() public {
        _add(address(aave), address(aavePool));
        aavePool.setVirtualBalance(token, 4_000_000e6 - 501);
        assertEq(agg.available(token), 4_000_000e6 - 501);

        uint256 amount = agg.available(token);
        uint256 fee = agg.quote1(token, amount) - amount;
        _fundStrategy(token, fee);
        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));
        assertEq(usdc.balanceOf(address(strat)), 0);
    }

    function test_aaveV3_rejectsUnknownReserve() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseAdapter.BadSource.selector, address(aavePool), "pool has no reserve for this token"
            )
        );
        agg.addSource(address(weth1), address(aave), address(aavePool), 0);
    }

    // =========================================================================
    // ERC-3156 (the EIP's reference lender)
    // =========================================================================

    function test_erc3156() public {
        _add(address(erc3156), address(lender3156));
        assertEq(agg.available(token), 800_000e6);
        _roundTrip(address(lender3156), address(lender3156), 800_000e6, 720e6); // 0.09%
        assertEq(usdc.balanceOf(address(erc3156)), 0);
    }

    function test_erc3156_unlimitedLenderIsCapped() public {
        // a flash-mint style lender reports a practically unlimited amount
        _add(address(erc3156), address(lender3156));
        vm.mockCall(
            address(lender3156),
            abi.encodeWithSignature("maxFlashLoan(address)", token),
            abi.encode(type(uint256).max - 1e30)
        );
        assertEq(agg.available(token), type(uint128).max);
        assertEq(agg.quote1(token, 100_000e6), 100_000e6 + 90e6);
    }

    function test_erc3156_unsupportedTokenLendsNothing() public {
        vm.prank(owner);
        agg.addSource(address(weth1), address(erc3156), address(lender3156), 0);
        assertEq(agg.available(address(weth1)), 0);
    }

    // =========================================================================
    // Balancer V3 (mock of the Vault's unlock / sendTo / settle)
    // =========================================================================

    function test_balancerV3() public {
        _add(address(bal3), address(vault3));
        assertEq(agg.available(token), 1_200_000e6);
        _roundTrip(address(vault3), address(vault3), 1_200_000e6, 0);
        assertEq(vault3.getReservesOf(token), 1_200_000e6, "vault's own books are back to where they were");
        assertFalse(vault3.isUnlocked());
    }

    // =========================================================================
    // Every protocol in one loan
    // =========================================================================

    function test_oneLoanAcrossEveryProtocol() public {
        address pair = _v2Pair(token, 600_000e6);
        (address pool, uint256 heldV3) = _v3Pool(token, 100, 500_000e6);
        _addV2(token, pair);
        _addV3(token, pool);
        _add(address(aave), address(aavePool));
        _add(address(erc3156), address(lender3156));
        _add(address(bal2), vault2);
        _add(address(bal3), address(vault3));
        _add(address(morphoAdapter), morpho);
        if (manager != address(0)) _add(address(v4), manager);

        uint256 amount = agg.available(token);
        (FlashAggregator.Leg[] memory legs, uint256 totalFee) = agg.plan1(token, amount);
        assertEq(legs.length, manager != address(0) ? 8 : 7);

        // free sources first (largest first), then by price:
        // V3 0.01% < Aave 0.05% < ERC-3156 0.09% < V2 0.30%
        uint256 n = legs.length;
        assertEq(legs[0].lender, morpho);
        assertEq(legs[1].lender, vault2);
        assertEq(legs[n - 4].lender, pool);
        assertEq(legs[n - 3].lender, address(aavePool));
        assertEq(legs[n - 2].lender, address(lender3156));
        assertEq(legs[n - 1].lender, pair);
        for (uint256 i; i + 4 < n; ++i) assertEq(legs[i].fee, 0);

        uint256 lendersBefore = _totalHeld(pair, pool);
        assertEq(amount, lendersBefore - heldV3 - 600_000e6 + (heldV3 * 999) / 1000 + 599_400e6);

        _fundStrategy(token, totalFee);
        agg.borrow1(token, amount, address(strat), _data(TestStrategy.Mode.Repay));

        assertEq(strat.balanceDuringLoan(), amount + totalFee, "the whole book was in hand at once");
        assertEq(usdc.balanceOf(address(strat)), 0);
        assertEq(usdc.balanceOf(address(agg)), 0);
        assertEq(_totalHeld(pair, pool), lendersBefore + totalFee, "every lender whole, fees paid");
    }

    function _totalHeld(address pair, address pool) internal view returns (uint256 sum) {
        sum = usdc.balanceOf(pair) + usdc.balanceOf(pool) + usdc.balanceOf(vault2) + usdc.balanceOf(morpho)
            + usdc.balanceOf(address(vault3)) + usdc.balanceOf(address(lender3156))
            + usdc.balanceOf(aavePool.getReserveData(token).aTokenAddress);
        if (manager != address(0)) sum += usdc.balanceOf(manager);
    }
}
