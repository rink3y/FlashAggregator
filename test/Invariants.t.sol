// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Protocols} from "./Protocols.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {MockERC20, WETH9} from "./mocks/Tokens.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";
import {ScriptedStrategy, ForceSend} from "./mocks/Attackers.sol";
import {One} from "./mocks/One.sol";
import {PancakeInfinityAdapter} from "../src/adapters/PancakeInfinityAdapter.sol";
import {BancorV3Adapter} from "../src/adapters/BancorV3Adapter.sol";
import {
    MockInfinityVault,
    MockBancorVault,
    MockBancorSettings,
    MockBancorNetwork,
    BANCOR_ETH
} from "./mocks/MoreLenders.sol";

interface ISyncable {
    function sync() external;
}

/// The unprivileged world, driven at random by the fuzzer: honest and
/// dishonest borrowers, donors, people forcing ETH in, people calling whatever
/// they can reach. It never uses the owner's key.
contract Handler is Test {
    FlashAggregator public agg;
    TestStrategy public strat;
    ScriptedStrategy public evil;
    MockERC20 public usdc;
    address public weth1;
    address public weth2;

    address[] public adapters; // every adapter
    address[] public holders; // where each USDC lender keeps its USDC
    address[] public callable; // lenders an outsider can aim at an adapter
    address public pair; // a V2 pair, for sync()
    address public aaveAdapter;

    // ---- ghost bookkeeping --------------------------------------------------
    mapping(address => uint256) public donated; // USDC given away to an address
    uint256 public stratFunded; // USDC ever handed to the honest strategy
    uint256 public evilFunded;
    uint256 public forcedEth; // ETH forced onto the aggregator
    uint256 public loansOk;
    uint256 public loansFailed;
    uint256 public scriptedOk;
    uint256 public severalOk; // loans of more than one token
    uint256 public abuseCallsThatSucceeded;
    mapping(bytes4 => uint256) public failedWith; // why loans failed, by error selector

    constructor(
        FlashAggregator agg_,
        TestStrategy strat_,
        MockERC20 usdc_,
        address weth1_,
        address weth2_,
        address[] memory adapters_,
        address[] memory holders_,
        address[] memory callable_,
        address pair_,
        address aaveAdapter_
    ) {
        agg = agg_;
        strat = strat_;
        usdc = usdc_;
        weth1 = weth1_;
        weth2 = weth2_;
        adapters = adapters_;
        holders = holders_;
        callable = callable_;
        pair = pair_;
        aaveAdapter = aaveAdapter_;
        evil = new ScriptedStrategy();
    }

    function _token(uint8 seed) internal view returns (address) {
        uint256 r = seed % 10;
        if (r < 6) return address(usdc);
        if (r < 7) return weth1;
        if (r < 8) return weth2;
        return address(0);
    }

    function _skip(uint256 seed) internal view returns (address[] memory skip) {
        uint256 n = seed % 4; // usually none or a few
        skip = new address[](n);
        for (uint256 i; i < n; ++i) skip[i] = holders[uint256(keccak256(abi.encode(seed, i))) % holders.length];
    }

    function _fundFee(address token, address to, uint256 fee) internal {
        if (fee == 0) return;
        if (token == address(0)) {
            vm.deal(to, to.balance + fee);
        } else if (token == address(usdc)) {
            usdc.mint(to, fee);
            if (to == address(strat)) stratFunded += fee;
            else evilFunded += fee;
        } else {
            vm.deal(address(this), fee);
            WETH9(payable(token)).deposit{value: fee}();
            WETH9(payable(token)).transfer(to, fee);
        }
    }

    /// A loan through the honest-or-not TestStrategy.
    function borrow(uint256 amountSeed, uint8 tokenSeed, uint8 modeSeed, uint256 skipSeed, uint256 maxFeeSeed)
        external
    {
        address token = _token(tokenSeed);
        address[] memory skip = _skip(skipSeed);
        uint256 max;
        try agg.planWith(One.a(token), One.u(1), skip) {} catch {
            return;
        }
        max = agg.available(token);
        if (max == 0) return;
        uint256 amount = bound(amountSeed, 1, max + max / 10); // sometimes more than there is

        uint256 fee;
        try agg.planWith(One.a(token), One.u(amount), skip) returns (FlashAggregator.Leg[] memory, uint256[] memory f) {
            fee = f[0];
        } catch {}
        _fundFee(token, address(strat), fee);

        // mostly honest; sometimes short, keeping the money, re-entering or forging
        uint256 m = modeSeed % 12;
        TestStrategy.Mode mode = m < 8 ? TestStrategy.Mode.Repay : TestStrategy.Mode(m - 7);
        uint256 maxFee = maxFeeSeed % 3 == 0 ? fee / 2 : type(uint256).max;
        bytes memory data = abi.encode(mode, address(0), abi.encode(uint256(0), "x"));

        try agg.borrowWith(One.a(token), One.u(amount), address(strat), data, One.u(maxFee), skip) {
            ++loansOk;
        } catch (bytes memory err) {
            ++loansFailed;
            ++failedWith[bytes4(err)];
        }
    }

    /// A loan of two to four tokens at once (USDC, both WETHs, native ETH), in
    /// any order, through the same honest-or-not strategy.
    function borrowSeveral(uint256 amountSeed, uint8 shape, uint8 modeSeed, uint256 skipSeed) external {
        address[4] memory all = [address(usdc), weth1, weth2, address(0)];
        uint256 n = 2 + shape % 3;
        address[] memory tokens = new address[](n);
        uint256[] memory amounts = new uint256[](n);
        address[] memory skip = _skip(skipSeed);
        for (uint256 i; i < n; ++i) {
            tokens[i] = all[((shape >> 2) + i) % 4];
            uint256 max = agg.available(tokens[i]);
            if (max == 0) return;
            // usually a part of what there is; sometimes more than there is
            uint256 top = shape >= 224 ? max + max / 10 : max / 3 + 1;
            amounts[i] = bound(uint256(keccak256(abi.encode(amountSeed, i))), 1, top);
        }

        uint256[] memory fees = new uint256[](n);
        try agg.planWith(tokens, amounts, skip) returns (FlashAggregator.Leg[] memory, uint256[] memory f) {
            fees = f;
        } catch {}
        for (uint256 i; i < n; ++i) _fundFee(tokens[i], address(strat), fees[i]);

        uint256 m = modeSeed % 12;
        TestStrategy.Mode mode = m < 8 ? TestStrategy.Mode.Repay : TestStrategy.Mode(m - 7);
        bytes memory data = abi.encode(mode, address(0), abi.encode(uint256(0), "x"));

        try agg.borrowWith(tokens, amounts, address(strat), data, new uint256[](0), skip) {
            ++loansOk;
            ++severalOk;
        } catch (bytes memory err) {
            ++loansFailed;
            ++failedWith[bytes4(err)];
        }
    }

    /// A loan through a strategy that first tries everything it can reach, and
    /// then repays in full — so the loan itself should go through, and the
    /// invariants show whether any of the attempts changed anything.
    function borrowAndAbuse(uint256 amountSeed, uint256 abuseSeed) external {
        address token = address(usdc);
        uint256 max = agg.available(token);
        if (max == 0) return;
        uint256 amount = bound(amountSeed, 1, max);
        uint256 fee = agg.quote(One.a(token), One.u(amount))[0] - amount;
        _fundFee(token, address(evil), fee);

        bytes memory payload = abi.encode(token, amount, fee, abi.encode(uint256(0), "ctx"));
        address[] memory one = new address[](1);
        uint256[] memory amt = new uint256[](1);
        one[0] = token;
        amt[0] = bound(abuseSeed, 1, 1_000_000e6);
        address adapter = adapters[abuseSeed % adapters.length];
        address lender = callable[(abuseSeed >> 8) % callable.length];

        ScriptedStrategy.Call[] memory c = new ScriptedStrategy.Call[](11);
        // aim every kind of lender entry point at an adapter
        c[0] = _try(lender, abi.encodeWithSignature("swap(uint256,uint256,address,bytes)", amt[0], 0, adapter, payload));
        c[1] = _try(lender, abi.encodeWithSignature("swap(uint256,uint256,address,bytes)", 0, amt[0], adapter, payload));
        c[2] = _try(lender, abi.encodeWithSignature("flashLoan(address,address[],uint256[],bytes)", adapter, one, amt, payload));
        c[3] = _try(lender, abi.encodeWithSignature("flashLoanSimple(address,address,uint256,bytes,uint16)", adapter, token, amt[0], payload, 0));
        c[4] = _try(lender, abi.encodeWithSignature("flashLoan(address,address,uint256,bytes)", adapter, token, amt[0], payload));
        // call the adapter and the aggregator directly
        c[5] = _try(adapter, abi.encodeWithSignature("onMorphoFlashLoan(uint256,bytes)", amt[0], payload));
        c[6] = _try(adapter, abi.encodeWithSignature("uniswapV3FlashCallback(uint256,uint256,bytes)", 0, 0, payload));
        c[7] = _try(adapter, abi.encodeWithSignature("borrow(address,address,uint96,uint256,uint256,bytes)", lender, token, 0, amt[0], 0, payload));
        c[8] = _try(address(agg), abi.encodeWithSignature("onLoan(address,bytes)", address(evil), abi.encode(uint256(0), "ctx")));
        c[9] = _try(address(agg), abi.encodeWithSignature("rescue(address,address,uint256)", token, address(evil), 1));
        c[10] = ScriptedStrategy.Call(
            token, 0, abi.encodeWithSignature("transfer(address,uint256)", address(agg), amount + fee), true
        );

        uint256 before = evil.count();
        try agg.borrow(One.a(token), One.u(amount), address(evil), abi.encode(c)) {
            ++scriptedOk;
            // attempts 5..9 can never succeed; 0..4 only "succeed" as ordinary
            // calls to a lender that have nothing to do with us (a zero swap)
            for (uint256 i = 5; i < 10; ++i) {
                if (evil.succeeded(before + i)) ++abuseCallsThatSucceeded;
            }
        } catch (bytes memory err) {
            ++loansFailed;
            ++failedWith[bytes4(err)];
        }
    }

    function _try(address target, bytes memory data) internal pure returns (ScriptedStrategy.Call memory) {
        return ScriptedStrategy.Call(target, 0, data, false);
    }

    /// USDC sent to the aggregator, an adapter or a lender, for no reason.
    function donate(uint8 placeSeed, uint256 amount, bool syncPair) external {
        amount = bound(amount, 1, 10_000e6);
        uint256 n = 1 + adapters.length + holders.length;
        uint256 i = placeSeed % n;
        address to = i == 0 ? address(agg) : i <= adapters.length ? adapters[i - 1] : holders[i - 1 - adapters.length];
        usdc.mint(to, amount);
        donated[to] += amount;
        if (syncPair) ISyncable(pair).sync();
    }

    function forceEth(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(this), amount);
        new ForceSend{value: amount}(payable(address(agg)));
        forcedEth += amount;
    }

    /// A stranger calling the aggregator or an adapter with arbitrary bytes.
    function poke(uint8 targetSeed, bytes calldata data) external {
        address target = targetSeed % 3 == 0 ? address(agg) : adapters[targetSeed % adapters.length];
        vm.prank(address(0xBAD));
        (bool ok,) = target.call(data);
        ok;
    }

    function adapterCount() external view returns (uint256) {
        return adapters.length;
    }

    function holderCount() external view returns (uint256) {
        return holders.length;
    }
}

/// Stateful fuzzing: thousands of random sequences of the actions above, with
/// the rules below checked after every single step.
contract InvariantsTest is Protocols {
    Handler internal handler;
    mapping(address => uint256) internal startedWith; // each lender's USDC at the start
    uint256 internal supplyAtStart;
    address[] internal everyone; // every address that may legitimately hold USDC

    // lenders of native ETH itself: one free, one that charges
    MockInfinityVault internal ethVault;
    MockBancorVault internal bancorVault;
    address internal infinityAdapter;
    address internal bancorAdapter;

    function setUp() public override {
        super.setUp();
        _addEverything();

        // native ETH straight from lenders that hold it, next to the WETH books
        ethVault = new MockInfinityVault();
        vm.deal(address(ethVault), 40 ether);
        infinityAdapter = address(new PancakeInfinityAdapter(address(agg)));
        bancorVault = new MockBancorVault();
        MockBancorSettings settings = new MockBancorSettings();
        MockBancorNetwork network = new MockBancorNetwork(bancorVault, settings);
        bancorVault.setNetwork(address(network));
        settings.whitelist(BANCOR_ETH, true);
        settings.setFlashLoanFeePPM(BANCOR_ETH, 1000); // 0.1%, between the WETH pools
        vm.deal(address(bancorVault), 25 ether);
        bancorAdapter =
            address(new BancorV3Adapter(address(agg), address(network), address(bancorVault), address(settings)));
        vm.startPrank(owner);
        agg.addSource(address(0), infinityAdapter, address(ethVault), 0);
        agg.addSource(address(0), bancorAdapter, address(network), 0);
        vm.stopPrank();
        // WETH books, so native mode has something to borrow
        _addV2(address(weth1), _v2Pair(address(weth1), 80 ether));
        _addV2(address(weth2), _v2Pair(address(weth2), 60 ether));
        (address p1,) = _v3Pool(address(weth1), 500, 40e18);
        _addV3(address(weth1), p1);

        address[] memory adapters = new address[](8);
        adapters[0] = address(v2);
        adapters[1] = address(v3);
        adapters[2] = address(v4);
        adapters[3] = address(bal2);
        adapters[4] = address(bal3);
        adapters[5] = address(aave);
        adapters[6] = address(erc3156);
        adapters[7] = address(morphoAdapter);

        uint256 n = manager != address(0) ? 8 : 7;
        address[] memory holders = new address[](n);
        holders[0] = pairU;
        holders[1] = poolU;
        holders[2] = vault2;
        holders[3] = morpho;
        holders[4] = address(vault3);
        holders[5] = address(lender3156);
        holders[6] = _aToken();
        if (n == 8) holders[7] = manager;

        address[] memory callable = new address[](6);
        callable[0] = pairU;
        callable[1] = vault2;
        callable[2] = address(aavePool);
        callable[3] = address(lender3156);
        callable[4] = morpho;
        callable[5] = poolU;

        handler = new Handler(
            agg, strat, usdc, address(weth1), address(weth2), adapters, holders, callable, pairU, address(aave)
        );

        for (uint256 i; i < holders.length; ++i) {
            startedWith[holders[i]] = usdc.balanceOf(holders[i]);
            everyone.push(holders[i]);
        }
        for (uint256 i; i < adapters.length; ++i) everyone.push(adapters[i]);
        everyone.push(address(agg));
        everyone.push(address(strat));
        everyone.push(address(handler.evil()));
        everyone.push(IBalV2(vault2).getProtocolFeesCollector());
        supplyAtStart = usdc.totalSupply();

        targetContract(address(handler));
    }

    /// The aggregator holds exactly what was donated to it. Not a wei less
    /// (nobody took anything) and not a wei more (it keeps nothing from loans).
    function invariant_aggregatorHoldsExactlyItsDonations() public view {
        assertEq(usdc.balanceOf(address(agg)), handler.donated(address(agg)), "USDC");
        assertEq(address(agg).balance, handler.forcedEth(), "ETH");
        assertEq(weth1.balanceOf(address(agg)), 0, "WETH1");
        assertEq(weth2.balanceOf(address(agg)), 0, "WETH2");
    }

    /// Adapters hold exactly their donations too, except the Aave adapter,
    /// which can gain 1 wei of rounding per loan.
    function invariant_adaptersHoldExactlyTheirDonations() public view {
        for (uint256 i; i < handler.adapterCount(); ++i) {
            address a = handler.adapters(i);
            uint256 given = handler.donated(a);
            if (a == address(aave)) {
                assertGe(usdc.balanceOf(a), given);
                assertLe(usdc.balanceOf(a), given + handler.loansOk() + handler.scriptedOk());
            } else {
                assertEq(usdc.balanceOf(a), given);
            }
        }
    }

    /// No lender ever ends a step with less than it started with plus what it
    /// was given. (Nobody withdraws liquidity in this world, so any drop would
    /// be a loan that was not paid back.)
    function invariant_noLenderEverLosesFunds() public view {
        for (uint256 i; i < handler.holderCount(); ++i) {
            address h = handler.holders(i);
            assertGe(usdc.balanceOf(h), startedWith[h] + handler.donated(h));
        }
    }

    /// The lenders of native ETH never end a step with less ETH than they
    /// started with, and their adapters never hold any.
    function invariant_nativeLendersNeverLoseETH() public view {
        assertEq(address(ethVault).balance, 40 ether, "the free vault has exactly its ETH");
        assertGe(address(bancorVault).balance, 25 ether, "the vault that charges has its ETH, and its fees");
        assertEq(infinityAdapter.balance, 0);
        assertEq(bancorAdapter.balance, 0);
    }

    /// Every USDC in existence is at an address we know. None has leaked to an
    /// attacker or anywhere unexpected.
    function invariant_noFundsLeakAnywhere() public view {
        uint256 sum;
        for (uint256 i; i < everyone.length; ++i) sum += usdc.balanceOf(everyone[i]);
        assertEq(sum, usdc.totalSupply());
        assertEq(usdc.balanceOf(address(0xBAD)), 0);
    }

    /// Strategies only ever lose money to fees; they cannot come out ahead.
    function invariant_strategiesNeverProfit() public view {
        assertLe(usdc.balanceOf(address(strat)), handler.stratFunded());
        assertLe(usdc.balanceOf(address(handler.evil())), handler.evilFunded());
    }

    /// No loan is ever left open: the owner can always use the registry.
    function invariant_neverStuckBusy() public {
        vm.prank(owner);
        agg.setMinLiquidity(token, 0);
    }

    /// None of the forged calls made from inside a loan ever went through.
    function invariant_noForgedCallEverSucceeds() public view {
        assertEq(handler.abuseCallsThatSucceeded(), 0);
    }

    /// The handler really does make loans (otherwise the invariants above
    /// would be checking nothing).
    function test_handlerMakesRealLoans() public {
        for (uint256 i; i < 12; ++i) {
            handler.borrow(uint256(keccak256(abi.encode(i))), uint8(i), 0, 0, 1);
            handler.borrowAndAbuse(uint256(keccak256(abi.encode(i, i))), i * 7919 + 13);
            handler.borrowSeveral(uint256(keccak256(abi.encode(i, "several"))), uint8(i * 5), 0, 0);
            handler.donate(uint8(i), 1000e6 + i, i % 2 == 0);
        }
        handler.forceEth(0.3 ether);
        assertGt(handler.loansOk(), 4, "honest loans");
        assertGt(handler.scriptedOk(), 8, "loans with abuse attempts");
        assertGt(handler.severalOk(), 6, "loans of several tokens at once");
        assertGt(address(bancorVault).balance, 25 ether, "native ETH was borrowed straight from its lenders");
        // The handler asks for up to 10% more than there is, on purpose.
        // That is the only reason an honest loan may fail.
        assertEq(
            handler.failedWith(FlashAggregator.NotEnoughLiquidity.selector),
            handler.loansFailed(),
            "a loan failed for another reason than asking for too much"
        );
        invariant_aggregatorHoldsExactlyItsDonations();
        invariant_adaptersHoldExactlyTheirDonations();
        invariant_noLenderEverLosesFunds();
        invariant_noFundsLeakAnywhere();
        invariant_strategiesNeverProfit();
        invariant_noForgedCallEverSucceeds();
    }
}

interface IBalV2 {
    function getProtocolFeesCollector() external view returns (address);
}
