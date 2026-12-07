// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

// ---------------------------------------------------------------------------
// Lista Moolah: Morpho Blue's flashLoan with the callback renamed.
// ---------------------------------------------------------------------------
interface IMoolahBorrower {
    function onMoolahFlashLoan(uint256 assets, bytes calldata data) external;
}

contract MockMoolah {
    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        require(assets != 0, "zero assets");
        IERC20Like(token).transfer(msg.sender, assets);
        IMoolahBorrower(msg.sender).onMoolahFlashLoan(assets, data);
        IERC20Like(token).transferFrom(msg.sender, address(this), assets);
    }
}

// ---------------------------------------------------------------------------
// Aave V3 — mirrors FlashLoanLogic.executeFlashLoanSimple of @aave/core-v3:
// validate the reserve, pay out of the aToken, call executeOperation, then
// pull amount + premium from the receiver into the aToken.
// ---------------------------------------------------------------------------
contract MockAToken {
    address public immutable pool;
    address public immutable underlying;
    /// What suppliers are owed. Tokens sent straight here do not count.
    uint256 public totalSupply;

    constructor(address underlying_) {
        pool = msg.sender;
        underlying = underlying_;
    }

    function supplied(uint256 amount) external {
        totalSupply += amount;
    }

    function transferUnderlyingTo(address to, uint256 amount) external {
        require(msg.sender == pool, "only pool");
        IERC20Like(underlying).transfer(to, amount);
    }
}

interface IAaveReceiver {
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool);
}

contract MockAavePool {
    struct ReserveConfigurationMap {
        uint256 data;
    }

    struct ReserveData {
        ReserveConfigurationMap configuration;
        uint128 liquidityIndex;
        uint128 currentLiquidityRate;
        uint128 variableBorrowIndex;
        uint128 currentVariableBorrowRate;
        uint128 currentStableBorrowRate;
        uint40 lastUpdateTimestamp;
        uint16 id;
        address aTokenAddress;
        address stableDebtTokenAddress;
        address variableDebtTokenAddress;
        address interestRateStrategyAddress;
        uint128 accruedToTreasury;
        uint128 unbacked;
        uint128 isolationModeTotalDebt;
    }

    uint256 private constant ACTIVE = 1 << 56;
    uint256 private constant PAUSED = 1 << 60;
    uint256 private constant FLASHLOAN_ENABLED = 1 << 63;

    uint128 public FLASHLOAN_PREMIUM_TOTAL = 5; // 0.05%
    mapping(address => ReserveData) private _reserves;

    // Newer Aave versions keep their own count of each reserve's balance and
    // flash loans cannot exceed it. Off by default, like older versions.
    bool public virtualAccounting;
    mapping(address => uint256) private _virtualBalance;

    function setVirtualBalance(address asset, uint256 amount) external {
        virtualAccounting = true;
        _virtualBalance[asset] = amount;
    }

    function getVirtualUnderlyingBalance(address asset) external view returns (uint128) {
        require(virtualAccounting);
        return uint128(_virtualBalance[asset]);
    }

    function setPremium(uint128 bps) external {
        FLASHLOAN_PREMIUM_TOTAL = bps;
    }

    function initReserve(address asset) external returns (address aToken) {
        aToken = address(new MockAToken(asset));
        _reserves[asset].aTokenAddress = aToken;
        _reserves[asset].configuration.data = ACTIVE | FLASHLOAN_ENABLED | (18 << 48);
    }

    function setConfig(address asset, bool active, bool paused, bool flashEnabled) external {
        _reserves[asset].configuration.data =
            (active ? ACTIVE : 0) | (paused ? PAUSED : 0) | (flashEnabled ? FLASHLOAN_ENABLED : 0);
    }

    function getReserveData(address asset) external view returns (ReserveData memory) {
        return _reserves[asset];
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        ReserveData storage reserve = _reserves[asset];
        uint256 config = reserve.configuration.data;
        require(config & PAUSED == 0, "29"); // RESERVE_PAUSED
        require(config & ACTIVE != 0, "27"); // RESERVE_INACTIVE
        require(config & FLASHLOAN_ENABLED != 0, "91"); // FLASHLOAN_DISABLED

        uint256 premium = (amount * FLASHLOAN_PREMIUM_TOTAL + 5000) / 10000; // percentMul, half-up
        // cumulateToLiquidityIndex divides the premium by the aToken supply
        require(MockAToken(reserve.aTokenAddress).totalSupply() != 0, "division by zero");
        if (virtualAccounting) _virtualBalance[asset] -= amount; // panics above the counted balance
        MockAToken(reserve.aTokenAddress).transferUnderlyingTo(receiver, amount);

        require(
            IAaveReceiver(receiver).executeOperation(asset, amount, premium, msg.sender, params),
            "13" // INVALID_FLASHLOAN_EXECUTOR_RETURN
        );

        _pull(asset, receiver, reserve.aTokenAddress, amount + premium);
        if (virtualAccounting) _virtualBalance[asset] += amount + premium;
    }

    function _pull(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory ret) =
            token.call(abi.encodeWithSelector(IERC20Like.transferFrom.selector, from, to, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "transferFrom failed");
    }
}

// ---------------------------------------------------------------------------
// ERC-3156 — the reference lender from the EIP.
// ---------------------------------------------------------------------------
interface IERC3156Borrower {
    function onFlashLoan(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        returns (bytes32);
}

contract MockERC3156Lender {
    bytes32 public constant CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");
    uint256 public feeBps;
    mapping(address => bool) public supported;

    constructor(uint256 feeBps_) {
        feeBps = feeBps_;
    }

    function support(address token) external {
        supported[token] = true;
    }

    function maxFlashLoan(address token) external view returns (uint256) {
        return supported[token] ? IERC20Like(token).balanceOf(address(this)) : 0;
    }

    function flashFee(address token, uint256 amount) public view returns (uint256) {
        require(supported[token], "FlashLender: Unsupported currency");
        return (amount * feeBps) / 10000;
    }

    function flashLoan(address receiver, address token, uint256 amount, bytes calldata data) external returns (bool) {
        require(supported[token], "FlashLender: Unsupported currency");
        uint256 fee = flashFee(token, amount);
        require(IERC20Like(token).transfer(receiver, amount), "FlashLender: Transfer failed");
        require(
            IERC3156Borrower(receiver).onFlashLoan(msg.sender, token, amount, fee, data) == CALLBACK_SUCCESS,
            "FlashLender: Callback failed"
        );
        require(IERC20Like(token).transferFrom(receiver, address(this), amount + fee), "FlashLender: Repay failed");
        return true;
    }
}

// ---------------------------------------------------------------------------
// Balancer V3 — the Vault's unlock / sendTo / settle accounting: every token
// sent out is a debt, settle() credits whatever arrived since the reserves were
// last recorded, and unlock() reverts unless every debt is back to zero.
// ---------------------------------------------------------------------------
contract MockBalancerV3Vault {
    bool public isUnlocked;
    uint256 private _nonZeroDeltas;
    mapping(address => int256) private _delta;
    mapping(address => uint256) private _reservesOf;

    error VaultIsNotUnlocked();
    error BalanceNotSettled();

    modifier onlyWhenUnlocked() {
        if (!isUnlocked) revert VaultIsNotUnlocked();
        _;
    }

    /// Test helper: books tokens already transferred in as reserves.
    function donate(address token) external {
        _reservesOf[token] = IERC20Like(token).balanceOf(address(this));
    }

    function getReservesOf(address token) external view returns (uint256) {
        return _reservesOf[token];
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        require(!isUnlocked, "reentrant unlock");
        isUnlocked = true;
        bool ok;
        (ok, result) = msg.sender.call(data);
        if (!ok) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        if (_nonZeroDeltas != 0) revert BalanceNotSettled();
        isUnlocked = false;
    }

    function sendTo(address token, address to, uint256 amount) external onlyWhenUnlocked {
        _account(token, int256(amount));
        _reservesOf[token] -= amount;
        IERC20Like(token).transfer(to, amount);
    }

    function settle(address token, uint256 amountHint) external onlyWhenUnlocked returns (uint256 credit) {
        uint256 reservesAfter = IERC20Like(token).balanceOf(address(this));
        credit = reservesAfter - _reservesOf[token];
        _reservesOf[token] = reservesAfter;
        // anything above the hint is treated as a leftover and not credited
        if (credit > amountHint) credit = amountHint;
        _account(token, -int256(credit));
    }

    function _account(address token, int256 change) private {
        int256 before = _delta[token];
        int256 next = before + change;
        if (before == 0 && next != 0) ++_nonZeroDeltas;
        if (before != 0 && next == 0) --_nonZeroDeltas;
        _delta[token] = next;
    }
}

// ---------------------------------------------------------------------------
// Misbehaving lenders, to prove the aggregator catches them.
// ---------------------------------------------------------------------------

/// A "V2 pair" that pays out but never calls its borrower back.
contract SilentPair {
    address public immutable token0;
    address public immutable token1;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (uint112(IERC20Like(token0).balanceOf(address(this))), 1, 0);
    }

    function swap(uint256 amount0Out, uint256, address to, bytes calldata) external {
        IERC20Like(token0).transfer(to, amount0Out);
    }
}

/// Always reverts, whatever it is asked.
contract BrokenLender {
    fallback() external {
        revert("broken");
    }
}

/// An adapter that claims to have borrowed but delivers nothing, and asks for
/// the "repayment" to be sent to itself.
contract RogueAdapter {
    address public immutable core;

    constructor(address core_) {
        core = core_;
    }

    function prepare(address, address, uint96) external pure returns (uint96) {
        return 0;
    }

    function liquidity(address, address, uint96) external pure returns (uint256, uint256) {
        return (type(uint128).max, 0);
    }

    function feeOn(address, address, uint96, uint256) external pure returns (uint256) {
        return 0;
    }

    function borrow(address, address, uint96, uint256, uint256, bytes calldata ctx) external {
        (bool ok, bytes memory ret) =
            core.call(abi.encodeWithSignature("onLoan(address,bytes)", address(this), ctx));
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}
