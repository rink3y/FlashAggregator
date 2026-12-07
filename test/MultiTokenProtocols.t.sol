// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {Protocols, IPoolManagerLike} from "./Protocols.t.sol";
import {Several} from "./Several.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {MockAToken} from "./mocks/Lenders.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {One} from "./mocks/One.sol";

using One for FlashAggregator;

/// Several tokens in one loan, through the lenders that keep every token at
/// one address: the real Balancer V2 Vault, Morpho Blue and Uniswap V4
/// PoolManager, and models of Aave V3, Balancer V3 and an ERC-3156 lender.
/// Each of them holds USDC and WETH1 here and is registered for both.
contract MultiTokenProtocolsTest is Protocols, Several {
    address internal w1;
    address internal aUsdc;
    address internal aWeth;
    address[] internal lenders;
    address[] internal lenderAdapters;

    function setUp() public override(Protocols, Base) {
        Protocols.setUp();
        w1 = address(weth1);

        _depositBalancerV2(w1, 500 ether);
        _give(w1, morpho, 300 ether);
        if (manager != address(0)) IPoolManagerLike(manager).unlock(abi.encode(w1, uint256(200 ether)));
        _give(w1, address(vault3), 150 ether);
        vault3.donate(w1);
        aUsdc = _aToken();
        aWeth = aavePool.initReserve(w1);
        _give(w1, aWeth, 400 ether);
        MockAToken(aWeth).supplied(400 ether);
        lender3156.support(w1);
        _give(w1, address(lender3156), 100 ether);

        lenders = [vault2, morpho, address(vault3), address(aavePool), address(lender3156)];
        lenderAdapters =
            [address(bal2), address(morphoAdapter), address(bal3), address(aave), address(erc3156)];
        if (manager != address(0)) {
            lenders.push(manager);
            lenderAdapters.push(address(v4));
        }
    }

    function _register(uint256 i) internal {
        vm.startPrank(owner);
        agg.addSource(token, lenderAdapters[i], lenders[i], 0);
        agg.addSource(w1, lenderAdapters[i], lenders[i], 0);
        vm.stopPrank();
    }

    function _unregister(uint256 i) internal {
        vm.startPrank(owner);
        agg.removeSource(token, lenders[i]);
        agg.removeSource(w1, lenders[i]);
        vm.stopPrank();
    }

    function _holder(address lender, address t) internal view override returns (address) {
        if (lender == address(aavePool)) return t == token ? aUsdc : aWeth;
        return lender;
    }

    // Aave rounds its premium to the nearest unit, we plan it rounded up.
    function _slack(address lender) internal view override returns (uint256) {
        return lender == address(aavePool) ? 1 : 0;
    }

    /// A lender that holds both tokens lends one of them per loan: whichever
    /// is asked for first.
    function test_everySharedLender_lendsOneTokenPerLoan() public {
        for (uint256 i; i < lenders.length; ++i) {
            _register(i);
            // each token on its own, and each in a loan of its own, is fine
            _loan(One.a(token), One.u(10_000e6), _none());
            _loan(One.a(w1), One.u(10 ether), _none());

            vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, w1, 10 ether, 0));
            agg.plan(_l(token, w1), _n(10_000e6, 10 ether));
            vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, token, 10_000e6, 0));
            agg.plan(_l(w1, token), _n(10 ether, 10_000e6));
            // native ETH is WETH1 here, so it competes for the lender just the same
            vm.expectRevert(abi.encodeWithSelector(FlashAggregator.NotEnoughLiquidity.selector, address(0), 1 ether, 0));
            agg.plan(_l(token, address(0)), _n(10_000e6, 1 ether));
            _unregister(i);
        }
    }

    function test_twoSharedLenders_oneEach() public {
        for (uint256 i; i + 1 < lenders.length; ++i) {
            _register(i);
            _register(i + 1);
            (FlashAggregator.Leg[] memory legs,) = _loan(_l(token, w1), _n(10_000e6, 10 ether), _none());
            assertEq(legs.length, 2);
            assertTrue(legs[0].lender != legs[1].lender);
            (legs,) = _loan(_l(address(0), token), _n(10 ether, 10_000e6), _none());
            assertEq(legs.length, 2);
            assertEq(strat.lastValue(), 10 ether);
            _unregister(i);
            _unregister(i + 1);
        }
    }

    function test_allSharedLenders_bigLoanOfBoth() public {
        for (uint256 i; i < lenders.length; ++i) _register(i);
        // big enough that each token needs several lenders
        (FlashAggregator.Leg[] memory legs,) = _loan(_l(token, w1), _n(5_000_000e6, 600 ether), _none());
        assertGt(legs.length, 3);
        (legs,) = _loan(_l(w1, token), _n(600 ether, 2_000_000e6), _none());
        assertGt(legs.length, 3);
        _loan(_l(token, address(0)), _n(3_000_000e6, 500 ether), _none());
    }

    /// Why the rule is there. The real Balancer V2 Vault refuses a second
    /// loan while one is open ...
    function test_whyOnce_balancerV2IsLocked() public {
        _register(0);
        address[] memory tokens = One.a(w1);
        bytes memory again = abi.encodeWithSignature(
            "flashLoan(address,address[],uint256[],bytes)", address(strat), tokens, One.u(1 ether), ""
        );
        agg.borrow(One.a(token), One.u(10_000e6), address(strat), abi.encode(TestStrategy.Mode.Probe, vault2, again));
        assertEq(strat.probeRevert(), abi.encodeWithSignature("Error(string)", "BAL#400"));
    }

    /// ... and the real Uniswap V4 PoolManager cannot be unlocked twice.
    function test_whyOnce_uniswapV4IsAlreadyUnlocked() public {
        if (manager == address(0)) {
            vm.skip(true);
            return;
        }
        _register(lenders.length - 1);
        bytes memory again = abi.encodeWithSignature("unlock(bytes)", "");
        agg.borrow(One.a(token), One.u(10_000e6), address(strat), abi.encode(TestStrategy.Mode.Probe, manager, again));
        assertEq(strat.probeRevert(), abi.encodeWithSignature("AlreadyUnlocked()"));
    }
}
