# FlashAggregator

One call borrows one token or several from every flash-loan lender you have registered, cheapest
lender first, and hands the lot to your contract.

```
borrow(tokens, amounts, strategy, data)
borrowWith(tokens, amounts, strategy, data, maxFees, skip)
```

`tokens` and `amounts` are lists of equal length, one entry per asset. A list of one is an ordinary
single-token loan, and the list has no length limit. `strategy` is your contract. The aggregator
calls its `execute(...)` once, with everything already there.

`borrowWith` adds two guards. It reverts if the fee on `tokens[i]` comes out above `maxFees[i]`,
and it never borrows from a lender listed in `skip`. Pass an empty list to leave either one out.

1,000,000 USDC:

```solidity
address[] memory tokens = new address[](1);
uint256[] memory amounts = new uint256[](1);
tokens[0] = USDC;
amounts[0] = 1_000_000e6;
aggregator.borrow(tokens, amounts, address(this), "");
```

1,000,000 USDC, 500 WETH and 200 native ETH in the same loan:

```solidity
address[] memory tokens = new address[](3);
uint256[] memory amounts = new uint256[](3);
(tokens[0], tokens[1], tokens[2]) = (USDC, WETH, address(0));
(amounts[0], amounts[1], amounts[2]) = (1_000_000e6, 500 ether, 200 ether);
aggregator.borrow(tokens, amounts, address(this), "");
```

The contracts have not been audited.

## Native ETH

`address(0)` in `tokens` means the chain's own coin: ETH, BNB and so on. Your strategy receives one
sum of it and repays the same way. The aggregator collects that sum from two kinds of lender,
cheapest first:

- Uniswap V4, PancakeSwap Infinity and Bancor hold ETH itself. It is borrowed as ETH and repaid as
  ETH.
- Every token registered as wrapped-native is borrowed as WETH and unwrapped for the strategy. On
  the way back the aggregator wraps it again and repays each lender in the WETH it lent.

Native ETH and WETH count as different tokens, so one loan can ask for both. A token can appear in
the list once.

## One lender, one token per loan

Most lenders lock themselves while a loan from them is open. The aggregator therefore borrows from
each lender once per loan. A USDC/WETH pool lends USDC or WETH in a given loan, and so do Aave,
Balancer and Morpho, which hold both.

Tokens choose their lenders in list order. The first token takes the cheapest lenders it can and
the second chooses from what remains, so a token that shares lenders with an earlier one can cost
more, or get less, than it would alone. `plan` and `quote` take the same lists as `borrow` and
return what the loan would use.

## The registry

The core contract contains no protocol and no address. The owner adds everything after deployment:

| To add | Call |
|---|---|
| a token | `addToken(token, wrappedNative)`, with `wrappedNative = true` for a WETH |
| a lender of that token | `addSource(token, adapter, lender, param)` |
| a lender of native ETH | `addSource(address(0), adapter, lender, 0)`, no `addToken` needed |
| a protocol | deploy its adapter; the core stays as it is |

## Layout

```
src/
  FlashAggregator.sol        the core: registry, planning, nested borrowing, repayment
  interfaces/
    IFlashStrategy.sol       what your contract implements to receive a loan
    IFlashAdapter.sol        what an adapter implements
    IFlashCore.sol           what an adapter needs from the core
  adapters/
    BaseAdapter.sol          code shared by all adapters
    UniswapV2Adapter.sol     Uniswap V2 and forks (Sushi, Pancake V2, ...)
    UniswapV3Adapter.sol     Uniswap V3 and forks (Pancake V3, Slipstream, ...)
    UniswapV4Adapter.sol     Uniswap V4 PoolManager
    SolidlyAdapter.sol       Solidly-style pools (Velodrome, Aerodrome, Thena, ...)
    AlgebraAdapter.sol       Algebra pools (QuickSwap V3, Thena Fusion, Camelot, ...)
    PancakeInfinityAdapter.sol  PancakeSwap Infinity Vault
    EulerV2Adapter.sol       Euler V2 vaults
    BancorV3Adapter.sol      Bancor V3
    BalancerV2Adapter.sol    Balancer V2 Vault and forks
    BalancerV3Adapter.sol    Balancer V3 Vault
    AaveV3Adapter.sol        Aave V3 Pool and forks (Spark, ...)
    ERC3156Adapter.sol       any ERC-3156 lender (Maker's DAI flash mint, ...)
    MorphoAdapter.sol        Morpho Blue
  libraries/SafeToken.sol    transfers that also work with USDT
script/Deploy.s.sol          deploys and registers whatever a chain's config file lists and the chain lacks
config/<chain>.json          one file per chain: its tokens, adapters and lenders
deployments/<chain>.json     written by the script: the addresses it deployed
```

A loan runs in four steps:

1. For each token in turn, the core asks every source of that token how much it can lend and at
   what price. It drops empty or broken sources and lenders an earlier token already took, then
   sorts the rest cheapest first, bigger first on a tie.
2. It fills each amount from the top of that list and opens the loans nested, one inside the
   other, so all the money is out at the same moment.
3. In the deepest frame it sends everything to your strategy and calls `execute(...)` once.
4. It checks that every token came back with its fee, then repays each lender as the stack unwinds.

## Supported lenders

| Adapter | `lender` is | `param` | Fee | Run against the live contracts of |
|---|---|---|---|---|
| `UniswapV2Adapter` | the pair | swap fee in ppm, `0` = 3000 (0.30%) | the pair's fee (0.30% works out at 0.3009%) | Uniswap V2, SushiSwap (Ethereum); PancakeSwap V2 with `param` 2500 (BNB Chain); Camelot V2 (Arbitrum) |
| `UniswapV3Adapter` | the pool | `0` = the pool's `fee()`, read on every loan; otherwise a fixed fee in ppm | the pool's fee | Uniswap V3 (Ethereum, Base); PancakeSwap V3 (Ethereum, BNB Chain); Aerodrome Slipstream (Base); Velodrome Slipstream (Optimism); Shadow (Sonic) |
| `UniswapV4Adapter` | the PoolManager | `0` | free | Uniswap V4 (Ethereum, Base, Arbitrum, BNB Chain), tokens and native ETH / BNB |
| `SolidlyAdapter` | the pool, volatile or stable | `0` | whatever the DEX's factory sets, read on every loan | Aerodrome, Equalizer (Base); Velodrome V1 and V2 (Optimism); Thena (BNB Chain) |
| `AlgebraAdapter` | the pool | `0` = the adapter works it out; otherwise a fixed flash fee in ppm | Integral: flat 0.01%. V1: the pool's current swap fee, read on every loan | QuickSwap V3 (Polygon); Thena Fusion (BNB Chain); Camelot V4 (Arbitrum) and SwapX (Sonic), both Integral; Camelot V3 with `param` 100 (Arbitrum) |
| `PancakeInfinityAdapter` | the Vault | `0` | free | PancakeSwap Infinity (BNB Chain, Base), tokens and native BNB / ETH |
| `BalancerV2Adapter` | the Vault | `0` | the protocol flash fee (0 on Ethereum) | Balancer V2 (Ethereum, Base, Arbitrum) |
| `BalancerV3Adapter` | the Vault | `0` | free | Balancer V3 (Ethereum, Base, Arbitrum) |
| `AaveV3Adapter` | the Pool | `0` | `FLASHLOAN_PREMIUM_TOTAL` | Aave V3 (Ethereum, Base, Arbitrum, BNB Chain); Spark (Ethereum) |
| `MorphoAdapter` | the Morpho contract | `0` | free | Morpho Blue (Ethereum, Base) |
| `EulerV2Adapter` | the vault, one per token | `0` | free | Euler V2 (Ethereum) |
| `BancorV3Adapter` | the BancorNetwork | `0` | Bancor's flash-loan fee for the token (0 in December 2026) | Bancor V3 (Ethereum), tokens and native ETH |
| `ERC3156Adapter` | the lender | `0` | `flashFee()` | Maker's DAI flash mint, Aave's GHO flash minter (Ethereum) |

Each adapter ran against the live contracts on a fork of the chains named. The same protocol on
another chain, or another fork of it, can differ in small ways. Run one small borrow through an
adapter on your chain before you trust it with real money.

Uniswap V4, PancakeSwap Infinity and Bancor keep the chain's coin itself. Register the same lender
address a second time, for `address(0)`, and the aggregator lends that coin with no `withdraw()` or
`deposit()` in between. In December 2026 Uniswap V4 held 41,800 ETH on Ethereum, 6,500 on Base and
4,300 on Arbitrum. On BNB Chain it held 14,500 BNB and PancakeSwap Infinity 7,500. Bancor held
1,140 ETH. The other ten adapters refuse `address(0)`.

### Picking an adapter for a fork

- A Uniswap V2 fork with a fixed fee (Sushi, Pancake V2): `UniswapV2Adapter`, with the fee as
  `param`. A renamed callback is fine.
- A Solidly fork, where the factory sets the fee: `SolidlyAdapter`. Deploy one per DEX and give it
  that DEX's pool factory. It follows fee changes by itself and understands the three ways these
  factories report a fee: `getFee(pool, stable)`, `getFee(stable)`, and Equalizer's
  `getRealFee(pool)`. `UniswapV2Adapter` with a fixed `param` also drives these pools, but its
  loans revert as soon as the DEX raises the fee.
- A Uniswap V3 fork (Pancake V3, Slipstream, Shadow): `UniswapV3Adapter` with `param` 0. Several
  of these change their fee from minute to minute, so the adapter reads it on every loan.
- An Algebra pool: `AlgebraAdapter` with `param` 0. Camelot V3 is the one exception found. It is an
  older fork that charges a flat 0.01%, so use `param` 100. Given the wrong fee, the adapter
  reverts with `FeeTooHigh` or overpays the pool. It never takes the difference from anywhere else.
- Euler V2: every vault is its own lender, for its one token. Add the vaults you want.
- Bancor V3: `BancorV3Adapter` takes the addresses of Bancor's network, vault and settings
  contracts in its constructor, because the network does not report them.

### Not supported

- Uniswap V1 has no flash loans or flash swaps.
- Aave V4 went live on Ethereum in March 2026 without flash loans. Its Hub contract has no
  flash-loan function.
- Ramses-style pairs (the factory has `pairFee`) accept a flash swap without the fee the factory
  reports, so planning that fee would overpay. `SolidlyAdapter` refuses them.
- Curve's crvUSD flash lender speaks ERC-3156 but its limit was 0 when checked, so it went
  untested.
- Fee-on-transfer and rebasing tokens break flash-loan accounting. Do not register them.

## Install and test

```bash
npm install
```

```bash
npm test
```

```bash
npm run test:all
```

```bash
npm run test:fork
```

`npm install` brings Foundry with it, and `npm run forge -- <args>` runs it. With Foundry already
installed, plain `forge <args>` does the same.

`npm test` compiles for the `paris` EVM, which every chain supports. `npm run test:all` uses
Cancun, which the real Uniswap V4 PoolManager needs; on `paris` those tests are skipped.
`npm run test:fork` runs against Ethereum, Base, Optimism, BNB Chain, Polygon, Arbitrum and Sonic
as they are at that moment, through public RPCs. Set `ETH_RPC_URL`, `BASE_RPC_URL`,
`OPTIMISM_RPC_URL`, `BSC_RPC_URL`, `POLYGON_RPC_URL`, `ARBITRUM_RPC_URL` or `SONIC_RPC_URL` to use
your own. `FORK_BLOCK` pins the Ethereum block. A public RPC drops a request now and then; run the
suite again.

## Deploy

Every chain has a file in `config/`. Seven ship with the repo: `ethereum.json`, `base.json`,
`bsc.json`, `arbitrum.json`, `optimism.json`, `polygon.json` and `sonic.json`. A file lists the
chain's tokens and, under each adapter, the lenders that adapter serves:

```json
{
  "chainId": 8453,
  "wrappedNative": { "WETH": "0x4200000000000000000000000000000000000006" },
  "tokens": { "USDC": "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" },
  "adapters": {
    "UniswapV2": {
      "contract": "UniswapV2Adapter",
      "sources": [
        { "name": "a pair that charges 0.30%", "lender": "0x<PAIR>", "tokens": ["USDC", "WETH"] },
        { "name": "a pair that charges 0.25%", "lender": "0x<OTHER_PAIR>", "tokens": ["USDC", "WETH"], "param": 2500 }
      ]
    },
    "UniswapV4": {
      "contract": "UniswapV4Adapter",
      "sources": [
        { "name": "Uniswap V4 PoolManager", "lender": "0x498581fF718922c3f8e6A244956aF099B2652b2b", "tokens": ["USDC", "WETH", "NATIVE"] }
      ]
    },
    "Aerodrome": {
      "contract": "SolidlyAdapter",
      "args": ["0x420DD381b31aEf6683db6B902084cB0FFECe40Da"],
      "sources": [
        { "name": "Aerodrome WETH/USDC volatile", "lender": "0xcDAC0d6c6C59727a65F871236188350531885C43", "tokens": ["USDC", "WETH"] }
      ]
    }
  }
}
```

| Field | Meaning |
|---|---|
| `chainId` | the chain this file is for |
| `wrappedNative`, `tokens` | symbol and address of every token to register. The symbols are yours to choose |
| a key under `adapters` | a label for one deployed adapter, also yours to choose |
| `contract` | which contract in `src/adapters/` to deploy for it |
| `args` | constructor arguments after the aggregator's address: the pool factory for `SolidlyAdapter`; network, vault and settings for `BancorV3Adapter`; none for the rest |
| `lender` | the pool, pair or vault |
| `tokens` (in a source) | the tokens this lender lends, by symbol. `NATIVE` registers it for the chain's coin |
| `param` | the `param` column of [Supported lenders](#supported-lenders), usually a fee in ppm. 0 when left out |
| `name` | for whoever reads the file. The script ignores it |

Pools of one adapter can charge different fees, and `param` is where each pool gets its own. For a
Uniswap V2 fork it is the swap fee in ppm: `3000` for 0.30%, `2500` for 0.25%. A pool with no
`param` gets the adapter's default, which is 0.30% for `UniswapV2Adapter`. Set it too low and loans
from that pool revert. Set it too high and the loan overpays the pool. Uniswap V3, Solidly and
Algebra pools need no `param`, because their adapters read the fee from the chain on every loan.
Camelot V3 is the exception and takes `"param": 100`.

The script only adds, so changing `param` on a pool that is already registered has no effect. Call
`removeSource(token, lender)` first and run the script again.

One command deploys a chain:

```bash
npm run deploy -- --rpc-url <RPC> --private-key <KEY>
```

The script asks the RPC for its chain id and uses the file with that `chainId`. It deploys the
aggregator if the chain has none, deploys each adapter that is missing, adds the tokens and sources
that are not registered yet, and writes the addresses to `deployments/<chain>.json`.

Run the same command again whenever the file changes. A new pool costs one transaction. A new
adapter costs its deployment and one transaction for its sources. An unchanged file sends nothing
and prints `nothing to do`. Commit `deployments/` so the next run finds the contracts.

To see what a run would do without sending anything, leave out `--broadcast`:

```bash
FOUNDRY_PROFILE=deploy npm run forge -- script script/Deploy.s.sol --rpc-url <RPC> --sender <YOUR_ADDRESS>
```

What the script will and will not do:

- It checks the chain for everything in the record. An address with no code there, or an adapter
  that belongs to another aggregator, is deployed afresh.
- Registration checks each pool on-chain: it has code, it is the right type, and it holds the
  token. A wrong one fails the run with `BadSource(address, reason)` before any transaction is
  sent.
- It only adds. A source taken out of the file stays registered until the owner calls
  `removeSource`. A lender already registered through a different adapter is reported and left as
  it is.
- The sender must be the aggregator's owner. `OWNER=0x...` hands ownership to that address at the
  end of a run, and it must then call `acceptOwnership()`. From then on the new owner runs the
  script.
- For a chain that has no file, add `config/<name>.json` with its `chainId`. `CONFIG=<path>` forces
  a particular file.

The seven files hold the lenders the fork tests run against. Edit them to the tokens and pools you
want before you deploy. `config/original.json` holds the two WETHs and 16 pools of the contract
this project started from. It has no `chainId`, so it is used only with
`CONFIG=config/original.json`.

The contracts compile for `paris`, so they deploy on any chain. The `deploy` profile runs the
script itself on a Cancun EVM, because registering a Uniswap V4 or PancakeSwap Infinity lender
calls contracts that use transient storage.

## Owner calls

Editing the chain's config file and running the deploy script again covers new tokens, pools and
adapters. The same calls by hand use `cast`, which comes with a normal Foundry install
(https://getfoundry.sh). A wallet or a block explorer that can call a contract function does the
same job.

Add a token. The second argument is `true` only for a WETH-style token:

```bash
cast send <AGGREGATOR> "addToken(address,bool)" <USDC> false --rpc-url <RPC> --private-key <KEY>
```

Add a pool for it, with `param` 0 for the default:

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" <USDC> <V3_ADAPTER> <POOL> 0 --rpc-url <RPC> --private-key <KEY>
```

Add a lender of native ETH (Uniswap V4's PoolManager, PancakeSwap Infinity's Vault, Bancor's
network) by registering it for `address(0)`:

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" 0x0000000000000000000000000000000000000000 <V4_ADAPTER> <POOL_MANAGER> 0 --rpc-url <RPC> --private-key <KEY>
```

Add a protocol by deploying its adapter once, then adding sources that use it:

```bash
npm run forge -- create src/adapters/BalancerV2Adapter.sol:BalancerV2Adapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR>
```

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" <USDC> <BALANCER_ADAPTER> <VAULT> 0 --rpc-url <RPC> --private-key <KEY>
```

`SolidlyAdapter` takes a second constructor argument, the DEX's pool factory:

```bash
npm run forge -- create src/adapters/SolidlyAdapter.sol:SolidlyAdapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR> <POOL_FACTORY>
```

`BancorV3Adapter` takes Bancor's three contracts. On Ethereum they are network
`0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB`, vault `0x649765821D9f64198c905eC0B2B037a4a52Bc373`
and settings `0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F`:

```bash
npm run forge -- create src/adapters/BancorV3Adapter.sol:BancorV3Adapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR> <NETWORK> <VAULT> <SETTINGS>
```

The rest of the owner's functions: `addSources(...)` for a batch, `removeSource(token, lender)`,
`removeToken(token)`, `setMinLiquidity(token, min)`, `setAggregatorFee(fee)`,
`transferOwnership(newOwner)` followed by `acceptOwnership()`, and `rescue(token, to, amount)`.

`setMinLiquidity(token, min)` makes the aggregator ignore sources of `token` that can lend less
than `min` at that moment. Every lender in a loan costs gas, and anyone can send 1 wei to an empty
lender to pull it into a loan. Set `min` to an amount that is not worth a lender's gas, for example
1 USDC (`1000000`). The default is 0 and ignores nothing.

## The aggregator's fee

The aggregator charges nothing by default. The owner can set a fee between 0 and 0.001% of the
amount borrowed. The ceiling is the constant `MAX_AGGREGATOR_FEE`, so no owner can go above it.

```solidity
aggregator.setAggregatorFee(1e13);
aggregator.rescue(USDC, treasury, amount);
aggregator.rescue(address(0), treasury, amount);
```

The rate is scaled by 1e18: `1e13` is 0.001%, the maximum, and 0 switches the fee off. At the
maximum, a loan of 1,000,000 USDC pays 10 USDC.

The fee comes on top of the lenders' fees. It is included in the `fees` your strategy receives, in
`quote()` and in the `maxFees` check, so a strategy needs no change. The aggregator takes it in the
coin that was borrowed (ETH for a native loan), rounded down, and keeps it in its own balance.

The owner withdraws collected fees with `rescue`, as in the last two lines above, and only between
loans. A borrower cannot use them to repay. The aggregator records its balance of each token while
it holds the borrowed money, sends that money to the strategy, and after `execute` requires the
recorded balance plus the fee.

## Views

`tokens` and `amounts` are the lists you would give to `borrow`. `address(0)` stands for native
ETH from all its lenders combined.

| Call | Returns |
|---|---|
| `quote(tokens, amounts)` | for each token, the total to pay back: amount plus all fees |
| `plan(tokens, amounts)` | the lenders, amounts and fees a borrow would use, and the fee per token. `index` says which of your tokens a lender serves |
| `available(token)` | the most you can borrow of one token at that moment, borrowed alone |
| `quoteWith(tokens, amounts, skip)` | `quote` without the lenders in `skip` |
| `planWith(tokens, amounts, skip)` | `plan` without the lenders in `skip` |
| `availableWith(token, skip)` | `available` without the lenders in `skip` |
| `tokens()`, `sources(token)`, `sourceCount(token)` | the registry |

`available` looks at one token on its own. To see what is left for a second token after a first,
pass the lenders `plan` chose for the first as `skip` to `availableWith`.

## Writing a strategy

```solidity
import {IFlashStrategy} from "./interfaces/IFlashStrategy.sol";

contract MyStrategy is IFlashStrategy {
    address immutable AGGREGATOR;

    constructor(address aggregator) {
        AGGREGATOR = aggregator;
    }

    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable {
        require(msg.sender == AGGREGATOR && initiator == address(this));

        _trade(tokens, amounts, data);

        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == address(0)) {
                (bool ok,) = payable(msg.sender).call{value: amounts[i] + fees[i]}("");
                require(ok);
            } else {
                IERC20(tokens[i]).transfer(msg.sender, amounts[i] + fees[i]);
            }
        }
    }
}
```

Keep the `require`. Anyone can call `borrow()` and name your contract as the strategy, and without
that check a stranger can make it pay their fees.

`_trade` stands for whatever you do with the money. By the time `execute` runs, every token is in
your contract and native ETH has arrived as `msg.value`. The three lists are in the order you gave
to `borrow`. Before returning, send `amounts[i] + fees[i]` of each token back to `msg.sender`. USDT
returns nothing from `transfer`, so use a safe-transfer library for it;
`src/libraries/SafeToken.sol` is one.

### Locked lenders

A lender is locked while its loan is open. If your strategy trades on a lender, put that lender in
`skip` when you call `borrowWith`. `skip` applies to every token in the loan. An entry is a
lender's address, so what you give up depends on how the protocol is built:

| Lender | Locked during its loan | Skip if you trade there |
|---|---|---|
| Uniswap V2 / V3 forks, Algebra, Solidly pairs | that pool | that pool; the DEX's other pools still lend |
| Euler V2 | that vault | that vault |
| Balancer V2, Bancor V3 | the whole contract, every pool in it | the Vault / the network |
| Uniswap V4, PancakeSwap Infinity | nothing, but the contract cannot be opened twice | nothing if your strategy calls it directly; the contract if you go through a router |
| Balancer V3 | nothing, and the Vault can be opened again | nothing, even through Balancer's own Router |
| Aave, Morpho | nothing | nothing |
| Maker's flash mint (ERC-3156) | a second loan from it | nothing; it has no pools |

A contract that holds every pool lends from one shared balance behind one lock, so it has no
single pool to skip. It is also one lender in the registry, and skipping it leaves all the others.
`test/fork/Locks.t.sol` and `test/fork/Mainnet.t.sol` check every row against the live contracts.

If the plan for a later token reverts with `NotEnoughLiquidity(token, requested, available)`, an
earlier token took the lenders it needed. Change the order, ask for less, or register more
lenders.

A paused lender still reports its balance, so a loan that includes it reverts. Skip it with
`borrowWith` until the owner removes it with `removeSource`.

### Fees move

The fee is set when the transaction runs, and a `quote()` from a block earlier can be stale. Someone
can remove the cheap liquidity on purpose before your transaction lands, and the same call then
costs more. Pass `maxFees` to `borrowWith`, or check `fees` inside your strategy.

### Native loans

A native loan uses each lender once, like any other. A lender that holds two WETHs, or ETH and a
WETH, lends one of them. Uniswap V4 lends its ETH or its WETH, whichever covers more. The native
total can therefore come out a little below the sum of everything registered.

Among lenders at the same price, the one that covers more of the loan goes first. When two cover
it equally, the lender of ETH itself wins, because unwrapping and rewrapping WETH costs gas. On
Ethereum a native loan up to Uniswap V4's balance comes straight from V4. With one lender
registered, 1,000 ETH cost 102k gas from V4, 192k as WETH from Balancer and 223k as WETH from
Morpho.

V4 is then taken for the rest of that loan, and a later token cannot use it. List first the token
that most needs a particular lender, and read `plan` before you send.

### Trading on the lender you borrowed from

Uniswap V4, Balancer V3 and PancakeSwap Infinity stay open during their loan. Your strategy can
`take` or `sendTo` more from the same contract and swap on any of its pools by calling it directly,
as long as it settles its own side. The fork tests do a real round trip during a loan from the same
contract: 100,000 USDC to ETH and back on Uniswap V4, 1,000 USDT to BNB and back on PancakeSwap
Infinity, 5 osETH on Balancer V3.

Routers behave differently. A Uniswap V4 router calls `unlock`, which fails with
`AlreadyUnlocked()`. An Infinity router calls `lock`, which fails with `LockerAlreadySet()`. Both
work once the contract is in `skip`. Balancer V3 lets its Vault be opened again, so Balancer's own
Router works during the loan. If your strategy settles anything on the adapter's behalf, the lender
rejects the whole transaction.

In December 2026 the four Balancer V3 pools checked on Ethereum were paused. The Vault still lends
what it holds, but nobody can trade on a paused pool.

### Number of lenders

Every lender in a loan costs gas and call depth, and so does every token, because each token's
sources are all asked what they can lend. A strategy that needs a lot of gas itself should not run
through 15 small pools. Numbers are under [Gas](#gas).

## Adding a protocol

Copy the smallest adapter, `MorphoAdapter.sol` (42 lines), and fill in four things:

| Function | What it does |
|---|---|
| `prepare(lender, token, param)` | reverts with a reason if this lender cannot lend this token; returns what to store |
| `liquidity(lender, token, param)` | how much can be borrowed at that moment, and the price per unit (1e18 = 100%) |
| `feeOn(lender, token, param, amount)` | the exact fee, rounded the way the lender rounds |
| `_borrow(...)` and the lender's callback | start the loan; in the callback call `_begin(data)`, move the money to the core, call `_handoff(repayTo, ctx)` |

Deploy it with the aggregator's address and register lenders with `addSource(...)`.

## Safety

Each of these has a test.

- Only the lender being borrowed from can trigger an adapter's callback, and only that adapter can
  continue the loan in the core. A strategy cannot fake either, or re-enter `borrow()`.
- The strategy must return `amount + fee` of every token. The aggregator compares against the
  balance it recorded with the borrowed money in hand, so funds it already held cannot cover a
  shortfall. One wei short on one token reverts the whole loan.
- No lender is borrowed from twice in a loan, and a token cannot be listed twice.
- `borrow()` reverts if the aggregator would end with less of any token than it started with. That
  holds whatever the adapters, lenders and strategy do, a lying adapter included.
- A lender that never calls back is caught. A source that cannot report its liquidity is left out
  and does not block the others.
- `borrowWith` refuses a fee above the caller's limit for that token and never touches a skipped
  lender.
- Adapters pass everything on within the same call. Rounding dust is the one exception: the Aave
  adapter can be left with 1 wei per loan. The owner can recover anything that lands in an adapter.
- No approval is left standing after a loan, on the aggregator or on any adapter.
- Amounts of any size, up to the largest number the EVM holds, fail with a named error and never
  with an arithmetic panic. A source that reports absurd numbers is dropped from the plan.
- Tokens or ETH sent to the aggregator or an adapter by anyone, ETH forced in with `selfdestruct`
  included, change nothing. They stay put, no borrower can repay with them, and the owner can
  recover them.
- The aggregator's fee cannot be set above 0.001%. Collected fees leave only through `rescue`,
  which is owner-only and closed while a loan runs. A borrower who repays one unit less, or pays
  the lenders and skips the aggregator, is refused. So is one who calls the owner's functions, the
  callback or a second loan from inside a loan.
- A failed loan leaves no state behind, and the next loan works.

## Tests

| Suite | Files | Covers |
|---|---|---|
| Unit | `test/FlashAggregator.t.sol`, `Admin.t.sol`, `Adapters.t.sol`, `MoreAdapters.t.sol`, `Deploy.t.sol` | every function and adapter, against the real Uniswap V2 / V3 / V4, Balancer V2 and Morpho code and local models of the rest; the deploy script on a first run and on reruns after the config grew |
| Several tokens | `test/MultiToken.t.sol`, `MultiTokenProtocols.t.sol` | loans of two to twelve tokens, with and without native ETH; a lender shared by two tokens serves one; list order; per-token fee limits; `skip`; bad lists; strategies that underpay or re-enter |
| Native ETH | `test/Native.t.sol` | ETH straight from the lenders that hold it, alone and mixed with unwrapped WETH; ranking by price; `skip`; underpaying strategies; forged callbacks; the ten token-only adapters refusing native |
| Aggregator fee | `test/AggregatorFee.t.sol`, `test/fork/MainnetFee.t.sol` | the 0.001% ceiling; exact rounding; the fee in quotes and against `maxFees`; withdrawal by the owner only; borrowers who try to repay with fees held, locally and on mainnet |
| Attacks | `test/Attacks.t.sol` | what an account with no rights can try: forged callbacks through real lenders, repaying one loan with another, a lender that calls back twice, tokens with transfer hooks, overflow at every boundary, dust and donations, forced ETH |
| Invariants | `test/Invariants.t.sol` | 8 properties, 3,200 random actions each per run: after every loan, abuse attempt or donation, no lender, adapter or the aggregator has lost anything and no forged call has succeeded |
| Mainnet | `test/fork/Mainnet.t.sol` | every adapter on Ethereum with 1 wei, an odd amount and the lender's whole balance, in WETH, USDC, USDT and DAI; every lender of a token emptied in one loan; strategies that trade during the loan |
| Mainnet, several tokens | `test/fork/MainnetSeveral.t.sol` | USDC, WETH, USDT, DAI and native ETH in one loan in every order; half of everything all five can give at once (14 lenders); gas |
| Native ETH, live | `test/fork/NativeDirect.t.sol`, `MainnetNative.t.sol` | the native coin from Uniswap V4 (Ethereum, Base, Arbitrum, BNB Chain), PancakeSwap Infinity (BNB Chain, Base) and Bancor V3; all the native ETH on Ethereum in one loan (17 lenders, 507k ETH) |
| Locks | `test/fork/Locks.t.sol` | what each kind of lender locks while it lends, on its own chain |
| Chain configs | `test/fork/Configs.t.sol` | the deploy script with each of the seven files in `config/` on a fork of its chain: every source registers, a second run sends nothing, and half of what the lenders hold of each token is borrowed in one loan |
| Mainnet attacks | `test/fork/MainnetAttacks.t.sol` | the attacks above against the live contracts, plus taking extra from the open Uniswap V4 PoolManager and Balancer V3 Vault, and draining a free lender with its own flash loan |
| Newer versions | `test/fork/NewerVersions.t.sol` | Slipstream and Shadow pools with moving fees, Algebra Integral, Equalizer, Velodrome V1, Euler V2, Bancor V3, GHO, and current deployments on Base, Arbitrum and BNB Chain |
| Other chains | `test/fork/OtherChains.t.sol` | the Solidly, Algebra and PancakeSwap Infinity adapters on Base, Optimism, BNB Chain, Polygon and Arbitrum; a real fee change on Aerodrome |

The tests do not cover your own chain and its pools, where a fork may differ from mainnet, or
tokens that take a fee on transfer or rebase.

### What the live tests changed

Running against real contracts turned up behaviour the local models missed:

- Aave V3 lends less than its aToken holds. Current Aave tracks its own "virtual" balance and
  reverts with an arithmetic panic above it. The adapter reports the smallest of the three numbers
  Aave could mean.
- Algebra pools have no single flash fee. QuickSwap V3 and Thena Fusion charge the pool's swap fee
  of that moment, which moves with the market. Camelot V3 charges a flat 0.01%, and so does every
  Algebra Integral pool. `AlgebraAdapter` tells them apart and reads the fee on every loan.
- Uniswap V3 forks with dynamic fees change them constantly. Aerodrome's WETH/USDC pool charged
  0.0216% and 0.0363% within one hour. `UniswapV3Adapter` used to store the fee when a pool was
  added and now reads `fee()` on every loan.
- Solidly forks report fees in different units and can change them at any time. Equalizer uses a
  fraction of 1e18. `SolidlyAdapter` reads the factory on every loan, and one test changes
  Aerodrome's fee the way its fee manager would and borrows again.
- Bancor V3 sends its callback to the loan's recipient. The adapter names itself as recipient and
  passes the money on.
- Uniswap V4 and PancakeSwap Infinity refuse a second `unlock` / `lock`, so a router fails during
  their loan. Balancer V3 allows it.
- With "bigger first" as the only tie-break, a 500 ETH native loan went to a WETH lender and was
  unwrapped while Uniswap V4 held the same ETH at half the gas. The tie-break now compares how much
  of the loan each lender covers and prefers ETH itself between equals.
- Lending ETH straight from Uniswap V4 and Bancor adds 9% to the native ETH available on Ethereum:
  465k through WETH alone, 507k with them.
- Balancer, Morpho, Uniswap V4 and Maker's flash mint charge nothing, so 1M USDC, 1M USDT, 1M DAI
  or 500 WETH cost only gas.
- Anyone can empty a free lender for the length of one transaction with its own flash loan. A loan
  started inside that transaction then pays the next-cheapest lender. The test shows `maxFees`
  refusing that loan and an unguarded strategy paying for it, which is why the example checks
  `initiator`.

## Gas

The loan in progress never touches storage. It travels through the lenders' callback data and the
core keeps only its hash. The aggregator emits one event per token borrowed (`Borrowed`) and none
per lender, which saves 2.8k gas for every lender in the loan.

Gas used by `borrow()` on local pools (9 V2 pairs on one WETH, 3 V2 pairs and 4 V3 pools on the
other), with a strategy that only repays:

| Loan | Gas |
|---|---|
| 1 token, 1 lender | 203k (V3 pool) / 232k (V2 pair) |
| 1 token, 3 lenders | 411k |
| 1 token, 4 lenders | 469k (V3) / 507k (V2) |
| native, 16 lenders | 2,429k |
| 2 tokens, 1 lender each | 430k |
| 2 tokens, 4 lenders each | 1,047k |
| 1 token + native, 1 lender each | 553k |

On Ethereum mainnet, with every lender in `test/fork/MainnetBase.sol` registered (12 for USDC, 16
for WETH, 9 for USDT, 7 for DAI, 2 for native ETH) and the same strategy:

| Loan | Lenders used | Gas |
|---|---|---|
| 1M USDC | 1 | 0.35M |
| all the USDC there is (728M) | 12 | 1.3M |
| all the WETH there is (464k) | 16 | 1.8M |
| all the native ETH there is (507k: 43k straight, 464k unwrapped) | 17 | 2.2M |
| 1M USDC + 500 WETH + 1M USDT + 1M DAI + 500 ETH | 5 | 1.8M |
| half of what all five can give, at once | 14 | 2.4M |

Planning takes most of a small loan's gas, because every registered source of every token is asked
what it can lend. Registering fewer, deeper lenders makes every loan cheaper.

1,000 native ETH with one lender registered:

| From | How | Gas |
|---|---|---|
| Uniswap V4 | straight, as ETH | 102k |
| Bancor V3 | straight, as ETH | 160k |
| Balancer V2 | as WETH, unwrapped and wrapped again | 192k |
| Morpho | as WETH, unwrapped and wrapped again | 223k |

The aggregator's fee adds 324 gas. The same 1M USDC loan on mainnet used 323,219 gas with the fee
off and 323,543 with it on.
