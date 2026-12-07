// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IFlashAdapter} from "./interfaces/IFlashAdapter.sol";
import {IFlashCore} from "./interfaces/IFlashCore.sol";
import {IFlashStrategy} from "./interfaces/IFlashStrategy.sol";
import {SafeToken} from "./libraries/SafeToken.sol";

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}

// ============================================================================
// FlashAggregator — universal multi-venue flash-loan borrower, one transaction.
//
//   borrow(tokens, amounts, strategy, data)
//
//   One or several tokens in one loan. For each entry:
//   tokens[i] = any registered token (a WETH, USDC, USDT, ...)
//       -> borrow amounts[i] of that token, the strategy receives that token.
//   tokens[i] = 0x0000000000000000000000000000000000000000
//       -> NATIVE, from two kinds of lender mixed, cheapest first:
//          - lenders that hold native ETH itself (Uniswap V4, PancakeSwap
//            Infinity, Bancor): registered as sources of address(0), their ETH
//            is borrowed as it is;
//          - the sources of ALL tokens registered as wrapped-native: borrowed
//            as WETH and unwrapped with withdraw().
//          The strategy gets one sum of native ETH and pays back amount + fee
//          in native ETH. The aggregator pays the lenders of ETH in ETH, wraps
//          the rest again (deposit) and repays each other lender in the WETH
//          it lent.
//
//   Nothing is hardcoded. This contract knows no protocol and no address:
//
//     tokens   — the owner lists what can be borrowed (addToken).
//     sources  — a source is "this lender can lend this token": a V2 pair, a V3
//                pool, the Uniswap V4 PoolManager, the Balancer Vault, an Aave
//                Pool, ... (addSource / addSources).
//     adapters — each source names the adapter contract that knows how that
//                lender's flash loan works. A new protocol, or a new version of
//                one, is a new adapter contract; this contract never changes.
//
//   How a loan runs:
//   - For each token in turn, asks every source of it what it can lend and at
//     what price, skips the empty ones, sorts the rest cheapest first and
//     greedily fills the amount across them. On a tie the source that covers
//     more of the amount goes first; between two that cover it equally, a
//     lender of native ETH itself (nothing to unwrap), then the bigger.
//   - A lender is used once per loan: most are locked while a loan from them
//     is open, so one that already lends one token is not asked for another.
//     Tokens earlier in the list choose their lenders first.
//   - Opens all the loans nested, so everything is in hand at once.
//   - In the deepest frame it sends every amount to your strategy and calls
//     IFlashStrategy.execute(initiator, tokens, amounts, fees, data) once.
//   - Repays principal + fee to every lender as the stack unwinds.
//     All of it happens inside one transaction (one txid).
//
//   borrowWith(tokens, amounts, strategy, data, maxFees, skip)
//       the same loan with two guards: it reverts if the fee of a token would
//       be above its entry in `maxFees`, and it never borrows from the lenders
//       listed in `skip` (for example the pools your strategy is about to trade
//       on, which would otherwise be locked). Either list may be empty.
//
//   The aggregator's own fee: `aggregatorFee`, 0 by default. The owner can
//   set it anywhere from 0 to 0.001% of the amount borrowed (MAX_AGGREGATOR_FEE)
//   and never above. It is part of the `fees` the strategy is told to pay
//   back, stays in this contract after the lenders are repaid, and leaves
//   only through claimFees(), which only the owner can call.
//
//   Anyone can call borrow(). Registry management, the fee, ownership,
//   claimFees() and rescue() are owner-only.
//
//   Read-only helpers (token = address(0) for the combined native book):
//     quote(tokens, amounts)  — what you must pay back per token (amount + fees)
//     plan(tokens, amounts)   — the exact lenders, amounts and fees a borrow would use
//     quoteWith / planWith(tokens, amounts, skip) — the same, leaving out `skip`
//     available(token)        — max of one token you can borrow right now
//     availableWith(token, skip)
//     tokens(), sources(token), sourceCount(token)
// ============================================================================
contract FlashAggregator is IFlashCore {
    using SafeToken for address;

    // ---- registry -----------------------------------------------------------
    struct Source {
        address lender;  // the contract that holds the money
        uint96 param;    // adapter-specific setting, as returned by adapter.prepare()
        address adapter; // the contract that knows how to borrow from `lender`
    }

    struct TokenInfo {
        bool listed;
        bool wrappedNative; // WETH-style: deposit() / withdraw(), 1:1 with native ETH
        uint128 minLiquidity; // sources holding less than this are ignored
    }

    struct Leg {
        address adapter;
        address lender;
        address token;  // the token this lender lends
        uint96 param;
        uint256 amount; // principal borrowed from this lender
        uint256 fee;    // fee owed to this lender on top of principal
        uint256 index;  // which entry of the borrow's `tokens` this leg is for
    }

    /// Everything about the loan in progress. It is never written to storage:
    /// it travels through each lender's callback data and is checked against
    /// the hash kept in `_state` when it comes back.
    struct Loan {
        address initiator;
        address strategy;
        address[] tokens;  // what was asked for; address(0) = native
        uint256[] amounts;
        uint256[] fees;    // total fee per entry of `tokens`
        Leg[] legs;        // every lender used, for all tokens together
        bytes data;
    }

    address public owner;
    address public pendingOwner;

    /// The most the aggregator can ever charge: 0.001% of the amount borrowed.
    uint256 public constant MAX_AGGREGATOR_FEE = 1e13;
    /// What it charges now, on top of the lenders' fees, per unit borrowed and
    /// scaled by 1e18 like the lenders' rates (0.001% = 1e13). 0 = no fee.
    uint256 public aggregatorFee;

    address[] private _tokens;
    mapping(address => TokenInfo) private _info;
    mapping(address => Source[]) private _sources;                 // token => sources
    mapping(address => mapping(address => uint256)) private _slot; // token => lender => index + 1

    // ---- state of the loan in progress --------------------------------------
    // IDLE              no loan running
    // RUNNING           loan running, every lender has paid out, no callback expected
    // anything else     keccak256 of the callback data expected from the next lender
    bytes32 private constant IDLE = bytes32(uint256(1));
    bytes32 private constant RUNNING = bytes32(uint256(2));
    bytes32 private _state = IDLE;

    // ---- events / errors ----------------------------------------------------
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event TokenAdded(address indexed token, bool wrappedNative);
    event TokenRemoved(address indexed token);
    event MinLiquiditySet(address indexed token, uint128 minLiquidity);
    event SourceAdded(address indexed token, address indexed lender, address indexed adapter, uint96 param);
    event SourceRemoved(address indexed token, address indexed lender);
    event Borrowed(address indexed initiator, address indexed token, uint256 amount, uint256 totalFee, uint256 legs);
    event LegRepaid(uint256 i, address indexed lender, address indexed token, uint256 amount, uint256 fee);
    event Rescued(address indexed token, address indexed to, uint256 amount);
    event AggregatorFeeSet(uint256 fee);
    event FeesClaimed(address indexed token, address indexed to, uint256 amount);

    error NotOwner();
    error Busy();
    error ZeroAmount();
    error NothingToBorrow();
    error DuplicateToken(address token);
    error ZeroAddress();
    error UnknownToken(address token);
    error TokenExists(address token);
    error NoWrappedNative();
    error BadAdapter(address adapter);
    error SourceExists(address token, address lender);
    error SourceNotFound(address token, address lender);
    error LengthMismatch();
    error NotEnoughLiquidity(address token, uint256 requested, uint256 available);
    error FeeAboveMax(address token, uint256 totalFee, uint256 maxFee);
    error NoActiveLoan();
    error NotAdapter(address caller, address expected);
    error LenderDidNotCallBack(address lender);
    error StrategyDidNotRepay(address token, uint256 have, uint256 need);
    error BalanceDecreased(address token, uint256 have, uint256 need);
    error TransferFailed();
    error AggregatorFeeTooHigh(uint256 fee, uint256 max);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier whenIdle() {
        if (_state != IDLE) revert Busy();
        _;
    }

    constructor(address owner_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // =========================================================================
    // Entry point
    // =========================================================================

    /// Borrow one or several tokens from as many registered sources as needed,
    /// cheapest first, hand everything to `strategy` in one call, and repay
    /// everyone — one tx. Open to anyone.
    ///   tokens_[i] = a registered token  -> amounts[i] of that token
    ///   tokens_[i] = address(0)          -> native ETH: from the lenders that hold it, and
    ///                                       from all wrapped-native tokens, unwrapped
    /// A token may appear once.
    ///
    /// The fees are whatever the cheapest sources charge at the moment the
    /// transaction runs, which can be more than quote() said a block earlier.
    /// Use borrowWith() to put a ceiling on them.
    function borrow(address[] calldata tokens_, uint256[] calldata amounts, address strategy, bytes calldata data)
        external
    {
        _borrow(tokens_, amounts, strategy, data, new uint256[](0), new address[](0));
    }

    /// borrow() with two guards. Either list may be empty.
    ///   maxFees = one ceiling per token: revert with FeeAboveMax if the fees
    ///             of tokens_[i] together would exceed maxFees[i].
    ///   skip    = lenders that must not be used, even if they are the cheapest.
    ///             Most lenders are locked while a loan from them is open, so
    ///             list the ones your strategy needs to trade on.
    function borrowWith(
        address[] calldata tokens_,
        uint256[] calldata amounts,
        address strategy,
        bytes calldata data,
        uint256[] calldata maxFees,
        address[] calldata skip
    ) external {
        _borrow(tokens_, amounts, strategy, data, maxFees, skip);
    }

    function _borrow(
        address[] memory want,
        uint256[] memory amounts,
        address strategy,
        bytes calldata data,
        uint256[] memory maxFees,
        address[] memory skip
    ) private whenIdle {
        if (strategy == address(0)) revert ZeroAddress();
        uint256 n = want.length;
        if (maxFees.length != 0 && maxFees.length != n) revert LengthMismatch();

        (Leg[] memory legs, uint256[] memory fees) = _plan(want, amounts, skip);
        for (uint256 r; r < n; ++r) {
            if (maxFees.length != 0 && fees[r] > maxFees[r]) revert FeeAboveMax(want[r], fees[r], maxFees[r]);
            emit Borrowed(msg.sender, want[r], amounts[r], fees[r], _legsFor(legs, r));
        }

        address[] memory watched = _watched(want);
        uint256[] memory held = _balances(watched);

        _open(Loan(msg.sender, strategy, want, amounts, fees, legs, data));
        _state = IDLE;

        // Whatever the adapters, lenders and strategy did, this contract must
        // hold at least what it held before the loan (fees not yet claimed
        // included), plus its own fee on each token of this one.
        for (uint256 i; i < watched.length; ++i) {
            uint256 have = _balanceOf(watched[i]);
            uint256 need = held[i];
            if (i < n) need += _ownFee(amounts[i]); // the tokens asked for come first in `watched`
            if (have < need) revert BalanceDecreased(watched[i], have, need);
        }
    }

    // =========================================================================
    // Nested borrowing
    // =========================================================================

    /// Opens the first loan. The others are opened from inside it, see onLoan().
    function _open(Loan memory loan) private {
        Leg memory l = loan.legs[0];
        bytes memory ctx = abi.encode(uint256(0), loan);
        _state = keccak256(ctx);
        IFlashAdapter(l.adapter).borrow(l.lender, l.token, l.param, l.amount, l.fee, ctx);
        // A lender that returns without calling back never ran the strategy.
        if (_state != RUNNING) revert LenderDidNotCallBack(l.lender);
    }

    /// Adapters call this from inside their lender's callback. See IFlashCore.
    function onLoan(address repayTo, bytes calldata ctx) external {
        if (keccak256(ctx) != _state) revert NoActiveLoan();
        // The hash says ctx is, byte for byte, abi.encode(i, loan) as this
        // contract wrote it. So it is read where it lies instead of being
        // copied out and written again for every lender.
        uint256 i;
        Loan calldata loan;
        assembly {
            i := calldataload(ctx.offset)
            loan := add(ctx.offset, calldataload(add(ctx.offset, 32)))
        }
        Leg calldata l = loan.legs[i];
        if (msg.sender != l.adapter) revert NotAdapter(msg.sender, l.adapter);

        if (i + 1 < loan.legs.length) {
            // go deeper: the same bytes, pointing at the next lender
            Leg calldata d = loan.legs[i + 1];
            bytes memory next = ctx;
            assembly {
                mstore(add(next, 32), add(i, 1))
            }
            _state = keccak256(next);
            IFlashAdapter(d.adapter).borrow(d.lender, d.token, d.param, d.amount, d.fee, next);
            if (_state != RUNNING) revert LenderDidNotCallBack(d.lender);
        } else {
            _state = RUNNING; // deepest frame: everything is in hand, no more callbacks
            _run(loan);
        }

        _pay(l.token, repayTo, l.amount + l.fee);
        emit LegRepaid(i, l.lender, l.token, l.amount, l.fee);
    }

    /// Everything is borrowed. Hand it all to the strategy, in one call, and
    /// make sure every token comes back with its fee.
    function _run(Loan calldata loan) private {
        address[] memory want = loan.tokens;
        uint256[] memory amounts = loan.amounts;
        uint256[] memory fees = loan.fees;
        uint256 n = want.length;

        // 1. the native part was borrowed as WETH: unwrap it into native ETH
        bool native;
        for (uint256 r; r < n; ++r) {
            if (want[r] == address(0)) native = true;
        }
        if (native) _unwrap(loan, want);

        // 2. Balances now = anything already held + everything borrowed. After
        //    the strategy we need that much again plus the fees, so the
        //    strategy can never pay the lenders out of funds left in here.
        uint256[] memory start = _balances(want);

        // 3. hand over: tokens by transfer, native ETH as the value of the call
        address strategy = loan.strategy;
        uint256 value;
        for (uint256 r; r < n; ++r) {
            if (want[r] == address(0)) value = amounts[r];
            else want[r].safeTransfer(strategy, amounts[r]);
        }
        IFlashStrategy(strategy).execute{value: value}(loan.initiator, want, amounts, fees, loan.data);

        // 4. every token must be back, with its fee
        for (uint256 r; r < n; ++r) {
            uint256 have = _balanceOf(want[r]);
            uint256 need = start[r] + fees[r];
            if (have < need) revert StrategyDidNotRepay(want[r], have, need);
        }

        // 5. wrap back exactly what each native lender is owed, in the WETH it lent
        if (native) _wrap(loan, want);
    }

    function _unwrap(Loan calldata loan, address[] memory want) private {
        uint256 m = loan.legs.length;
        for (uint256 i; i < m; ++i) {
            Leg calldata l = loan.legs[i];
            // a lender of native ETH itself (l.token = address(0)) needs no unwrapping
            if (want[l.index] == address(0) && l.token != address(0)) IWETH(l.token).withdraw(l.amount);
        }
    }

    function _wrap(Loan calldata loan, address[] memory want) private {
        uint256 m = loan.legs.length;
        for (uint256 i; i < m; ++i) {
            Leg calldata l = loan.legs[i];
            if (want[l.index] == address(0) && l.token != address(0)) {
                IWETH(l.token).deposit{value: l.amount + l.fee}();
            }
        }
    }

    /// Own balances a loan of `want` can touch: each token asked for, and for
    /// the native part native ETH (the address(0) entry) plus every
    /// wrapped-native token.
    function _watched(address[] memory want) private view returns (address[] memory list) {
        uint256 n = want.length;
        bool native;
        for (uint256 r; r < n; ++r) {
            if (want[r] == address(0)) native = true;
        }
        if (!native) return want;
        uint256 t = _tokens.length;
        list = new address[](n + t);
        uint256 k;
        for (uint256 r; r < n; ++r) list[k++] = want[r];
        for (uint256 i; i < t; ++i) {
            if (_info[_tokens[i]].wrappedNative) list[k++] = _tokens[i];
        }
        assembly {
            mstore(list, k) // trim unused slots
        }
    }

    function _balances(address[] memory list) private view returns (uint256[] memory held) {
        held = new uint256[](list.length);
        for (uint256 i; i < list.length; ++i) held[i] = _balanceOf(list[i]);
    }

    function _balanceOf(address token) private view returns (uint256) {
        return token == address(0) ? address(this).balance : token.balanceOf(address(this));
    }

    function _pay(address token, address to, uint256 amount) private {
        if (token == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            token.safeTransfer(to, amount);
        }
    }

    function _legsFor(Leg[] memory legs, uint256 r) private pure returns (uint256 count) {
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].index == r) ++count;
        }
    }

    // =========================================================================
    // Planning
    // =========================================================================

    /// What you must pay back for each token (amount borrowed + all its fees)
    /// to borrow `amounts` of `tokens_` together.
    ///   tokens_[i] = a registered token -> that token only
    ///   tokens_[i] = address(0)         -> native ETH: its own lenders and all wrapped-native
    ///                                      tokens combined
    /// Reverts with NotEnoughLiquidity if the sources can't cover one of them.
    function quote(address[] calldata tokens_, uint256[] calldata amounts)
        external
        view
        returns (uint256[] memory repay)
    {
        return _quote(tokens_, amounts, new address[](0));
    }

    /// quote() for a borrowWith() that skips the lenders in `skip`.
    function quoteWith(address[] calldata tokens_, uint256[] calldata amounts, address[] calldata skip)
        external
        view
        returns (uint256[] memory repay)
    {
        return _quote(tokens_, amounts, skip);
    }

    /// Max of one token you can borrow right now, on its own (token =
    /// address(0) for the combined native book). Borrowed together with other
    /// tokens it can be less, because a lender is used once per loan.
    function available(address token) external view returns (uint256) {
        return _available(token, new address[](0));
    }

    /// available() for a borrowWith() that skips the lenders in `skip`.
    function availableWith(address token, address[] calldata skip) external view returns (uint256) {
        return _available(token, skip);
    }

    function _quote(address[] memory want, uint256[] memory amounts, address[] memory skip)
        private
        view
        returns (uint256[] memory repay)
    {
        (, repay) = _plan(want, amounts, skip);
        for (uint256 r; r < repay.length; ++r) repay[r] += amounts[r];
    }

    function _available(address token, address[] memory skip) private view returns (uint256 covered) {
        _requireBorrowable(token);
        (,, covered) = _fill(token, type(uint256).max, 0, skip, new Leg[][](0));
    }

    /// The lenders a borrow would use right now, in the order they are opened,
    /// with the amount and fee of each, and the total fee per token (the
    /// lenders' fees plus the aggregator's own). Most
    /// lenders are locked while a loan from them is open, so a strategy that
    /// wants to trade on one of them in the same transaction should check this
    /// first. legs[i].index says which entry of `tokens_` a leg is for.
    function plan(address[] calldata tokens_, uint256[] calldata amounts)
        external
        view
        returns (Leg[] memory legs, uint256[] memory fees)
    {
        return _plan(tokens_, amounts, new address[](0));
    }

    /// plan() for a borrowWith() that skips the lenders in `skip`.
    /// The amount to pay back for tokens_[i] is `amounts[i] + fees[i]`.
    function planWith(address[] calldata tokens_, uint256[] calldata amounts, address[] calldata skip)
        external
        view
        returns (Leg[] memory legs, uint256[] memory fees)
    {
        return _plan(tokens_, amounts, skip);
    }

    /// Checks the request and plans every token in turn. A lender chosen for
    /// one token is left out for the ones after it.
    function _plan(address[] memory want, uint256[] memory amounts, address[] memory skip)
        private
        view
        returns (Leg[] memory legs, uint256[] memory fees)
    {
        uint256 n = want.length;
        if (n == 0) revert NothingToBorrow();
        if (amounts.length != n) revert LengthMismatch();

        Leg[][] memory parts = new Leg[][](n);
        fees = new uint256[](n);
        uint256 total;
        for (uint256 r; r < n; ++r) {
            if (amounts[r] == 0) revert ZeroAmount();
            _requireBorrowable(want[r]);
            for (uint256 q; q < r; ++q) {
                if (want[q] == want[r]) revert DuplicateToken(want[r]);
            }
            uint256 covered;
            (parts[r], fees[r], covered) = _fill(want[r], amounts[r], r, skip, parts);
            if (covered < amounts[r]) revert NotEnoughLiquidity(want[r], amounts[r], covered);
            fees[r] += _ownFee(amounts[r]);
            total += parts[r].length;
        }

        legs = new Leg[](total);
        uint256 k;
        for (uint256 r; r < n; ++r) {
            for (uint256 i; i < parts[r].length; ++i) legs[k++] = parts[r][i];
        }
    }

    /// The aggregator's own fee on `amount`, rounded down.
    function _ownFee(uint256 amount) private view returns (uint256) {
        uint256 rate = aggregatorFee;
        return rate == 0 ? 0 : (amount * rate) / 1e18;
    }

    function _requireBorrowable(address token) private view {
        if (token != address(0) && !_info[token].listed) revert UnknownToken(token);
    }

    /// The legs that cover `amount` of one token, cheapest first. `taken` holds
    /// the legs already chosen for the tokens before it: their lenders are not
    /// available any more.
    function _fill(address token, uint256 amount, uint256 index, address[] memory skip, Leg[][] memory taken)
        private
        view
        returns (Leg[] memory legs, uint256 totalFee, uint256 covered)
    {
        // 1. collect every source that has something to lend (one token, or
        //    every wrapped-native token for the native part). While collecting,
        //    .amount holds what the source can lend and .fee its rate.
        Leg[] memory cand;
        uint256 m;
        if (token == address(0)) {
            // lenders that hold native ETH itself, then every wrapped-native token
            uint256 n = _sources[address(0)].length;
            uint256 wrapped;
            for (uint256 t; t < _tokens.length; ++t) {
                if (!_info[_tokens[t]].wrappedNative) continue;
                n += _sources[_tokens[t]].length;
                ++wrapped;
            }
            if (wrapped == 0 && n == 0) revert NoWrappedNative();
            cand = new Leg[](n);
            m = _collect(address(0), index, skip, taken, cand, m);
            for (uint256 t; t < _tokens.length; ++t) {
                if (_info[_tokens[t]].wrappedNative) m = _collect(_tokens[t], index, skip, taken, cand, m);
            }
        } else {
            cand = new Leg[](_sources[token].length);
            m = _collect(token, index, skip, taken, cand, m);
        }

        // 2. insertion sort: cheapest rate first; on a tie the source that
        //    covers more of the amount, and between two that cover it equally
        //    a lender of native ETH itself (nothing to unwrap), then the larger
        for (uint256 i = 1; i < m; ++i) {
            Leg memory c = cand[i];
            uint256 j = i;
            while (j > 0 && _before(c, cand[j - 1], amount)) {
                cand[j] = cand[j - 1];
                --j;
            }
            cand[j] = c;
        }

        // 3. greedy fill
        legs = new Leg[](m);
        uint256 k;
        uint256 remaining = amount;
        for (uint256 i; i < m && remaining > 0; ++i) {
            Leg memory c = cand[i];
            // A lender can only be borrowed from once per transaction, so one
            // that is listed under two WETHs, or for native ETH and for a
            // WETH, is used for the first of them only.
            if (token == address(0) && _used(legs, k, c.lender)) continue;
            uint256 take = c.amount < remaining ? c.amount : remaining;
            try IFlashAdapter(c.adapter).feeOn(c.lender, c.token, c.param, take) returns (uint256 fee) {
                // No real lender charges more than it lends. Dropping one that
                // claims to also keeps every sum below from overflowing.
                if (fee > take) continue;
                c.amount = take;
                c.fee = fee;
                legs[k++] = c;
                totalFee += fee;
                remaining -= take;
            } catch {}
        }
        assembly {
            mstore(legs, k) // trim unused slots
        }
        covered = amount - remaining;
    }

    /// A source whose adapter or lender reverts when asked what it can lend is
    /// left out. One that answers and then refuses the loan itself (a paused
    /// lender, say) still fails the borrow: skip it with borrowWith() until
    /// the owner removes it.
    function _collect(
        address token,
        uint256 index,
        address[] memory skip,
        Leg[][] memory taken,
        Leg[] memory cand,
        uint256 m
    ) private view returns (uint256) {
        Source[] storage list = _sources[token];
        uint256 min = _info[token].minLiquidity;
        for (uint256 i; i < list.length; ++i) {
            Source memory s = list[i];
            if (_contains(skip, s.lender) || _taken(taken, index, s.lender)) continue;
            try IFlashAdapter(s.adapter).liquidity(s.lender, token, s.param) returns (uint256 a, uint256 rate) {
                if (a != 0 && a >= min) cand[m++] = Leg(s.adapter, s.lender, token, s.param, a, rate, index);
            } catch {}
        }
        return m;
    }

    /// Is `lender` already lending one of the tokens planned before `index`?
    function _taken(Leg[][] memory taken, uint256 index, address lender) private pure returns (bool) {
        for (uint256 r; r < index && r < taken.length; ++r) {
            if (_used(taken[r], taken[r].length, lender)) return true;
        }
        return false;
    }

    /// Does source `a` come before source `b` for a loan of `want`? While
    /// sorting, .fee holds the rate and .amount what the source can lend.
    function _before(Leg memory a, Leg memory b, uint256 want) private pure returns (bool) {
        if (a.fee != b.fee) return a.fee < b.fee;
        uint256 coversA = a.amount < want ? a.amount : want;
        uint256 coversB = b.amount < want ? b.amount : want;
        if (coversA != coversB) return coversA > coversB;
        // Both cover the same part of the loan. Native ETH that needs no
        // unwrapping costs less gas than the same ETH borrowed as WETH.
        bool nativeA = a.token == address(0);
        if (nativeA != (b.token == address(0))) return nativeA;
        return a.amount > b.amount;
    }

    function _contains(address[] memory list, address a) private pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == a) return true;
        }
        return false;
    }

    function _used(Leg[] memory legs, uint256 k, address lender) private pure returns (bool) {
        for (uint256 i; i < k; ++i) {
            if (legs[i].lender == lender) return true;
        }
        return false;
    }

    // =========================================================================
    // Registry management (owner)
    // =========================================================================

    /// List a token that can be borrowed.
    /// wrappedNative = true for a WETH-style token (deposit() / withdraw(), 1:1
    /// with the chain's native coin). Those are the tokens native mode draws on.
    function addToken(address token, bool wrappedNative) external onlyOwner whenIdle {
        if (token == address(0)) revert ZeroAddress();
        if (_info[token].listed) revert TokenExists(token);
        _info[token] = TokenInfo(true, wrappedNative, 0);
        _tokens.push(token);
        emit TokenAdded(token, wrappedNative);
    }

    /// Ignore sources of `token` that can lend less than `min`.
    /// Every lender in a loan costs gas, so one holding dust is not worth
    /// opening — and anyone can send 1 wei to an empty lender to make it look
    /// like a source. 0 (the default) switches the filter off.
    function setMinLiquidity(address token, uint128 min) external onlyOwner whenIdle {
        if (token != address(0) && !_info[token].listed) revert UnknownToken(token);
        _info[token].minLiquidity = min;
        emit MinLiquiditySet(token, min);
    }

    /// Removes the token and every source registered for it.
    function removeToken(address token) external onlyOwner whenIdle {
        if (!_info[token].listed) revert UnknownToken(token);
        Source[] storage list = _sources[token];
        for (uint256 i; i < list.length; ++i) {
            delete _slot[token][list[i].lender];
            emit SourceRemoved(token, list[i].lender);
        }
        delete _sources[token];
        delete _info[token];
        for (uint256 i; i < _tokens.length; ++i) {
            if (_tokens[i] == token) {
                _tokens[i] = _tokens[_tokens.length - 1];
                _tokens.pop();
                break;
            }
        }
        emit TokenRemoved(token);
    }

    /// Register `lender` as a place to borrow `token` from, through `adapter`.
    /// The adapter checks the lender on-chain and reverts with a reason if it
    /// can't lend that token. `param` is adapter-specific — see each adapter;
    /// 0 is always "use the default".
    ///
    /// token = address(0) registers a lender of native ETH itself (it needs no
    /// addToken). Only adapters whose lender holds native ETH accept it.
    function addSource(address token, address adapter, address lender, uint96 param) external onlyOwner whenIdle {
        _addSource(token, adapter, lender, param);
    }

    function addSources(
        address[] calldata tokens_,
        address[] calldata adapters,
        address[] calldata lenders,
        uint96[] calldata params
    ) external onlyOwner whenIdle {
        uint256 n = tokens_.length;
        if (adapters.length != n || lenders.length != n || params.length != n) revert LengthMismatch();
        for (uint256 i; i < n; ++i) _addSource(tokens_[i], adapters[i], lenders[i], params[i]);
    }

    function removeSource(address token, address lender) external onlyOwner whenIdle {
        uint256 s = _slot[token][lender];
        if (s == 0) revert SourceNotFound(token, lender);
        Source[] storage list = _sources[token];
        uint256 last = list.length - 1;
        if (s - 1 != last) {
            list[s - 1] = list[last];
            _slot[token][list[s - 1].lender] = s;
        }
        list.pop();
        delete _slot[token][lender];
        emit SourceRemoved(token, lender);
    }

    function _addSource(address token, address adapter, address lender, uint96 param) private {
        if (token != address(0) && !_info[token].listed) revert UnknownToken(token);
        if (lender == address(0)) revert ZeroAddress();
        if (_slot[token][lender] != 0) revert SourceExists(token, lender);
        if (adapter.code.length == 0) revert BadAdapter(adapter);
        try IFlashAdapter(adapter).core() returns (address c) {
            if (c != address(this)) revert BadAdapter(adapter);
        } catch {
            revert BadAdapter(adapter);
        }

        uint96 stored = IFlashAdapter(adapter).prepare(lender, token, param);
        _sources[token].push(Source(lender, stored, adapter));
        _slot[token][lender] = _sources[token].length;
        emit SourceAdded(token, lender, adapter, stored);
    }

    // ---- the aggregator's own fee ---------------------------------------------

    /// Set the aggregator's fee: 0 (none) up to MAX_AGGREGATOR_FEE (0.001%),
    /// scaled by 1e18. Nobody, the owner included, can set more.
    function setAggregatorFee(uint256 fee) external onlyOwner whenIdle {
        if (fee > MAX_AGGREGATOR_FEE) revert AggregatorFeeTooHigh(fee, MAX_AGGREGATOR_FEE);
        aggregatorFee = fee;
        emit AggregatorFeeSet(fee);
    }

    /// Send the fees collected in `token` (address(0) = native ETH) to `to`.
    /// Between loans the aggregator holds nothing else, so this is its whole
    /// balance of that token.
    function claimFees(address token, address to) external onlyOwner whenIdle returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = _balanceOf(token);
        _pay(token, to, amount);
        emit FeesClaimed(token, to, amount);
    }

    // ---- ownership (two-step, so it can't be sent to a wrong address) -------

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // =========================================================================
    // Views / housekeeping
    // =========================================================================

    function tokens() external view returns (address[] memory) {
        return _tokens;
    }

    function isToken(address token) external view returns (bool) {
        return _info[token].listed;
    }

    function isWrappedNative(address token) external view returns (bool) {
        return _info[token].wrappedNative;
    }

    function minLiquidity(address token) external view returns (uint128) {
        return _info[token].minLiquidity;
    }

    function sources(address token) external view returns (Source[] memory) {
        return _sources[token];
    }

    function sourceCount(address token) external view returns (uint256) {
        return _sources[token].length;
    }

    /// Pull stray funds out.
    ///   token = 0x0000000000000000000000000000000000000000  -> native coin (ETH)
    ///   token = any ERC20 address                         -> that token
    function rescue(address token, address to, uint256 amount) external onlyOwner whenIdle {
        if (to == address(0)) revert ZeroAddress();
        if (token == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            token.safeTransfer(to, amount);
        }
        emit Rescued(token, to, amount);
    }

    /// Lets the contract receive native ETH: WETH.withdraw() payouts, your
    /// strategy's repayment in native mode, and plain transfers.
    /// Keep it empty: WETH9 sends with a 2300-gas stipend.
    receive() external payable {}
}
