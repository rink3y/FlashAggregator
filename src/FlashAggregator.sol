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
//   borrow(token, amount, strategy, data)
//
//   token = any registered token (a WETH, USDC, USDT, ...)
//       -> borrow only that token, strategy receives that token.
//   token = 0x0000000000000000000000000000000000000000
//       -> NATIVE mode: borrow from the sources of ALL tokens registered as
//          wrapped-native together, cheapest first, unwrap everything with
//          withdraw(), and hand the strategy native ETH. The strategy pays back
//          amount + fee in native ETH; the aggregator re-wraps (deposit) and
//          repays each lender in the WETH it lent.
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
//   - Asks every source of the token what it can lend and at what price, skips
//     the empty ones, sorts the rest cheapest first (bigger first on a tie).
//   - Greedily fills `amount` across them and opens the loans nested, so the
//     whole amount is in hand at once.
//   - In the deepest frame it sends the full `amount` to your strategy and
//     calls IFlashStrategy.execute(initiator, token, amount, fee, data).
//   - Repays principal + fee to every lender as the stack unwinds.
//     All of it happens inside one transaction (one txid).
//
//   borrowWith(token, amount, strategy, data, maxFee, skip)
//       the same loan with two guards: it reverts if the total fee would be
//       above `maxFee`, and it never borrows from the lenders listed in `skip`
//       (for example the pools your strategy is about to trade on, which would
//       otherwise be locked).
//
//   Anyone can call borrow(). Registry management, ownership and rescue() are
//   owner-only.
//
//   Read-only helpers (token = address(0) for the combined native book):
//     quote(token, amount)  — total you must pay back (amount + all fees)
//     available(token)      — max you can borrow right now
//     plan(token, amount)   — the exact lenders, amounts and fees a borrow would use
//     planWith(token, amount, skip) — the same, leaving out the lenders in `skip`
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
    }

    /// Everything about the loan in progress. It is never written to storage:
    /// it travels through each lender's callback data and is checked against
    /// the hash kept in `_state` when it comes back.
    struct Loan {
        address initiator;
        address strategy;
        address token; // borrowed token, or address(0) for native mode
        uint256 amount;
        uint256 totalFee;
        Leg[] legs;
        bytes data;
    }

    address public owner;
    address public pendingOwner;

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

    error NotOwner();
    error Busy();
    error ZeroAmount();
    error ZeroAddress();
    error UnknownToken(address token);
    error TokenExists(address token);
    error NoWrappedNative();
    error BadAdapter(address adapter);
    error SourceExists(address token, address lender);
    error SourceNotFound(address token, address lender);
    error LengthMismatch();
    error NotEnoughLiquidity(uint256 requested, uint256 available);
    error FeeAboveMax(uint256 totalFee, uint256 maxFee);
    error NoActiveLoan();
    error NotAdapter(address caller, address expected);
    error LenderDidNotCallBack(address lender);
    error StrategyDidNotRepay(uint256 have, uint256 need);
    error BalanceDecreased(address token, uint256 have, uint256 need);
    error TransferFailed();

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

    /// Borrow `amount` from as many registered sources as needed, cheapest
    /// first, hand it to `strategy`, and repay everyone — one tx.
    /// Open to anyone.
    ///   token = a registered token  -> borrow only that token
    ///   token = address(0)          -> native ETH from all wrapped-native tokens combined
    ///
    /// The fee is whatever the cheapest sources charge at the moment the
    /// transaction runs, which can be more than quote() said a block earlier.
    /// Use borrowWith() to put a ceiling on it.
    function borrow(address token, uint256 amount, address strategy, bytes calldata data) external {
        _borrow(token, amount, strategy, data, type(uint256).max, new address[](0));
    }

    /// borrow() with two guards.
    ///   maxFee = revert with FeeAboveMax if all fees together would exceed this.
    ///   skip   = lenders that must not be used, even if they are the cheapest.
    ///            Most lenders are locked while a loan from them is open, so list
    ///            the ones your strategy needs to trade on.
    function borrowWith(
        address token,
        uint256 amount,
        address strategy,
        bytes calldata data,
        uint256 maxFee,
        address[] calldata skip
    ) external {
        _borrow(token, amount, strategy, data, maxFee, skip);
    }

    function _borrow(
        address token,
        uint256 amount,
        address strategy,
        bytes calldata data,
        uint256 maxFee,
        address[] memory skip
    ) private whenIdle {
        if (amount == 0) revert ZeroAmount();
        if (strategy == address(0)) revert ZeroAddress();
        _requireBorrowable(token);

        (Leg[] memory legs, uint256 totalFee, uint256 covered) = _buildPlan(token, amount, skip);
        if (covered < amount) revert NotEnoughLiquidity(amount, covered);
        if (totalFee > maxFee) revert FeeAboveMax(totalFee, maxFee);

        uint256[] memory held = _snapshot(token);

        emit Borrowed(msg.sender, token, amount, totalFee, legs.length);
        _open(0, Loan(msg.sender, strategy, token, amount, totalFee, legs, data));
        _state = IDLE;

        // Whatever the adapters, lenders and strategy did, this contract must
        // hold at least what it held before the loan.
        _requireNoLoss(token, held);
    }

    // =========================================================================
    // Nested borrowing
    // =========================================================================

    function _open(uint256 i, Loan memory loan) private {
        Leg memory l = loan.legs[i];
        bytes memory ctx = abi.encode(i, loan);
        _state = keccak256(ctx);
        IFlashAdapter(l.adapter).borrow(l.lender, l.token, l.param, l.amount, l.fee, ctx);
        // A lender that returns without calling back never ran the strategy.
        if (_state != RUNNING) revert LenderDidNotCallBack(l.lender);
    }

    /// Adapters call this from inside their lender's callback. See IFlashCore.
    function onLoan(address repayTo, bytes calldata ctx) external {
        if (keccak256(ctx) != _state) revert NoActiveLoan();
        (uint256 i, Loan memory loan) = abi.decode(ctx, (uint256, Loan));
        Leg memory l = loan.legs[i];
        if (msg.sender != l.adapter) revert NotAdapter(msg.sender, l.adapter);

        if (i + 1 < loan.legs.length) {
            _open(i + 1, loan); // go deeper
        } else {
            _state = RUNNING; // deepest frame: everything is in hand, no more callbacks
            if (loan.token == address(0)) _runNative(loan);
            else _runToken(loan);
        }

        l.token.safeTransfer(repayTo, l.amount + l.fee);
        emit LegRepaid(i, l.lender, l.token, l.amount, l.fee);
    }

    function _runToken(Loan memory loan) private {
        // Balance now = anything already held + the full borrowed amount.
        // After the strategy we need that much again plus all the fees, so the
        // strategy can never pay the lenders out of funds left in here.
        uint256 start = loan.token.balanceOf(address(this));

        loan.token.safeTransfer(loan.strategy, loan.amount);
        IFlashStrategy(loan.strategy).execute(loan.initiator, loan.token, loan.amount, loan.totalFee, loan.data);

        uint256 have = loan.token.balanceOf(address(this));
        if (have < start + loan.totalFee) revert StrategyDidNotRepay(have, start + loan.totalFee);
    }

    function _runNative(Loan memory loan) private {
        uint256 n = loan.legs.length;

        // 1. unwrap every borrowed WETH into native ETH
        for (uint256 i; i < n; ++i) IWETH(loan.legs[i].token).withdraw(loan.legs[i].amount);

        // 2. hand the strategy `amount` ETH; it must send back amount + fee.
        //    Measured the same way as token mode, so ETH left in here can
        //    never be used to cover the fee.
        uint256 start = address(this).balance;
        IFlashStrategy(loan.strategy).execute{value: loan.amount}(
            loan.initiator, address(0), loan.amount, loan.totalFee, loan.data
        );
        uint256 have = address(this).balance;
        if (have < start + loan.totalFee) revert StrategyDidNotRepay(have, start + loan.totalFee);

        // 3. wrap back exactly what each lender is owed, in the WETH it lent
        for (uint256 i; i < n; ++i) {
            IWETH(loan.legs[i].token).deposit{value: loan.legs[i].amount + loan.legs[i].fee}();
        }
    }

    /// Own balances that a loan of `token` can touch: the token itself, or in
    /// native mode native ETH followed by every wrapped-native token.
    function _snapshot(address token) private view returns (uint256[] memory held) {
        if (token != address(0)) {
            held = new uint256[](1);
            held[0] = token.balanceOf(address(this));
            return held;
        }
        uint256 n = _tokens.length;
        held = new uint256[](n + 1);
        held[0] = address(this).balance;
        for (uint256 t; t < n; ++t) {
            if (_info[_tokens[t]].wrappedNative) held[t + 1] = _tokens[t].balanceOf(address(this));
        }
    }

    function _requireNoLoss(address token, uint256[] memory held) private view {
        if (token != address(0)) {
            uint256 have = token.balanceOf(address(this));
            if (have < held[0]) revert BalanceDecreased(token, have, held[0]);
            return;
        }
        if (address(this).balance < held[0]) revert BalanceDecreased(address(0), address(this).balance, held[0]);
        for (uint256 t = 1; t < held.length; ++t) {
            address w = _tokens[t - 1];
            if (!_info[w].wrappedNative) continue;
            uint256 have = w.balanceOf(address(this));
            if (have < held[t]) revert BalanceDecreased(w, have, held[t]);
        }
    }

    // =========================================================================
    // Planning
    // =========================================================================

    /// Total you must pay back (amount borrowed + all fees) to borrow `amount`.
    ///   token = a registered token -> that token only
    ///   token = address(0)         -> native ETH from all wrapped-native tokens combined
    /// Reverts with NotEnoughLiquidity if the sources can't cover `amount`.
    function quote(address token, uint256 amount) external view returns (uint256 totalRepay) {
        return _quote(token, amount, new address[](0));
    }

    /// quote() for a borrowWith() that skips the lenders in `skip`.
    function quoteWith(address token, uint256 amount, address[] calldata skip)
        external
        view
        returns (uint256 totalRepay)
    {
        return _quote(token, amount, skip);
    }

    /// Max you can borrow right now (token = address(0) for the combined native book).
    function available(address token) external view returns (uint256) {
        return _available(token, new address[](0));
    }

    /// available() for a borrowWith() that skips the lenders in `skip`.
    function availableWith(address token, address[] calldata skip) external view returns (uint256) {
        return _available(token, skip);
    }

    function _quote(address token, uint256 amount, address[] memory skip) private view returns (uint256) {
        _requireBorrowable(token);
        (, uint256 totalFee, uint256 covered) = _buildPlan(token, amount, skip);
        if (covered < amount) revert NotEnoughLiquidity(amount, covered);
        return amount + totalFee;
    }

    function _available(address token, address[] memory skip) private view returns (uint256) {
        _requireBorrowable(token);
        (,, uint256 covered) = _buildPlan(token, type(uint256).max, skip);
        return covered;
    }

    /// The lenders a borrow of `amount` would use right now, in the order they
    /// are opened, with the amount and fee of each. Most lenders are locked
    /// while a loan from them is open, so a strategy that wants to trade on one
    /// of them in the same transaction should check this first.
    function plan(address token, uint256 amount) external view returns (Leg[] memory legs, uint256 totalFee) {
        return _plan(token, amount, new address[](0));
    }

    /// plan() for a borrowWith() that skips the lenders in `skip`.
    /// The amount to pay back is `amount + totalFee`.
    function planWith(address token, uint256 amount, address[] calldata skip)
        external
        view
        returns (Leg[] memory legs, uint256 totalFee)
    {
        return _plan(token, amount, skip);
    }

    function _plan(address token, uint256 amount, address[] memory skip)
        private
        view
        returns (Leg[] memory legs, uint256 totalFee)
    {
        _requireBorrowable(token);
        uint256 covered;
        (legs, totalFee, covered) = _buildPlan(token, amount, skip);
        if (covered < amount) revert NotEnoughLiquidity(amount, covered);
    }

    function _requireBorrowable(address token) private view {
        if (token != address(0) && !_info[token].listed) revert UnknownToken(token);
    }

    function _buildPlan(address token, uint256 amount, address[] memory skip)
        private
        view
        returns (Leg[] memory legs, uint256 totalFee, uint256 covered)
    {
        // 1. collect every source that has something to lend (one token, or
        //    every wrapped-native token in native mode). While collecting,
        //    .amount holds what the source can lend and .fee its rate.
        Leg[] memory cand;
        uint256 m;
        if (token == address(0)) {
            uint256 n;
            uint256 wrapped;
            for (uint256 t; t < _tokens.length; ++t) {
                if (!_info[_tokens[t]].wrappedNative) continue;
                n += _sources[_tokens[t]].length;
                ++wrapped;
            }
            if (wrapped == 0) revert NoWrappedNative();
            cand = new Leg[](n);
            for (uint256 t; t < _tokens.length; ++t) {
                if (_info[_tokens[t]].wrappedNative) m = _collect(_tokens[t], skip, cand, m);
            }
        } else {
            cand = new Leg[](_sources[token].length);
            m = _collect(token, skip, cand, m);
        }

        // 2. insertion sort: cheapest rate first, larger source first on a tie
        for (uint256 i = 1; i < m; ++i) {
            Leg memory c = cand[i];
            uint256 j = i;
            while (j > 0 && _before(c, cand[j - 1])) {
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
            // that is listed under two WETHs is used for the first of them only.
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
    function _collect(address token, address[] memory skip, Leg[] memory cand, uint256 m)
        private
        view
        returns (uint256)
    {
        Source[] storage list = _sources[token];
        uint256 min = _info[token].minLiquidity;
        for (uint256 i; i < list.length; ++i) {
            Source memory s = list[i];
            if (_contains(skip, s.lender)) continue;
            try IFlashAdapter(s.adapter).liquidity(s.lender, token, s.param) returns (uint256 a, uint256 rate) {
                if (a != 0 && a >= min) cand[m++] = Leg(s.adapter, s.lender, token, s.param, a, rate);
            } catch {}
        }
        return m;
    }

    function _before(Leg memory a, Leg memory b) private pure returns (bool) {
        return a.fee < b.fee || (a.fee == b.fee && a.amount > b.amount);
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
        if (!_info[token].listed) revert UnknownToken(token);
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
        if (!_info[token].listed) revert UnknownToken(token);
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
