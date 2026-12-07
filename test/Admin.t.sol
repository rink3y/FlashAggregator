// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";
import {MockERC20} from "./mocks/Tokens.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {One, OneLoanStrategy} from "./mocks/One.sol";

using One for FlashAggregator;

/// Everything the owner can do, and that nobody else can.
contract AdminTest is Base {
    address internal pairA;
    address internal pairB;
    address internal pairC;
    address internal pool;

    function setUp() public override {
        super.setUp();
        pairA = _v2Pair(address(usdc), 100_000e6);
        pairB = _v2Pair(address(usdc), 200_000e6);
        pairC = _v2Pair(address(usdc), 300_000e6);
        (pool,) = _v3Pool(address(usdc), 500, 400_000e6);
    }

    function test_startsEmpty_nothingHardcoded() public {
        FlashAggregator fresh = new FlashAggregator(owner);
        assertEq(fresh.tokens().length, 0);
        assertEq(fresh.owner(), owner);
    }

    function test_onlyOwnerManagesTheRegistry() public {
        vm.startPrank(alice);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.addToken(address(1), false);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.removeToken(address(usdc));
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.addSource(address(usdc), address(v2), pairA, 0);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.addSources(new address[](0), new address[](0), new address[](0), new uint96[](0));
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.removeSource(address(usdc), pairA);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.rescue(address(usdc), alice, 1);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.transferOwnership(alice);
        vm.stopPrank();
    }

    function test_addToken() public {
        MockERC20 dai = new MockERC20("DAI", 18);
        vm.startPrank(owner);
        agg.addToken(address(dai), false);
        assertTrue(agg.isToken(address(dai)));
        assertFalse(agg.isWrappedNative(address(dai)));
        assertTrue(agg.isWrappedNative(address(weth1)));
        assertEq(agg.tokens().length, 5);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.TokenExists.selector, address(dai)));
        agg.addToken(address(dai), false);
        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        agg.addToken(address(0), true);
        vm.stopPrank();
    }

    function test_addSource_checksTheLenderOnChain() public {
        vm.startPrank(owner);

        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.UnknownToken.selector, address(this)));
        agg.addSource(address(this), address(v2), pairA, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, alice, "no contract at address"));
        agg.addSource(address(usdc), address(v2), alice, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pool, "not a V2 pair"));
        agg.addSource(address(usdc), address(v2), pool, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pairA, "not a V3 pool"));
        agg.addSource(address(usdc), address(v3), pairA, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pairA, "pair does not hold this token"));
        agg.addSource(address(weth1), address(v2), pairA, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pool, "pool does not hold this token"));
        agg.addSource(address(weth1), address(v3), pool, 0);

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.BadSource.selector, pairA, "fee must be below 1000000 ppm"));
        agg.addSource(address(usdc), address(v2), pairA, 1_000_000);

        agg.addSource(address(usdc), address(v2), pairA, 0);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.SourceExists.selector, address(usdc), pairA));
        agg.addSource(address(usdc), address(v2), pairA, 0);

        vm.stopPrank();
    }

    function test_addSource_rejectsAdaptersOfAnotherAggregator() public {
        FlashAggregator other = new FlashAggregator(owner);
        UniswapV2Adapter foreign = new UniswapV2Adapter(address(other));
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.BadAdapter.selector, address(foreign)));
        agg.addSource(address(usdc), address(foreign), pairA, 0);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.BadAdapter.selector, alice));
        agg.addSource(address(usdc), alice, pairA, 0);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.BadAdapter.selector, address(usdc)));
        agg.addSource(address(usdc), address(usdc), pairA, 0);
        vm.stopPrank();
    }

    function test_addSource_storesWhatTheAdapterPrepared() public {
        vm.startPrank(owner);
        agg.addSource(address(usdc), address(v2), pairA, 0); // default 0.30%
        agg.addSource(address(usdc), address(v2), pairB, 2500); // a 0.25% fork
        agg.addSource(address(usdc), address(v3), pool, 0); // fee read from the pool
        vm.stopPrank();

        FlashAggregator.Source[] memory list = agg.sources(address(usdc));
        assertEq(list.length, 3);
        assertEq(list[0].lender, pairA);
        assertEq(list[0].adapter, address(v2));
        assertEq(list[0].param & 0xFFFFFF, 3000);
        assertEq(list[1].param & 0xFFFFFF, 2500);
        assertEq(list[2].param & 0xFFFFFF, 0, "V3: no fixed fee stored, it is read from the pool for every loan");
        assertEq(v3.feeOn(pool, address(usdc), list[2].param, 1_000_000), 500, "0.05%, from the pool");
        assertEq(agg.sourceCount(address(usdc)), 3);
    }

    function test_addSources_batch() public {
        address[] memory t = new address[](3);
        address[] memory a = new address[](3);
        address[] memory l = new address[](3);
        uint96[] memory p = new uint96[](3);
        (t[0], t[1], t[2]) = (address(usdc), address(usdc), address(usdc));
        (a[0], a[1], a[2]) = (address(v2), address(v2), address(v3));
        (l[0], l[1], l[2]) = (pairA, pairB, pool);

        vm.startPrank(owner);
        agg.addSources(t, a, l, p);
        assertEq(agg.sourceCount(address(usdc)), 3);

        vm.expectRevert(FlashAggregator.LengthMismatch.selector);
        agg.addSources(t, a, l, new uint96[](2));
        vm.stopPrank();
    }

    function test_removeSource_keepsTheRestBorrowable() public {
        vm.startPrank(owner);
        agg.addSource(address(usdc), address(v2), pairA, 0);
        agg.addSource(address(usdc), address(v2), pairB, 0);
        agg.addSource(address(usdc), address(v2), pairC, 0);

        agg.removeSource(address(usdc), pairA); // first: last one moves into its slot
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.SourceNotFound.selector, address(usdc), pairA));
        agg.removeSource(address(usdc), pairA);

        agg.removeSource(address(usdc), pairC); // the moved one is still found
        FlashAggregator.Source[] memory list = agg.sources(address(usdc));
        assertEq(list.length, 1);
        assertEq(list[0].lender, pairB);
        vm.stopPrank();

        assertEq(agg.available(address(usdc)), 199_800e6);
        _addV2(address(usdc), pairA); // and a removed one can come back
        assertEq(agg.sourceCount(address(usdc)), 2);
    }

    function test_removeToken_dropsItsSources() public {
        _addV2(address(usdc), pairA);
        _addV2(address(usdc), pairB);

        vm.prank(owner);
        agg.removeToken(address(usdc));

        assertFalse(agg.isToken(address(usdc)));
        assertEq(agg.sourceCount(address(usdc)), 0);
        assertEq(agg.tokens().length, 3);
        vm.expectRevert(abi.encodeWithSelector(FlashAggregator.UnknownToken.selector, address(usdc)));
        agg.borrow1(address(usdc), 1, address(strat), "");

        // re-adding starts clean, and the old lenders can be registered again
        vm.prank(owner);
        agg.addToken(address(usdc), false);
        assertEq(agg.sourceCount(address(usdc)), 0);
        _addV2(address(usdc), pairA);
        assertEq(agg.available(address(usdc)), 99_900e6);
    }

    function test_ownershipIsTwoStep() public {
        vm.prank(owner);
        agg.transferOwnership(alice);
        assertEq(agg.owner(), owner, "nothing changes until accepted");

        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.acceptOwnership();

        vm.prank(alice);
        agg.acceptOwnership();
        assertEq(agg.owner(), alice);
        assertEq(agg.pendingOwner(), address(0));

        vm.prank(owner);
        vm.expectRevert(FlashAggregator.NotOwner.selector);
        agg.addToken(address(1), false);
    }

    function test_rescue() public {
        usdc.mint(address(agg), 500e6);
        usdt.mint(address(agg), 700e6);
        vm.deal(address(agg), 3 ether);

        vm.startPrank(owner);
        agg.rescue(address(usdc), alice, 500e6);
        agg.rescue(address(usdt), alice, 700e6);
        agg.rescue(address(0), alice, 3 ether);
        vm.expectRevert(FlashAggregator.ZeroAddress.selector);
        agg.rescue(address(usdc), address(0), 1);
        vm.stopPrank();

        assertEq(usdc.balanceOf(alice), 500e6);
        assertEq(usdt.balanceOf(alice), 700e6);
        assertEq(alice.balance, 3 ether);
    }

    function test_adapterRescue_onlyAggregatorOwner() public {
        usdc.mint(address(v2), 42e6);
        vm.prank(alice);
        vm.expectRevert(BaseAdapter.NotCoreOwner.selector);
        v2.rescue(address(usdc), alice, 42e6);

        vm.prank(owner);
        v2.rescue(address(usdc), alice, 42e6);
        assertEq(usdc.balanceOf(alice), 42e6);
    }

    function test_registryIsFrozenWhileALoanRuns() public {
        _addV2(address(usdc), pairA);
        usdc.mint(address(strat), 1000e6);
        // the strategy (not the owner) can't do it anyway; prove the lock itself
        // by making the owner's call come from inside the loan
        vm.prank(owner);
        agg.transferOwnership(address(strat));
        vm.prank(address(strat));
        agg.acceptOwnership();

        bytes memory call = abi.encodeWithSelector(agg.removeSource.selector, address(usdc), pairA);
        agg.borrow1(address(usdc), 1000e6, address(strat), abi.encode(TestStrategy.Mode.Probe, address(agg), call));
        assertEq(strat.probeRevert(), abi.encodeWithSelector(FlashAggregator.Busy.selector));
    }
}
