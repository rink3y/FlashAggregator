# FlashAggregator

Borrow one amount from many flash-loan lenders at once, cheapest first, in a single transaction.

```
borrow(token, amount, strategy, data)
```

- `token` = any registered token (a WETH, USDC, USDT, ...): the strategy receives that token.
- `token` = `0x0000000000000000000000000000000000000000`: **native mode**. Borrows from every token
  registered as wrapped-native, unwraps it all, and hands the strategy native ETH. The strategy pays
  back native ETH; the aggregator re-wraps and repays each lender in the WETH it lent.

```
borrowWith(token, amount, strategy, data, maxFee, skip)
```

The same loan with two guards: it reverts if the total fee would be above `maxFee`, and it never
borrows from the lenders listed in `skip`. Both are optional: `borrow` has neither, and in
`borrowWith` an empty list skips nothing and `type(uint256).max` allows any fee.

Nothing is hardcoded. The core contract knows no protocol and no address. Everything is added by the owner:

| What | How | Meaning |
|---|---|---|
| a token | `addToken(token, wrappedNative)` | this token can be borrowed (`wrappedNative = true` for a WETH) |
| a source | `addSource(token, adapter, lender, param)` | "this lender can lend this token, through this adapter" |
| a protocol | deploy an adapter contract | the core contract never changes |

## How it is built

```
src/
  FlashAggregator.sol        the core: registry, planning, nested borrowing, repayment
  interfaces/
    IFlashStrategy.sol       what YOUR contract implements to receive a loan
    IFlashAdapter.sol        what an adapter implements
    IFlashCore.sol           what an adapter needs from the core
  adapters/
    BaseAdapter.sol          shared plumbing for all adapters
    UniswapV2Adapter.sol     Uniswap V2 + forks (Sushi, Pancake V2, ...)
    UniswapV3Adapter.sol     Uniswap V3 + forks (Pancake V3, ...)
    UniswapV4Adapter.sol     Uniswap V4 PoolManager
    SolidlyAdapter.sol       Solidly-style pools (Velodrome, Aerodrome, Thena, ...)
    AlgebraAdapter.sol       Algebra pools (QuickSwap V3, Thena Fusion, Camelot V3, ...)
    PancakeInfinityAdapter.sol  PancakeSwap Infinity Vault
    EulerV2Adapter.sol       Euler V2 vaults
    BancorV3Adapter.sol      Bancor V3
    BalancerV2Adapter.sol    Balancer V2 Vault + forks
    BalancerV3Adapter.sol    Balancer V3 Vault
    AaveV3Adapter.sol        Aave V3 Pool + forks (Spark, ...)
    ERC3156Adapter.sol       any ERC-3156 lender (Maker DAI flash mint, ...)
    MorphoAdapter.sol        Morpho Blue
  libraries/SafeToken.sol    transfers that also work with USDT
script/Deploy.s.sol          deploys and registers everything in config/sources.json
config/sources.json          YOUR chain's tokens and pools — the only place addresses live
```

One loan, step by step:

1. The core asks every source of the token what it can lend and at what price, skips empty or
   broken ones, and sorts the rest cheapest first (bigger first on a tie).
2. It fills `amount` greedily and opens the loans nested, one inside the other, so the whole
   amount is in hand at once.
3. In the deepest frame it sends `amount` to your strategy and calls `execute(...)`.
4. It repays principal + fee to every lender as the stack unwinds.

## Supported lenders

| Adapter | `lender` is | `param` | Fee | Tested against the live contracts of |
|---|---|---|---|---|
| `UniswapV2Adapter` | the pair | swap fee in ppm, `0` = 3000 (0.30%) | pair fee (0.30% is really 0.3009%) | Uniswap V2, SushiSwap (Ethereum); PancakeSwap V2 with `param` 2500 (BNB Chain); Camelot V2 (Arbitrum) |
| `UniswapV3Adapter` | the pool | `0` = the pool's `fee()`, read for every loan; non-zero = a fixed fee in ppm | pool fee | Uniswap V3 (Ethereum, Base); PancakeSwap V3 (Ethereum, BNB Chain); Aerodrome Slipstream (Base); Velodrome Slipstream (Optimism); Shadow (Sonic) |
| `UniswapV4Adapter` | the PoolManager | `0` | free | Uniswap V4 (Ethereum, Base, Arbitrum, BNB Chain) |
| `SolidlyAdapter` | the pool, volatile or stable | `0` | the fee the DEX's factory sets, read for every loan | Aerodrome, Equalizer (Base); Velodrome V1 and V2 (Optimism); Thena (BNB Chain) |
| `AlgebraAdapter` | the pool | `0` = worked out by the adapter; non-zero = a fixed flash fee in ppm | Integral: flat 0.01%. V1: the pool's current swap fee, read for every loan | QuickSwap V3 (Polygon); Thena Fusion (BNB Chain); Camelot V4 (Arbitrum) and SwapX (Sonic), both Integral; Camelot V3 with `param` 100 (Arbitrum) |
| `PancakeInfinityAdapter` | the Vault | `0` | free | PancakeSwap Infinity (BNB Chain, Base) |
| `BalancerV2Adapter` | the Vault | `0` | protocol flash fee (usually 0) | Balancer V2 (Ethereum, Base, Arbitrum) |
| `BalancerV3Adapter` | the Vault | `0` | free | Balancer V3 (Ethereum, Base, Arbitrum) |
| `AaveV3Adapter` | the Pool | `0` | `FLASHLOAN_PREMIUM_TOTAL` | Aave V3 (Ethereum, Base, Arbitrum, BNB Chain); Spark (Ethereum) |
| `MorphoAdapter` | the Morpho contract | `0` | free | Morpho Blue (Ethereum, Base) |
| `EulerV2Adapter` | the vault (one per token) | `0` | free | Euler V2 (Ethereum) |
| `BancorV3Adapter` | the BancorNetwork | `0` | Bancor's flash-loan fee for the token (0 today) | Bancor V3 (Ethereum) |
| `ERC3156Adapter` | the lender | `0` | `flashFee()` | MakerDAO's DAI flash mint, Aave's GHO flash minter (Ethereum) |

Every adapter has been run against the live contracts on a fork of the chain named (see
[Tests](#tests)). The same protocol on another chain, or another fork of it, can differ in small
ways. **Before trusting an adapter with real money on your chain, run one small borrow through it
there.**

Which adapter for a fork:

- **A Uniswap V2 fork with a fixed fee** (Sushi, Pancake V2, ...): `UniswapV2Adapter`, with the fee
  as `param`. A renamed callback is fine.
- **A Solidly fork** (stable and volatile pools, fee set by the factory): `SolidlyAdapter`. Deploy
  one per DEX, giving it that DEX's pool factory; it then follows fee changes by itself. It
  understands the three ways these factories report a fee: `getFee(pool, stable)` and
  `getFee(stable)` in basis points, and Equalizer's `getRealFee(pool)`.
  `UniswapV2Adapter` with the fee as `param` also drives these pools, but the loan reverts as soon
  as the DEX raises the fee.
- **A Uniswap V3 fork** (Pancake V3, Slipstream, Shadow, ...): `UniswapV3Adapter`. On several of
  these the fee changes from minute to minute, which is why it is read for every loan.
- **An Algebra pool** (no fee tiers): `AlgebraAdapter` with `param` 0. The one exception found is
  Camelot V3, an older fork that charges a flat 0.01%: use `param` 100. Told the wrong fee, the
  adapter reverts with `FeeTooHigh` or pays the pool more than it asked; it never takes the
  difference from anywhere else.
- **Euler V2:** every vault is its own lender, for its one token. Add the vaults you want.
- **Bancor V3:** `BancorV3Adapter` is deployed with the addresses of Bancor's network, vault and
  settings contracts, because the network does not report them.

Not supported, and why:

- **Uniswap V1** has no flash loans or flash swaps at all. No contract can borrow from it.
- **Aave V4** (live on Ethereum since March 2026): its Hub contract has no flash-loan function, and
  its launch notes say flash loans were not enabled at launch. There is nothing to borrow from yet.
- **Ramses-style pairs** (the factory has `pairFee`): they let a flash swap go without the fee the
  factory reports, so planning that fee would overpay. `SolidlyAdapter` refuses them.
- **Curve's crvUSD flash lender** is an ERC-3156 lender but lends nothing at the moment (its limit
  is 0), so it could not be tested.
- **Native ETH / BNB held inside Uniswap V4, PancakeSwap Infinity or Bancor** is not borrowed
  directly; native mode goes through WETH tokens.
- **Fee-on-transfer and rebasing tokens** break the accounting of any flash loan; don't register them.

## Use it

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

`npm install` brings Foundry with it; `npm run forge -- <args>` runs it. If you already have Foundry
installed, plain `forge <args>` does the same.

The first test run uses the `paris` EVM (works on every chain). The second uses Cancun, which the
real Uniswap V4 PoolManager needs; on `paris` those two tests are skipped. The third runs the
tests against the live chains as they are right now (Ethereum, Base, Optimism, BNB Chain, Polygon,
Arbitrum, Sonic) through public RPCs. To use your own, set `ETH_RPC_URL`, `BASE_RPC_URL`,
`OPTIMISM_RPC_URL`, `BSC_RPC_URL`, `POLYGON_RPC_URL`, `ARBITRUM_RPC_URL` or `SONIC_RPC_URL`;
`FORK_BLOCK` pins the Ethereum block. A public RPC sometimes drops a request; run it again.

### Deploy

Put your chain's tokens and pools in `config/sources.json` (it ships with the two WETHs and 16 pools
from the original contract), then:

```bash
npm run forge -- script script/Deploy.s.sol --rpc-url <RPC> --private-key <KEY> --broadcast
```

Every pool is checked on-chain while it is registered (has code, right type, really holds that
token). If one is wrong the deploy reverts with `BadSource(address, reason)`.

Contracts are compiled for the `paris` EVM by default so they deploy on any chain.

### Add things later

These use `cast`, which comes with a normal Foundry install (https://getfoundry.sh); any wallet or
block explorer that can call a contract function works just as well.

A new token (second argument `true` only for a WETH-style token):

```bash
cast send <AGGREGATOR> "addToken(address,bool)" <USDC> false --rpc-url <RPC> --private-key <KEY>
```

A new pool for it (`param` 0 = default):

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" <USDC> <V3_ADAPTER> <POOL> 0 --rpc-url <RPC> --private-key <KEY>
```

A new protocol — deploy its adapter once, then add sources that use it:

```bash
npm run forge -- create src/adapters/BalancerV2Adapter.sol:BalancerV2Adapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR>
```

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" <USDC> <BALANCER_ADAPTER> <VAULT> 0 --rpc-url <RPC> --private-key <KEY>
```

`SolidlyAdapter` takes one more constructor argument, the DEX's pool factory:

```bash
npm run forge -- create src/adapters/SolidlyAdapter.sol:SolidlyAdapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR> <POOL_FACTORY>
```

`BancorV3Adapter` takes Bancor's three contracts (on Ethereum: network
`0xeEF417e1D5CC832e619ae18D2F140De2999dD4fB`, vault `0x649765821D9f64198c905eC0B2B037a4a52Bc373`,
settings `0x83E1814ba31F7ea95D216204BB45FE75Ce09b14F`):

```bash
npm run forge -- create src/adapters/BancorV3Adapter.sol:BancorV3Adapter --rpc-url <RPC> --private-key <KEY> --broadcast --constructor-args <AGGREGATOR> <NETWORK> <VAULT> <SETTINGS>
```

Also: `addSources(...)` (batch), `removeSource(token, lender)`, `removeToken(token)`,
`setMinLiquidity(token, min)`, `transferOwnership(newOwner)` + `acceptOwnership()`,
`rescue(token, to, amount)`.

`setMinLiquidity(token, min)` makes the aggregator ignore sources of `token` that can lend less than
`min` right now. Every lender in a loan costs gas, and anyone can send 1 wei to an empty lender to
make it join a loan. Set it to an amount not worth a lender's gas (for example 1 USDC = `1000000`).
The default, 0, ignores nothing.

### Read-only helpers

Use `token = address(0)` for the combined native book.

| Call | Returns |
|---|---|
| `quote(token, amount)` | total you must pay back (amount + all fees) |
| `available(token)` | the most you can borrow right now |
| `plan(token, amount)` | the exact lenders, amounts and fees a borrow would use |
| `quoteWith(token, amount, skip)` | `quote`, leaving out the lenders in `skip` |
| `availableWith(token, skip)` | `available`, leaving out the lenders in `skip` |
| `planWith(token, amount, skip)` | `plan`, leaving out the lenders in `skip` |
| `tokens()`, `sources(token)`, `sourceCount(token)` | the registry |

## Write a strategy

```solidity
import {IFlashStrategy} from "./interfaces/IFlashStrategy.sol";

contract MyStrategy is IFlashStrategy {
    address immutable AGGREGATOR;

    function execute(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        payable
    {
        // Anyone can call borrow() and name your contract. Without this check
        // a stranger can make your strategy pay their fees.
        require(msg.sender == AGGREGATOR && initiator == address(this));

        // ... use the money ...

        if (token == address(0)) {
            (bool ok,) = payable(msg.sender).call{value: amount + fee}("");
            require(ok);
        } else {
            IERC20(token).transfer(msg.sender, amount + fee);
        }
    }
}
```

Things to know:

- **A lender is locked while its loan is open.** Put the lenders your strategy trades on in `skip`
  when you call `borrowWith`. A `skip` entry is a lender's address, so how much you give up depends
  on how the protocol is built:

  | Lender | What is locked during its loan | What to skip if you trade there |
  |---|---|---|
  | Uniswap V2 / V3 forks, Algebra, Solidly pairs | only that pool | only that pool; the DEX's other pools still lend |
  | Euler V2 | only that vault | that vault |
  | Balancer V2, Bancor V3 | the whole contract, every pool in it | the Vault / the network |
  | Uniswap V4, PancakeSwap Infinity | nothing: the contract is open, but cannot be opened twice | nothing if your strategy calls it directly; the contract if you go through a router |
  | Balancer V3 | nothing: the Vault is open and can be opened again | nothing, even through Balancer's own Router |
  | Aave, Morpho | nothing | nothing |
  | Maker's flash mint (ERC-3156) | only a second loan from it | nothing: it has no pools |

  A contract that holds every pool lends from one shared balance and has one lock, so there is no
  single pool inside it to skip. It is also one lender in the registry: skipping it leaves all the
  others. Every row is tested against the live contracts (`test/fork/Locks.t.sol`, and
  `test/fork/Mainnet.t.sol` for Uniswap V2, Uniswap V4 and Balancer V2).
- **The fee is decided when the transaction runs**, not when you called `quote()`. If the cheap
  liquidity is gone by then (someone can remove it on purpose), the same call costs more. Pass a
  `maxFee` to `borrowWith`, or check `fee` inside your strategy.
- **A lender that is paused still reports its balance**, so a loan that includes it reverts. Skip
  it with `borrowWith` until the owner removes it with `removeSource`.
- **Native mode uses each lender once**, even one that holds two different WETHs, so the native
  book can be a little smaller than the per-token books added together.
- **Every extra lender costs gas and call depth.** A loan spread over many small pools is expensive;
  a strategy that needs a lot of gas should not be run through 15 lenders. On mainnet, borrowing
  every registered WETH lender dry (16 lenders) used about 2.4M gas.
- **Your strategy may use an unlocked lender itself.** While a Uniswap V4, Balancer V3 or
  PancakeSwap Infinity loan is open, your strategy can `take` / `sendTo` more from the same
  contract and swap on any of its pools by calling it directly, as long as it settles its own side.
  Tested live with a real round trip during a loan from the same contract: 100,000 USDC to ETH and
  back on Uniswap V4, 1,000 USDT to BNB and back on PancakeSwap Infinity, 5 osETH on Balancer V3.
  A router is different. On Uniswap V4 it calls `unlock`, which fails with `AlreadyUnlocked()`, and
  on Infinity it calls `lock`, which fails with `LockerAlreadySet()`, until the contract is in
  `skip`. Balancer V3 lets its Vault be opened again, so Balancer's own Router works during the
  loan. Settling anything on the adapter's behalf makes the lender reject the whole transaction.
- **Balancer has its V3 pools paused on Ethereum right now** (the four checked all are). The Vault
  still lends what it holds, but nobody can trade on a paused pool, with or without a loan. The
  Balancer V3 trading test shows the refusal, then unpauses one pool in the fork the way Balancer's
  governance would.

## Add a protocol

Copy the smallest adapter (`MorphoAdapter.sol`, 44 lines) and fill in four things:

| Function | Does |
|---|---|
| `prepare(lender, token, param)` | reverts with a reason if this lender can't lend this token; returns what to store |
| `liquidity(lender, token, param)` | how much can be borrowed now, and the price per unit (1e18 = 100%) |
| `feeOn(lender, token, param, amount)` | the exact fee, rounded the way the lender rounds |
| `_borrow(...)` + the lender's callback | start the loan; in the callback call `_begin(data)`, get the money to the core, call `_handoff(repayTo, ctx)` |

Then deploy it with the aggregator's address and `addSource(...)`.

## Safety properties (each has a test)

- Only the lender being borrowed from can trigger an adapter's callback; only that adapter can
  continue the loan in the core. A strategy cannot fake either one, or re-enter `borrow()`.
- The strategy must return `amount + fee`, measured so that funds already sitting in the aggregator
  can never cover for it.
- Whatever adapters, lenders and the strategy do, `borrow()` reverts if the aggregator ends with
  less than it started with — even a lying adapter cannot drain it.
- A lender that never calls back is caught; a source that cannot even report its liquidity is left
  out instead of blocking the others.
- `borrowWith` refuses a fee above the caller's ceiling and never touches a skipped lender.
- Adapters pass everything on within the same call. The one exception is rounding dust: the Aave
  adapter can be left with 1 wei per loan. The owner can recover anything that ends up in an adapter.
- No approval is left standing after a loan, on the aggregator or on any adapter.
- Amounts of any size, up to the largest number the EVM holds, fail with a named error and never an
  arithmetic panic. A source that reports absurd numbers is dropped from the plan.
- Funds sent to the aggregator or an adapter by anyone (tokens, ETH, ETH forced in with
  `selfdestruct`) change nothing: they stay put, no borrower can use them to repay, and the owner
  can recover them.
- A failed loan leaves no state behind; the next loan works.

The contracts have not had a professional audit.

## Tests

| Suite | Where | What it does |
|---|---|---|
| Unit | `test/FlashAggregator.t.sol`, `Admin.t.sol`, `Adapters.t.sol`, `MoreAdapters.t.sol`, `Deploy.t.sol` | every function and adapter, against the real Uniswap V2 / V3 / V4, Balancer V2 and Morpho code and local models of the rest |
| Attacks | `test/Attacks.t.sol` | what an account with no special rights can try: forged callbacks through the real lenders, repaying one loan with another, strategies that are not strategies, a lender that calls back twice, a token with transfer hooks, overflow and underflow at every boundary, dust and donation griefing, forced ETH |
| Invariants | `test/Invariants.t.sol` | random sequences of loans, abuse attempts, donations and forced ETH (7 properties, 3,200 random actions each per run), checking after every action that no lender, adapter or the aggregator lost anything and no forged call ever succeeded |
| Mainnet | `test/fork/Mainnet.t.sol` | every adapter against the live contracts on Ethereum: 1 wei, an odd amount and the lender's whole balance, for WETH, USDC, USDT and DAI; all lenders of a token emptied in one loan; native ETH; strategies that really trade during the loan (on a skipped V2 pair, directly on Uniswap V4 while borrowing from it, through a V4 router with the PoolManager skipped); the Balancer V2 lock; random amounts |
| Locks | `test/fork/Locks.t.sol` | what each kind of lender locks while it lends, on its own chain: Uniswap V3, Algebra and Aerodrome lock only the pool that lends and Euler V2 only the vault; Bancor V3 locks trades, deposits and loans in every token; a strategy really trades on Balancer V3 (directly and through Balancer's Router) and on PancakeSwap Infinity while borrowing from them; an Infinity router needs the Vault skipped; Aave and Morpho lock nothing |
| Mainnet attacks | `test/fork/MainnetAttacks.t.sol` | the attacks above against the live contracts, plus what only they allow: taking extra from the unlocked Uniswap V4 PoolManager and Balancer V3 Vault, meddling with their settlement, draining a free lender in the same transaction with its own flash loan, donating to every lender |
| Newer versions | `test/fork/NewerVersions.t.sol` | the newer versions and remaining variants, live: Slipstream and Shadow pools whose fee moves, Algebra Integral, Equalizer and Velodrome V1, Euler V2, Bancor V3 (including a fee set by Bancor's own admin), GHO; and the current Uniswap V3 / V4, PancakeSwap V2 / V3, Aave V3, Morpho and Balancer deployments on Base, Arbitrum and BNB Chain |
| Other chains | `test/fork/OtherChains.t.sol` | the Solidly, Algebra and PancakeSwap Infinity adapters against the live contracts on Base, Optimism, BNB Chain, Polygon and Arbitrum: 1 wei, an odd amount and everything the lender has; the planned fee compared with what the pool itself asks; a real fee change on Aerodrome; taking extra from the open PancakeSwap vault |

What the mainnet tests found, and what was changed:

- **Aave V3 lends less than its aToken holds.** Current Aave counts its own "virtual" balance and
  reverts with an arithmetic panic above it. The adapter now reports the smallest of the three
  numbers Aave could mean, so a loan of everything `available()` reports goes through.
- **Algebra pools do not have one flash fee.** QuickSwap V3 and Thena Fusion charge whatever the
  pool's swap fee is at that moment, and it moves with the market; Camelot V3 charges a flat 0.01%.
  A fixed fee, as the Uniswap V3 adapter uses, would have failed or overpaid as soon as the fee
  moved, so `AlgebraAdapter` reads it from the pool for every loan.
- **Concentrated-liquidity forks of Uniswap V3 change their fee constantly.** Aerodrome's WETH/USDC
  pool charged 0.0216% and 0.0363% within the same hour. `UniswapV3Adapter` used to store the fee
  when a pool was added; it now reads `fee()` for every loan, which gives the same fee as before on
  Uniswap itself and is the only thing that works on Slipstream and Shadow.
- **Algebra Integral charges a flat 0.01%** on flash loans whatever its swap fee is. The adapter
  recognises Integral pools and plans exactly that.
- **Bancor V3 calls back the recipient of the loan, not the caller.** The adapter names itself as
  the recipient and passes the money on.
- **Solidly forks do not agree on how a fee is reported**, or even on charging one: Equalizer uses
  a fraction of 1e18, and Ramses's pairs accepted a flash swap repaid without any fee.
- **Solidly-style DEXes can change a pool's fee at any time.** `SolidlyAdapter` reads it from the
  factory for every loan; the test changes Aerodrome's fee the way its fee manager would and
  borrows again.
- **Open lenders differ on being opened twice.** Uniswap V4 and PancakeSwap Infinity refuse a
  second `unlock` / `lock`, so a router fails during their loan; Balancer V3 allows it, so its
  Router works. A strategy that calls the contract itself can trade on all three.
- **Bancor V3 still trades.** With the network skipped, the test's strategy sold LINK for BNT on
  it during a loan from Aave.
- **The cheapest real lenders are free.** Balancer, Morpho, Uniswap V4 and Maker's flash mint charge
  nothing, so loans of ordinary size cost only gas (1M USDC, 1M USDT, 1M DAI, 500 WETH: fee 0).
- **A free lender can be emptied by anyone for the length of one transaction**, with its own flash
  loan, so a loan started inside that transaction pays the next-cheapest lender instead. The test
  shows `maxFee` refusing that loan, and an unguarded strategy paying for it: check `initiator` in
  your strategy, as in the example above.

What the tests do not cover: your own chain and its pools (the forks there may differ from mainnet),
tokens that take a fee on transfer or rebase, and whatever a professional audit would find.

## Gas

The loan in progress is never written to storage: it travels through the lenders' callback data and
only its hash is kept. Measured on the same local pools (9 V2 pairs on one WETH, 3 V2 pairs + 4 V3
pools on the other), gas used by `borrow()` before refunds:

| Loan | Original single contract | This version |
|---|---|---|
| 1 lender | 576k | 306k |
| 3 lenders | 862k | 522k |
| 4 lenders | 1,005k | 583k |
| native, 16 lenders | 2,739k | 2,309k |

The original gets part of its cost back as storage refunds (at most 20% of the transaction), so the
real gap is somewhat smaller than the table, but this version is cheaper in every case measured.

On live chains, borrowing everything every registered lender had, in one loan:

| Chain | Token | Lenders used | Gas |
|---|---|---|---|
| Ethereum | USDC | 12 | 1.9M |
| Ethereum | WETH | 16 | 2.4M |
| Ethereum | native ETH | 16 | 2.7M |
| Base | USDC | 10 | 2.0M |
| Base | WETH | 10 | 1.6M |
| BNB Chain | USDT | 5 | 1.0M |
