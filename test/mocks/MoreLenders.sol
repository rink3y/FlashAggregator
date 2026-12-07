// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IToken20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function decimals() external view returns (uint8);
}

// =============================================================================
// Solidly-style DEX: a factory that sets the fee, and pools that take it out of
// what comes in before checking their curve. Written from Velodrome's Pool.swap.
// =============================================================================

/// Newer factories (Velodrome V2, Aerodrome): a fee per pool, getFee(pool, stable).
contract MockSolidlyFactory {
    mapping(address => bool) public isPool;
    mapping(address => uint256) public customFee; // 0 = use the default for the pool type
    uint256 public volatileFee = 30;
    uint256 public stableFee = 5;
    bool public isPaused;

    function createPool(address token0, address token1, bool stable) external returns (address pool) {
        pool = address(new MockSolidlyPool(token0, token1, stable));
        isPool[pool] = true;
    }

    function getFee(address pool, bool stable) public view returns (uint256) {
        uint256 custom = customFee[pool];
        return custom != 0 ? custom : (stable ? stableFee : volatileFee);
    }

    function setCustomFee(address pool, uint256 fee) external {
        customFee[pool] = fee;
    }

    function setPause(bool paused) external {
        isPaused = paused;
    }
}

/// Older factories (Thena, Velodrome V1): one fee per pool type, getFee(stable).
contract MockSolidlyFactoryV1 {
    mapping(address => bool) public isPair;
    uint256 public volatileFee = 20;
    uint256 public stableFee = 1;

    function createPair(address token0, address token1, bool stable) external returns (address pool) {
        pool = address(new MockSolidlyPool(token0, token1, stable));
        isPair[pool] = true;
    }

    function getFee(bool stable) external view returns (uint256) {
        return stable ? stableFee : volatileFee;
    }


    function isPaused() external pure returns (bool) {
        return false;
    }
}

/// Equalizer: the fee per pair, as a fraction of 1e18. Its getFee(stable) is a
/// different number altogether and must not be mistaken for basis points.
contract MockEqualizerFactory {
    mapping(address => bool) public isPair;
    uint256 public realFee = 166666666666667; // 1/6000

    function createPair(address token0, address token1, bool stable) external returns (address pool) {
        pool = address(new MockSolidlyPool(token0, token1, stable));
        isPair[pool] = true;
    }

    function getRealFee(address) external view returns (uint256) {
        return realFee;
    }

    function setRealFee(uint256 fee) external {
        realFee = fee;
    }

    function getFee(bool) external pure returns (uint256) {
        return 12500000000000000;
    }
}

/// Ramses: recognisable by pairFee(pair).
contract MockRamsesFactory {
    mapping(address => bool) public isPair;

    function createPair(address token0, address token1, bool stable) external returns (address pool) {
        pool = address(new MockSolidlyPool(token0, token1, stable));
        isPair[pool] = true;
    }

    function pairFee(address) external pure returns (uint256) {
        return 30;
    }

    function getFee(bool) external pure returns (uint256) {
        return 30;
    }
}

interface ISolidlyCallee {
    function hook(address sender, uint256 amount0, uint256 amount1, bytes calldata data) external;
}

contract MockSolidlyPool {
    address public immutable token0;
    address public immutable token1;
    bool public immutable stable;
    address private immutable _factory;
    address public immutable poolFees = address(0xFEE5);
    uint256 private immutable _decimals0;
    uint256 private immutable _decimals1;

    uint256 public reserve0;
    uint256 public reserve1;
    bool private _locked;

    constructor(address token0_, address token1_, bool stable_) {
        token0 = token0_;
        token1 = token1_;
        stable = stable_;
        _factory = msg.sender;
        _decimals0 = 10 ** IToken20(token0_).decimals();
        _decimals1 = 10 ** IToken20(token1_).decimals();
    }

    function getReserves() external view returns (uint256, uint256, uint256) {
        return (reserve0, reserve1, block.timestamp);
    }

    function sync() external {
        reserve0 = IToken20(token0).balanceOf(address(this));
        reserve1 = IToken20(token1).balanceOf(address(this));
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external {
        require(!_locked, "locked");
        _locked = true;
        (bool paused, bytes memory p) = _factory.staticcall(abi.encodeWithSignature("isPaused()"));
        require(!paused || !abi.decode(p, (bool)), "FactoryIsPaused");
        require(amount0Out > 0 || amount1Out > 0, "InsufficientOutputAmount");
        (uint256 r0, uint256 r1) = (reserve0, reserve1);
        require(amount0Out < r0 && amount1Out < r1, "InsufficientLiquidity");

        if (amount0Out > 0) IToken20(token0).transfer(to, amount0Out);
        if (amount1Out > 0) IToken20(token1).transfer(to, amount1Out);
        if (data.length > 0) ISolidlyCallee(to).hook(msg.sender, amount0Out, amount1Out, data);

        uint256 b0 = IToken20(token0).balanceOf(address(this));
        uint256 b1 = IToken20(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - amount0Out ? b0 - (r0 - amount0Out) : 0;
        uint256 in1 = b1 > r1 - amount1Out ? b1 - (r1 - amount1Out) : 0;
        require(in0 > 0 || in1 > 0, "InsufficientInputAmount");

        // fees leave the pool before the curve is checked
        (uint256 fee, uint256 one) = _fee();
        if (in0 > 0) IToken20(token0).transfer(poolFees, (in0 * fee) / one);
        if (in1 > 0) IToken20(token1).transfer(poolFees, (in1 * fee) / one);
        b0 = IToken20(token0).balanceOf(address(this));
        b1 = IToken20(token1).balanceOf(address(this));
        require(_k(b0, b1) >= _k(r0, r1), "K");

        reserve0 = b0;
        reserve1 = b1;
        _locked = false;
    }

    function _fee() private view returns (uint256 fee, uint256 one) {
        one = 10_000;
        (bool ok, bytes memory ret) = _factory.staticcall(abi.encodeWithSignature("getFee(address,bool)", address(this), stable));
        if (!ok) {
            (ok, ret) = _factory.staticcall(abi.encodeWithSignature("getRealFee(address)", address(this)));
            if (ok) one = 1e18;
        }
        if (!ok) (ok, ret) = _factory.staticcall(abi.encodeWithSignature("getFee(bool)", stable));
        require(ok, "no fee");
        fee = abi.decode(ret, (uint256));
    }

    function _k(uint256 x, uint256 y) private view returns (uint256) {
        if (!stable) return x * y;
        uint256 _x = (x * 1e18) / _decimals0;
        uint256 _y = (y * 1e18) / _decimals1;
        uint256 a = (_x * _y) / 1e18;
        uint256 b = (_x * _x) / 1e18 + (_y * _y) / 1e18;
        return (a * b) / 1e18; // x3y + y3x
    }
}

// =============================================================================
// Algebra pool: flash() charges the pool's current swap fee, or a fixed fee on
// deployments that changed it (Camelot). Written from AlgebraPool.flash.
// =============================================================================

interface IAlgebraFlashCallee {
    function algebraFlashCallback(uint256 fee0, uint256 fee1, bytes calldata data) external;
}

contract MockAlgebraPool {
    address public immutable token0;
    address public immutable token1;
    uint128 public liquidity = 1e18;
    uint16 public currentFee = 500;
    uint16 public fixedFlashFee; // 0 = charge the current swap fee

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function globalState()
        external
        view
        returns (uint160 price, int24 tick, uint16 fee, uint16 timepointIndex, uint8 cf0, uint8 cf1, bool unlocked)
    {
        return (uint160(1 << 96), -5, currentFee, 7, 0, 0, true);
    }

    function setFee(uint16 fee) external {
        currentFee = fee;
    }

    function setFixedFlashFee(uint16 fee) external {
        fixedFlashFee = fee;
    }

    function setLiquidity(uint128 liq) external {
        liquidity = liq;
    }

    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external {
        require(liquidity > 0, "L");
        uint256 rate = fixedFlashFee != 0 ? fixedFlashFee : currentFee;
        uint256 fee0 = (amount0 * rate + 999_999) / 1_000_000;
        uint256 fee1 = (amount1 * rate + 999_999) / 1_000_000;
        uint256 before0 = IToken20(token0).balanceOf(address(this));
        uint256 before1 = IToken20(token1).balanceOf(address(this));
        if (amount0 > 0) IToken20(token0).transfer(recipient, amount0);
        if (amount1 > 0) IToken20(token1).transfer(recipient, amount1);
        IAlgebraFlashCallee(msg.sender).algebraFlashCallback(fee0, fee1, data);
        require(IToken20(token0).balanceOf(address(this)) >= before0 + fee0, "F0");
        require(IToken20(token1).balanceOf(address(this)) >= before1 + fee1, "F1");
    }
}

// =============================================================================
// PancakeSwap Infinity vault: lock() -> lockAcquired(), with per-caller debts
// that must all be zero when the callback returns.
// =============================================================================

contract MockInfinityVault {
    address private _locker;
    uint256 private _unsettled;
    mapping(address => mapping(address => int256)) private _delta;
    address private _syncedToken;
    uint256 private _syncedReserve;

    error LockerAlreadySet(address locker);
    error NoLocker();
    error CurrencyNotSettled();
    error SettleNonNativeCurrencyWithValue();

    function getLocker() external view returns (address) {
        return _locker;
    }

    function lock(bytes calldata data) external returns (bytes memory result) {
        if (_locker != address(0)) revert LockerAlreadySet(_locker);
        _locker = msg.sender;
        bool ok;
        (ok, result) = msg.sender.call(abi.encodeWithSignature("lockAcquired(bytes)", data));
        if (!ok) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        if (_unsettled != 0) revert CurrencyNotSettled();
        _locker = address(0);
    }

    function take(address currency, address to, uint256 amount) external {
        if (_locker == address(0)) revert NoLocker();
        _account(msg.sender, currency, -int256(amount));
        bool ok;
        if (currency == address(0)) {
            // the native coin, which the real Vault holds as it is
            (ok,) = to.call{value: amount}("");
        } else {
            // low-level, so tokens that return nothing (USDT) work too
            (ok,) = currency.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        }
        require(ok, "vault: transfer failed");
    }

    function sync(address currency) external {
        _syncedToken = currency;
        _syncedReserve = currency == address(0) ? 0 : IToken20(currency).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        if (_locker == address(0)) revert NoLocker();
        if (_syncedToken == address(0)) {
            paid = msg.value; // native needs no sync, the value is the payment
        } else {
            if (msg.value > 0) revert SettleNonNativeCurrencyWithValue();
            paid = IToken20(_syncedToken).balanceOf(address(this)) - _syncedReserve;
        }
        _account(msg.sender, _syncedToken, int256(paid));
        _syncedToken = address(0);
    }

    /// Liquidity providers' native coin.
    receive() external payable {}

    function _account(address who, address currency, int256 change) private {
        int256 before = _delta[who][currency];
        int256 next = before + change;
        if (before == 0 && next != 0) ++_unsettled;
        if (before != 0 && next == 0) --_unsettled;
        _delta[who][currency] = next;
    }
}

/// Algebra Integral: the pool has fee(), and flash loans cost a flat 0.01%
/// whatever the swap fee is.
contract MockAlgebraIntegralPool is MockAlgebraPool {
    constructor(address token0_, address token1_) MockAlgebraPool(token0_, token1_) {
        fixedFlashFee = 100;
    }

    function fee() external view returns (uint16) {
        return currentFee;
    }
}

// =============================================================================
// A Uniswap V3 fork whose fee moves (Slipstream, Shadow): flash() charges
// whatever fee() says at that moment.
// =============================================================================

interface IV3FlashCallee {
    function uniswapV3FlashCallback(uint256 fee0, uint256 fee1, bytes calldata data) external;
}

contract MockDynamicFeeV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint128 public liquidity = 1e18;
    uint24 public fee = 300;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function setFee(uint24 fee_) external {
        fee = fee_;
    }

    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external {
        uint256 fee0 = (amount0 * fee + 999_999) / 1_000_000;
        uint256 fee1 = (amount1 * fee + 999_999) / 1_000_000;
        uint256 before0 = IToken20(token0).balanceOf(address(this));
        uint256 before1 = IToken20(token1).balanceOf(address(this));
        if (amount0 > 0) IToken20(token0).transfer(recipient, amount0);
        if (amount1 > 0) IToken20(token1).transfer(recipient, amount1);
        IV3FlashCallee(msg.sender).uniswapV3FlashCallback(fee0, fee1, data);
        require(IToken20(token0).balanceOf(address(this)) >= before0 + fee0, "F0");
        require(IToken20(token1).balanceOf(address(this)) >= before1 + fee1, "F1");
    }
}

// =============================================================================
// Euler V2 vault: flashLoan(amount, data) -> onFlashLoan(data), free.
// =============================================================================

contract MockEulerVault {
    address public immutable asset;
    address public hookTarget;
    uint32 public hookedOps;

    error E_FlashLoanNotRepaid();
    error E_OperationDisabled();

    constructor(address asset_) {
        asset = asset_;
    }

    function cash() external view returns (uint256) {
        return IToken20(asset).balanceOf(address(this));
    }

    function hookConfig() external view returns (address, uint32) {
        return (hookTarget, hookedOps);
    }

    function setHookConfig(address target, uint32 ops) external {
        hookTarget = target;
        hookedOps = ops;
    }

    function flashLoan(uint256 amount, bytes calldata data) external {
        if ((hookedOps & (1 << 12)) != 0) revert E_OperationDisabled();
        uint256 before = IToken20(asset).balanceOf(address(this));
        (bool ok,) = asset.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, amount));
        require(ok, "vault: transfer failed");
        (ok,) = msg.sender.call(abi.encodeWithSignature("onFlashLoan(bytes)", data));
        if (!ok) {
            assembly {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
        if (IToken20(asset).balanceOf(address(this)) < before) revert E_FlashLoanNotRepaid();
    }
}

// =============================================================================
// Bancor V3: the network lends out of a separate vault, and takes the money
// back into itself before passing it on. Its fee comes from a settings contract.
// =============================================================================

// How Bancor names native ETH.
address constant BANCOR_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

contract MockBancorVault {
    address public network;

    function setNetwork(address network_) external {
        network = network_;
    }

    function withdrawFunds(address token, address to, uint256 amount) external {
        require(msg.sender == network, "vault: only the network");
        bool ok;
        if (token == BANCOR_ETH) (ok,) = to.call{value: amount}("");
        else (ok,) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        require(ok, "vault: transfer failed");
    }

    receive() external payable {}
}

contract MockBancorSettings {
    mapping(address => uint32) public flashLoanFeePPM;
    mapping(address => bool) public isTokenWhitelisted;

    function setFlashLoanFeePPM(address token, uint32 ppm) external {
        flashLoanFeePPM[token] = ppm;
    }

    function whitelist(address token, bool on) external {
        isTokenWhitelisted[token] = on;
    }
}

contract MockBancorNetwork {
    MockBancorVault public immutable masterVault;
    MockBancorSettings public immutable settings;

    error NotWhitelisted();
    error InsufficientFlashLoanReturn();

    constructor(MockBancorVault vault_, MockBancorSettings settings_) {
        masterVault = vault_;
        settings = settings_;
    }

    function flashLoan(address token, uint256 amount, address recipient, bytes calldata data) external {
        if (!settings.isTokenWhitelisted(token)) revert NotWhitelisted();
        uint256 fee = (amount * settings.flashLoanFeePPM(token)) / 1_000_000; // rounds down
        uint256 before = _own(token);
        masterVault.withdrawFunds(token, recipient, amount);
        (bool ok,) = recipient.call(
            abi.encodeWithSignature("onFlashLoan(address,address,uint256,uint256,bytes)", msg.sender, token, amount, fee, data)
        );
        if (!ok) {
            assembly {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
        uint256 returned = _own(token) - before;
        if (returned < amount + fee) revert InsufficientFlashLoanReturn();
        if (token == BANCOR_ETH) (ok,) = address(masterVault).call{value: returned}("");
        else (ok,) = token.call(abi.encodeWithSelector(0xa9059cbb, address(masterVault), returned));
        require(ok, "network: transfer failed");
    }

    function _own(address token) private view returns (uint256) {
        return token == BANCOR_ETH ? address(this).balance : IToken20(token).balanceOf(address(this));
    }

    /// The repayment of a native loan.
    receive() external payable {}
}
