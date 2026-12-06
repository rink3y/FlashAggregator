// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Base} from "./Base.t.sol";
import {FlashAggregator} from "../src/FlashAggregator.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {BalancerV2Adapter} from "../src/adapters/BalancerV2Adapter.sol";
import {BalancerV3Adapter} from "../src/adapters/BalancerV3Adapter.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";
import {ERC3156Adapter} from "../src/adapters/ERC3156Adapter.sol";
import {MorphoAdapter} from "../src/adapters/MorphoAdapter.sol";
import {MockAavePool, MockAToken, MockERC3156Lender, MockBalancerV3Vault} from "./mocks/Lenders.sol";
import {TestStrategy} from "./mocks/TestStrategy.sol";

interface IPoolManagerLike {
    function unlock(bytes calldata data) external returns (bytes memory);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function mint(address to, uint256 id, uint256 amount) external;
}

interface IBalancerVaultLike {
    struct UserBalanceOp {
        uint8 kind;
        address asset;
        uint256 amount;
        address sender;
        address payable recipient;
    }

    function manageUserBalance(UserBalanceOp[] memory ops) external payable;
    function getProtocolFeesCollector() external view returns (address);
}

interface IFeesCollectorLike {
    function setFlashLoanFeePercentage(uint256) external;
}

interface IApprove {
    function approve(address, uint256) external;
}

contract AllowAllAuthorizer {
    function canPerform(bytes32, address, address) external pure returns (bool) {
        return true;
    }
}

/// Shared setup: the aggregator with one lender of every supported protocol,
/// all holding USDC.
///   Real published bytecode: Uniswap V4 PoolManager, Balancer V2 Vault, Morpho Blue
///   (plus Uniswap V2/V3 from Base).
///   Mocks written from the protocol source: Aave V3, ERC-3156, Balancer V3.
abstract contract Protocols is Base {
    string internal constant V4_MANAGER = "node_modules/@uniswap/v4-core/out/PoolManager.sol/PoolManager.json";
    string internal constant BALANCER_V2_VAULT =
        "node_modules/@balancer-labs/v2-deployments/dist/tasks/20210418-vault/artifact/Vault.json";

    UniswapV4Adapter internal v4;
    BalancerV2Adapter internal bal2;
    BalancerV3Adapter internal bal3;
    AaveV3Adapter internal aave;
    ERC3156Adapter internal erc3156;
    MorphoAdapter internal morphoAdapter;

    address internal manager; // Uniswap V4 PoolManager (address(0) when the EVM has no transient storage)
    address internal vault2; // Balancer V2 Vault
    address internal morpho; // Morpho Blue
    MockBalancerV3Vault internal vault3;
    MockAavePool internal aavePool;
    MockERC3156Lender internal lender3156;

    address internal token;

    function setUp() public virtual override {
        super.setUp();
        token = address(usdc);
        address a = address(agg);
        v4 = new UniswapV4Adapter(a);
        bal2 = new BalancerV2Adapter(a);
        bal3 = new BalancerV3Adapter(a);
        aave = new AaveV3Adapter(a);
        erc3156 = new ERC3156Adapter(a);
        morphoAdapter = new MorphoAdapter(a);

        // --- Balancer V2: the real Vault, funded through its own deposit function
        vault2 = _deploy(_artifact(BALANCER_V2_VAULT), abi.encode(new AllowAllAuthorizer(), address(weth1), 0, 0));
        _depositBalancerV2(token, 2_000_000e6);

        // --- Morpho Blue: the real contract, compiled from source
        morpho = deployCode("Morpho.sol:Morpho", abi.encode(owner));
        usdc.mint(morpho, 3_000_000e6);

        // --- Uniswap V4: the real PoolManager, funded through sync/settle
        if (_hasTransientStorage()) {
            manager = _deploy(vm.parseJsonBytes(vm.readFile(V4_MANAGER), ".bytecode.object"), abi.encode(owner));
            IPoolManagerLike(manager).unlock(abi.encode(token, uint256(1_500_000e6)));
        }

        // --- mocks
        vault3 = new MockBalancerV3Vault();
        usdc.mint(address(vault3), 1_200_000e6);
        vault3.donate(token);

        aavePool = new MockAavePool();
        address aToken = aavePool.initReserve(token);
        usdc.mint(aToken, 4_000_000e6);
        MockAToken(aToken).supplied(4_000_000e6);

        lender3156 = new MockERC3156Lender(9); // 0.09%
        lender3156.support(token);
        usdc.mint(address(lender3156), 800_000e6);
    }

    function _hasTransientStorage() internal returns (bool ok) {
        bytes memory init = hex"60005c5000"; // PUSH1 0, TLOAD, POP, STOP
        address probe;
        assembly {
            probe := create(0, add(init, 32), mload(init))
        }
        return probe != address(0);
    }

    function _depositBalancerV2(address t, uint256 amount) internal {
        _give(t, address(this), amount);
        IApprove(t).approve(vault2, amount);
        IBalancerVaultLike.UserBalanceOp[] memory ops = new IBalancerVaultLike.UserBalanceOp[](1);
        ops[0] = IBalancerVaultLike.UserBalanceOp(0, t, amount, address(this), payable(address(this)));
        IBalancerVaultLike(vault2).manageUserBalance(ops);
    }

    /// V4 deposit: pay tokens in and take ERC-6909 claims for them.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address t, uint256 amount) = abi.decode(data, (address, uint256));
        IPoolManagerLike(msg.sender).sync(t);
        _give(t, msg.sender, amount);
        IPoolManagerLike(msg.sender).settle();
        IPoolManagerLike(msg.sender).mint(address(this), uint256(uint160(t)), amount);
        return "";
    }

    function _add(address adapter, address lender) internal {
        vm.prank(owner);
        agg.addSource(token, adapter, lender, 0);
    }

    /// Borrow `amount` from the single registered source and check everyone's books.

    // one V2 pair and one V3 pool for `token`, created by _addEverything()
    address internal pairU;
    address internal poolU;

    /// Registers every lender for `token`: 8 protocols on a Cancun EVM, 7 otherwise.
    function _addEverything() internal {
        pairU = _v2Pair(token, 600_000e6);
        (poolU,) = _v3Pool(token, 100, 500_000e6);
        _addV2(token, pairU);
        _addV3(token, poolU);
        _add(address(aave), address(aavePool));
        _add(address(erc3156), address(lender3156));
        _add(address(bal2), vault2);
        _add(address(bal3), address(vault3));
        _add(address(morphoAdapter), morpho);
        if (manager != address(0)) _add(address(v4), manager);
    }

    function _aToken() internal view returns (address) {
        return aavePool.getReserveData(token).aTokenAddress;
    }
}
