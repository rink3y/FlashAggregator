// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";

import {FlashAggregator} from "../../src/FlashAggregator.sol";
import {BaseAdapter} from "../../src/adapters/BaseAdapter.sol";
import {UniswapV2Adapter} from "../../src/adapters/UniswapV2Adapter.sol";
import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {AlgebraAdapter} from "../../src/adapters/AlgebraAdapter.sol";
import {SolidlyAdapter} from "../../src/adapters/SolidlyAdapter.sol";
import {PancakeInfinityAdapter} from "../../src/adapters/PancakeInfinityAdapter.sol";
import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {BalancerV2Adapter} from "../../src/adapters/BalancerV2Adapter.sol";
import {BalancerV3Adapter} from "../../src/adapters/BalancerV3Adapter.sol";
import {AaveV3Adapter} from "../../src/adapters/AaveV3Adapter.sol";
import {ERC3156Adapter} from "../../src/adapters/ERC3156Adapter.sol";
import {MorphoAdapter} from "../../src/adapters/MorphoAdapter.sol";
import {EulerV2Adapter} from "../../src/adapters/EulerV2Adapter.sol";
import {BancorV3Adapter} from "../../src/adapters/BancorV3Adapter.sol";
import {IFlashStrategy} from "../../src/interfaces/IFlashStrategy.sol";
import {TestStrategy} from "../mocks/TestStrategy.sol";
import {ScriptedStrategy} from "../mocks/Attackers.sol";
import {One, OneLoanStrategy} from "../mocks/One.sol";

using One for FlashAggregator;

interface IERC20Bal {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
}

interface IFlashPoolLike {
    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external;
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function token0() external view returns (address);
}

interface IVaultLike {
    function take(address currency, address to, uint256 amount) external;
}

/// Borrows straight from a pool, without the aggregator, to learn what the
/// pool itself asks for: it records the fee a flash() reports, and for a flash
/// swap it repays exactly what it is told to, so the pool decides if that is
/// enough.
contract DirectBorrower {
    uint256 public reportedFee;
    uint256 private _repay;
    address private _token;

    function flash(address pool, address token, uint256 amount) external returns (uint256) {
        bool is0 = IFlashPoolLike(pool).token0() == token;
        _token = token;
        _repay = type(uint256).max; // pay what the pool reports
        IFlashPoolLike(pool).flash(address(this), is0 ? amount : 0, is0 ? 0 : amount, abi.encode(amount));
        return reportedFee;
    }

    function flashSwap(address pool, address token, uint256 amount, uint256 repay) external {
        bool is0 = IFlashPoolLike(pool).token0() == token;
        _token = token;
        _repay = repay;
        IFlashPoolLike(pool).swap(is0 ? amount : 0, is0 ? 0 : amount, address(this), abi.encode(amount));
    }

    fallback() external {
        uint256 pay = _repay;
        if (pay == type(uint256).max) {
            (uint256 fee0, uint256 fee1, bytes memory data) = abi.decode(msg.data[4:], (uint256, uint256, bytes));
            reportedFee = fee0 + fee1;
            pay = abi.decode(data, (uint256)) + reportedFee;
        }
        (bool ok,) = _token.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, pay));
        require(ok, "direct borrower: transfer failed");
    }
}

/// A strategy that makes one call during its loan and keeps the answer.
contract ProbeStrategy is OneLoanStrategy {
    bool public ok;
    bytes public result;

    function _execute(address, address token, uint256 amount, uint256 fee, bytes calldata data) internal override {
        (address target, bytes memory call) = abi.decode(data, (address, bytes));
        (ok, result) = target.call(call);
        (bool sent,) = token.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, amount + fee));
        require(sent, "repay failed");
    }

    /// Lets a lender it borrows from directly call it back.
    fallback() external {}
}

/// What every live-chain test outside test/fork/Mainnet*.sol shares: a fresh
/// deployment of the aggregator and every adapter on a fork of the chain whose
/// RPC is named, and helpers to borrow from one real lender at a time.
abstract contract ForkHarness is Test {
    // Deployed from, and owned by, addresses nobody else has used: the obvious
    // test addresses hold funds and even code on live chains.
    address internal owner = makeAddr("flashaggregator fork owner");
    address internal alice = makeAddr("flashaggregator fork alice");

    FlashAggregator internal agg;
    TestStrategy internal strat;
    DirectBorrower internal direct;
    address internal v2;
    address internal v3;
    address internal v4;
    address internal algebra;
    address internal infinity;
    address internal bal2;
    address internal bal3;
    address internal aave;
    address internal erc3156;
    address internal morpho;
    address internal euler;
    address[] internal adapters;

    // ---- harness ------------------------------------------------------------

    function _fork(string memory envVar) internal returns (bool) {
        string memory url = vm.envOr(envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return false;
        }
        vm.createSelectFork(url);
        vm.startPrank(makeAddr("flashaggregator fork deployer"));
        agg = new FlashAggregator(owner);
        strat = new TestStrategy(address(agg));
        direct = new DirectBorrower();
        v2 = address(new UniswapV2Adapter(address(agg)));
        v3 = address(new UniswapV3Adapter(address(agg)));
        algebra = address(new AlgebraAdapter(address(agg)));
        infinity = address(new PancakeInfinityAdapter(address(agg)));
        v4 = address(new UniswapV4Adapter(address(agg)));
        bal2 = address(new BalancerV2Adapter(address(agg)));
        bal3 = address(new BalancerV3Adapter(address(agg)));
        aave = address(new AaveV3Adapter(address(agg)));
        erc3156 = address(new ERC3156Adapter(address(agg)));
        morpho = address(new MorphoAdapter(address(agg)));
        euler = address(new EulerV2Adapter(address(agg)));
        vm.stopPrank();
        adapters = [v2, v3, algebra, infinity, v4, bal2, bal3, aave, erc3156, morpho, euler];
        return true;
    }

    function _solidly(address factory) internal returns (address a) {
        vm.prank(makeAddr("flashaggregator fork deployer"));
        a = address(new SolidlyAdapter(address(agg), factory));
        adapters.push(a);
    }

    function _token(address token, bool wrappedNative) internal {
        vm.prank(owner);
        agg.addToken(token, wrappedNative);
    }

    function _add(address token, address adapter, address lender, uint96 param) internal {
        vm.prank(owner);
        agg.addSource(token, adapter, lender, param);
    }

    function _fund(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (token == address(0)) vm.deal(to, to.balance + amount);
        else deal(token, to, IERC20Bal(token).balanceOf(to) + amount);
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : IERC20Bal(token).balanceOf(who);
    }

    /// One loan, with the strategy holding exactly the fee beforehand.
    function _loan(address token, uint256 amount) internal returns (uint256 fee) {
        fee = agg.quote1(token, amount) - amount;
        _fund(token, address(strat), fee);
        uint256 before = _bal(token, address(strat));

        vm.prank(alice);
        agg.borrow1(token, amount, address(strat), abi.encode(TestStrategy.Mode.Repay, address(0), bytes("")));

        assertEq(strat.balanceDuringLoan(), before + amount, "strategy held the whole loan");
        assertEq(_bal(token, address(strat)), before - fee, "strategy paid exactly the quoted fee");
    }

    function _assertNothingLeftBehind(address token) internal view {
        assertEq(address(agg).balance, 0, "aggregator holds no native coin");
        assertEq(IERC20Bal(token).balanceOf(address(agg)), 0, "aggregator holds no tokens");
        for (uint256 i; i < adapters.length; ++i) {
            // Aave rounds its premium to the nearest unit, we plan it rounded up
            assertLe(IERC20Bal(token).balanceOf(adapters[i]), adapters[i] == aave ? 3 : 0, "adapter holds no tokens");
            assertEq(IERC20Bal(token).allowance(address(agg), adapters[i]), 0, "approval left behind");
        }
    }

    /// Registers one source on its own, borrows an odd amount, everything it
    /// has, and 1 wei, and checks the lender never ends up with less.
    function _exercise(string memory name, address token, address adapter, address lender, uint96 param)
        internal
        returns (uint256 max)
    {
        return _exercise(name, token, adapter, lender, param, lender);
    }

    /// `holder` is where the lender keeps the token, when that is not the
    /// lender itself (an Aave aToken, Bancor's vault); address(0) when the
    /// lender creates the money on the spot.
    function _exercise(string memory name, address token, address adapter, address lender, uint96 param, address holder)
        internal
        returns (uint256 max)
    {
        _add(token, adapter, lender, param);
        max = agg.available(token);
        console.log(name, "can lend", max);
        assertGt(max, 0, string.concat(name, ": nothing to lend"));

        uint256 held = holder == address(0) ? 0 : IERC20Bal(token).balanceOf(holder);
        uint256 odd = max > 1_000_003 ? 1_000_003 : max / 2 + 1;
        uint256 fees = _loan(token, odd);
        fees += _loan(token, max);
        fees += _loan(token, 1);
        if (holder != address(0)) {
            assertGe(IERC20Bal(token).balanceOf(holder), held, string.concat(name, ": lender ended with less"));
            assertLe(IERC20Bal(token).balanceOf(holder), held + fees, string.concat(name, ": lender got too much"));
        }
        _assertNothingLeftBehind(token);

        vm.prank(owner);
        agg.removeSource(token, lender);
    }

    /// The fee the adapter plans is the fee the pool itself reports for a flash().
    function _assertFlashFeeIsThePoolsOwn(address adapter, address pool, address token) internal {
        _add(token, adapter, pool, _fixedFee);
        (, uint96 stored,) = _source(token, pool);
        _fund(token, address(direct), 1e24);
        uint256[4] memory amounts = [uint256(1), 999, 1_000_003, IERC20Bal(token).balanceOf(pool) / 3];
        for (uint256 i; i < amounts.length; ++i) {
            uint256 planned = BaseAdapterLike(adapter).feeOn(pool, token, stored, amounts[i]);
            assertEq(planned, direct.flash(pool, token, amounts[i]), "planned fee is not the pool's fee");
        }
        vm.prank(owner);
        agg.removeSource(token, pool);
    }

    /// the param _assertFlashFeeIsThePoolsOwn registers the pool with
    uint96 internal _fixedFee;

    function _aToken(address pool, address token) internal view returns (address a) {
        (, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("getReserveData(address)", token));
        assembly {
            a := mload(add(ret, 288))
        }
    }

    /// The fee the adapter plans for a flash swap is enough for the pool, and
    /// noticeably less is not: the pool rejects a repayment 1% of the fee short.
    function _assertSwapFeeIsTight(address adapter, address pool, address token, uint96 param) internal {
        _add(token, adapter, pool, param);
        (, uint96 stored,) = _source(token, pool);
        _fund(token, address(direct), 1e24);
        uint256 amount = agg.available(token) / 3;
        uint256 fee = BaseAdapterLike(adapter).feeOn(pool, token, stored, amount);
        assertGt(fee, 200, "amount too small to tell");

        direct.flashSwap(pool, token, amount, amount + fee);
        vm.expectRevert();
        direct.flashSwap(pool, token, amount, amount + fee - fee / 100 - 2);
        vm.prank(owner);
        agg.removeSource(token, pool);
    }

    function _source(address token, address lender) internal view returns (address, uint96, address) {
        FlashAggregator.Source[] memory list = agg.sources(token);
        for (uint256 i; i < list.length; ++i) {
            if (list[i].lender == lender) return (list[i].lender, list[i].param, list[i].adapter);
        }
        revert("source not found");
    }

    function _pool(address factory, bytes memory call) internal view returns (address pool) {
        (bool ok, bytes memory ret) = factory.staticcall(call);
        require(ok && ret.length == 32, "factory lookup failed");
        pool = abi.decode(ret, (address));
        require(pool != address(0), "no such pool");
    }

}

interface BaseAdapterLike {
    function feeOn(address lender, address token, uint96 param, uint256 amount) external view returns (uint256);
}
