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
// FlashAggregator — borrows one or several tokens from many lenders in one
// transaction and hands everything to a strategy in a single call.
//
//   tokens[i] = a registered token -> that token
//   tokens[i] = address(0)         -> native ETH: from the lenders that hold
//                                     ETH itself and from WETH-style tokens,
//                                     unwrapped
//
// It knows no protocol: every lender is reached through an adapter
// (IFlashAdapter). Usage is in the README.
// ============================================================================
contract FlashAggregator is IFlashCore {
    using SafeToken for address;

    // ---- registry -----------------------------------------------------------
    struct Source {
        address lender;
        uint96 param; // as returned by adapter.prepare()
        address adapter;
    }

    struct TokenInfo {
        bool listed;
        bool wrappedNative; // WETH-style: deposit() / withdraw(), 1:1 with native ETH
        uint128 minLiquidity; // sources holding less than this are ignored
    }

    struct Leg {
        address adapter;
        address lender;
        address token;
        uint96 param;
        uint256 amount;
        uint256 fee;
        uint256 index; // which entry of the borrow's `tokens` this leg is for
    }

    /// The loan in progress. Never stored: it travels through the lenders'
    /// callback data and only its hash is kept in `_state`.
    struct Loan {
        address initiator;
        address strategy;
        address[] tokens; // address(0) = native
        uint256[] amounts;
        uint256[] fees;
        Leg[] legs;
        bytes data;
    }

    address public owner;
    address public pendingOwner;

    /// 0.001% of the amount borrowed, scaled by 1e18.
    uint256 public constant MAX_AGGREGATOR_FEE = 1e13;
    /// Scaled by 1e18. 0 = no fee.
    uint256 public aggregatorFee;

    address[] private _tokens;
    mapping(address => TokenInfo) private _info;
    mapping(address => Source[]) private _sources; // token => sources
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

    /// Borrow `amounts` of `tokens_` (address(0) = native ETH), hand them to
    /// `strategy` in one call and repay every lender. Open to anyone.
    function borrow(address[] calldata tokens_, uint256[] calldata amounts, address strategy, bytes calldata data)
        external
    {
        _borrow(tokens_, amounts, strategy, data, new uint256[](0), new address[](0));
    }

    /// borrow() with a fee ceiling per token (`maxFees`) and lenders that must
    /// not be used (`skip`). Either list may be empty.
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

        // Whatever anyone did, this contract must end with at least what it
        // held before the loan, plus its own fee on each token borrowed.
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

    /// Opens the first lender; the others are opened from inside it, in onLoan().
    function _open(Loan memory loan) private {
        Leg memory l = loan.legs[0];
        bytes memory ctx = abi.encode(uint256(0), loan);
        _state = keccak256(ctx);
        IFlashAdapter(l.adapter).borrow(l.lender, l.token, l.param, l.amount, l.fee, ctx);
        // A lender that returns without calling back never ran the strategy.
        if (_state != RUNNING) revert LenderDidNotCallBack(l.lender);
    }

    /// Called by an adapter from inside its lender's callback.
    function onLoan(address repayTo, bytes calldata ctx) external {
        if (keccak256(ctx) != _state) revert NoActiveLoan();
        // The hash proves ctx is abi.encode(i, loan) as this contract wrote it,
        // so it is read in place instead of being decoded and encoded again.
        uint256 i;
        Loan calldata loan;
        assembly {
            i := calldataload(ctx.offset)
            loan := add(ctx.offset, calldataload(add(ctx.offset, 32)))
        }
        Leg calldata l = loan.legs[i];
        if (msg.sender != l.adapter) revert NotAdapter(msg.sender, l.adapter);

        if (i + 1 < loan.legs.length) {
            // the same bytes, pointing at the next lender
            Leg calldata d = loan.legs[i + 1];
            bytes memory next = ctx;
            assembly {
                mstore(add(next, 32), add(i, 1))
            }
            _state = keccak256(next);
            IFlashAdapter(d.adapter).borrow(d.lender, d.token, d.param, d.amount, d.fee, next);
            if (_state != RUNNING) revert LenderDidNotCallBack(d.lender);
        } else {
            _state = RUNNING; // everything is borrowed, no more callbacks
            _run(loan);
        }

        _pay(l.token, repayTo, l.amount + l.fee);
        emit LegRepaid(i, l.lender, l.token, l.amount, l.fee);
    }

    /// Runs the strategy and checks that every token came back with its fee.
    function _run(Loan calldata loan) private {
        address[] memory want = loan.tokens;
        uint256[] memory amounts = loan.amounts;
        uint256[] memory fees = loan.fees;
        uint256 n = want.length;

        bool native;
        for (uint256 r; r < n; ++r) {
            if (want[r] == address(0)) native = true;
        }
        if (native) _unwrap(loan, want);

        // Measured after borrowing, so funds already held (fees not yet taken
        // out included) can never count towards the strategy's repayment.
        uint256[] memory start = _balances(want);

        address strategy = loan.strategy;
        uint256 value;
        for (uint256 r; r < n; ++r) {
            if (want[r] == address(0)) value = amounts[r];
            else want[r].safeTransfer(strategy, amounts[r]);
        }
        IFlashStrategy(strategy).execute{value: value}(loan.initiator, want, amounts, fees, loan.data);

        for (uint256 r; r < n; ++r) {
            uint256 have = _balanceOf(want[r]);
            uint256 need = start[r] + fees[r];
            if (have < need) revert StrategyDidNotRepay(want[r], have, need);
        }

        if (native) _wrap(loan, want);
    }

    function _unwrap(Loan calldata loan, address[] memory want) private {
        uint256 m = loan.legs.length;
        for (uint256 i; i < m; ++i) {
            Leg calldata l = loan.legs[i];
            // a lender of native ETH itself needs no unwrapping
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

    /// Own balances a loan can touch: the tokens asked for, plus every
    /// wrapped-native token when native ETH is one of them.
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
            mstore(list, k) // trim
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

    /// What must be paid back per token: amount + all its fees. Reverts with
    /// NotEnoughLiquidity if the sources cannot cover one of them.
    function quote(address[] calldata tokens_, uint256[] calldata amounts)
        external
        view
        returns (uint256[] memory repay)
    {
        return _quote(tokens_, amounts, new address[](0));
    }

    function quoteWith(address[] calldata tokens_, uint256[] calldata amounts, address[] calldata skip)
        external
        view
        returns (uint256[] memory repay)
    {
        return _quote(tokens_, amounts, skip);
    }

    /// The most of one token that can be borrowed right now, on its own.
    function available(address token) external view returns (uint256) {
        return _available(token, new address[](0));
    }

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

    /// The lenders a borrow would use right now, in the order they are
    /// opened, and the total fee per token.
    function plan(address[] calldata tokens_, uint256[] calldata amounts)
        external
        view
        returns (Leg[] memory legs, uint256[] memory fees)
    {
        return _plan(tokens_, amounts, new address[](0));
    }

    function planWith(address[] calldata tokens_, uint256[] calldata amounts, address[] calldata skip)
        external
        view
        returns (Leg[] memory legs, uint256[] memory fees)
    {
        return _plan(tokens_, amounts, skip);
    }

    /// Plans each token in turn. A lender chosen for one token is not used
    /// for the ones after it.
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

    /// The legs covering `amount` of one token, cheapest first. The lenders in
    /// `taken` are already used.
    function _fill(address token, uint256 amount, uint256 index, address[] memory skip, Leg[][] memory taken)
        private
        view
        returns (Leg[] memory legs, uint256 totalFee, uint256 covered)
    {
        // While collecting and sorting, .amount holds what a source can lend
        // and .fee its rate.
        Leg[] memory cand;
        uint256 m;
        if (token == address(0)) {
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

        // insertion sort, in the order _before() gives
        for (uint256 i = 1; i < m; ++i) {
            Leg memory c = cand[i];
            uint256 j = i;
            while (j > 0 && _before(c, cand[j - 1], amount)) {
                cand[j] = cand[j - 1];
                --j;
            }
            cand[j] = c;
        }

        legs = new Leg[](m);
        uint256 k;
        uint256 remaining = amount;
        for (uint256 i; i < m && remaining > 0; ++i) {
            Leg memory c = cand[i];
            // a lender listed under two WETHs, or for native ETH and a WETH,
            // is used once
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
            mstore(legs, k) // trim
        }
        covered = amount - remaining;
    }

    /// A source that reverts when asked what it can lend is left out.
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

    /// Does source `a` come before `b` for a loan of `want`? Here .fee is the
    /// rate and .amount what the source can lend.
    function _before(Leg memory a, Leg memory b, uint256 want) private pure returns (bool) {
        if (a.fee != b.fee) return a.fee < b.fee;
        uint256 coversA = a.amount < want ? a.amount : want;
        uint256 coversB = b.amount < want ? b.amount : want;
        if (coversA != coversB) return coversA > coversB;
        // equal cover: native ETH needs no unwrapping, so it costs less gas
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

    /// wrappedNative = true for a WETH-style token (deposit / withdraw, 1:1
    /// with the native coin). Native loans draw on those.
    function addToken(address token, bool wrappedNative) external onlyOwner whenIdle {
        if (token == address(0)) revert ZeroAddress();
        if (_info[token].listed) revert TokenExists(token);
        _info[token] = TokenInfo(true, wrappedNative, 0);
        _tokens.push(token);
        emit TokenAdded(token, wrappedNative);
    }

    /// Ignore sources of `token` that can lend less than `min` (0 = off), so
    /// that lenders holding dust do not join loans.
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

    /// Register `lender` as a source of `token` through `adapter`, which
    /// checks it on-chain. token = address(0): a lender of native ETH itself.
    /// `param` is adapter-specific; 0 = default.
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

    /// 0 up to MAX_AGGREGATOR_FEE (0.001%), scaled by 1e18.
    function setAggregatorFee(uint256 fee) external onlyOwner whenIdle {
        if (fee > MAX_AGGREGATOR_FEE) revert AggregatorFeeTooHigh(fee, MAX_AGGREGATOR_FEE);
        aggregatorFee = fee;
        emit AggregatorFeeSet(fee);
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

    /// Take out the fees collected and any stray funds. token = address(0) for native ETH.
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

    /// Keep it empty: WETH9 sends with a 2300-gas stipend.
    receive() external payable {}
}
