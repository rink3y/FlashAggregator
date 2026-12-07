# FlashAggregator

Borrow one token or several from many flash-loan lenders at once, cheapest first, in a single
transaction.

```
borrow(tokens, amounts, strategy, data)
```

`tokens` and `amounts` are lists of the same length: one entry per asset you want. Everything
arrives in your strategy together, in **one** call. A list of one is a loan of one token; there is
no upper limit on the length.

- `tokens[i]` = any registered token (a WETH, USDC, USDT, ...): the strategy receives that token.
- `tokens[i]` = `0x0000000000000000000000000000000000000000`: **native**. The strategy is handed
  one sum of native ETH and pays back native ETH. It comes from two kinds of lender, mixed,
  cheapest first:
  - lenders that hold native ETH itself (Uniswap V4, PancakeSwap Infinity, Bancor): their ETH is
    borrowed as it is and paid back as it is;
  - every token registered as wrapped-native: borrowed as WETH, unwrapped for the strategy, wrapped
    again and repaid to each lender in the WETH it lent.
- A token may appear once. Native ETH and WETH are different entries and can be borrowed together.

```
borrowWith(tokens, amounts, strategy, data, maxFees, skip)
```

The same loan with two guards: it reverts if the fee of `tokens[i]` would be above `maxFees[i]`,
and it never borrows from the lenders listed in `skip`. Both are optional: pass an empty list for
either one (`borrow` has neither).

Examples, as a contract would call it:

```solidity
// 1,000,000 USDC
address[] memory tokens = new address[](1);
uint256[] memory amounts = new uint256[](1);
tokens[0] = USDC;
amounts[0] = 1_000_000e6;
aggregator.borrow(tokens, amounts, address(this), "");

// 1,000,000 USDC + 500 WETH + 200 native ETH, all at once
address[] memory tokens = new address[](3);
uint256[] memory amounts = new uint256[](3);
(tokens[0], tokens[1], tokens[2]) = (USDC, WETH, address(0));
(amounts[0], amounts[1], amounts[2]) = (1_000_000e6, 500 ether, 200 ether);
aggregator.borrow(tokens, amounts, address(this), "");
```

**A lender is used once per loan.** Most lenders are locked while a loan from them is open, so a
lender that already lends one of your tokens is not asked for another one, even if it holds both
(the USDC/WETH pool lends USDC *or* WETH, not both; so does Aave, Balancer, Morpho, ...). The tokens
are served in the order you list them: the first one picks its lenders first, the next one picks
from what is left. So when two tokens share lenders, the later one can cost more, or get less, than
it would alone. `plan` and `quote` take the same lists and tell you exactly what you will get.

Nothing is hardcoded. The core contract knows no protocol and no address. Everything is added by the owner:

| What | How | Meaning |
|---|---|---|
| a token | `addToken(token, wrappedNative)` | this token can be borrowed (`wrappedNative = true` for a WETH) |
| a source | `addSource(token, adapter, lender, param)` | "this lender can lend this token, through this adapter" |
| a lender of native ETH | `addSource(address(0), adapter, lender, 0)` | "this lender holds native ETH itself and can lend it" (no `addToken` needed) |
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

1. For each token in turn, the core asks every source of it what it can lend and at what price,
   skips empty or broken ones and the lenders already chosen for an earlier token, and sorts the
   rest cheapest first (bigger first on a tie).
2. It fills each amount greedily and opens all the loans nested, one inside the other, so
   everything is in hand at once.
3. In the deepest frame it sends every amount to your strategy and calls `execute(...)` once.
4. It checks that every token came back with its fee, and repays principal + fee to every lender
   as the stack unwinds.

## Supported lenders

| Adapter | `lender` is | `param` | Fee | Tested against the live contracts of |
|---|---|---|---|---|
| `UniswapV2Adapter` | the pair | swap fee in ppm, `0` = 3000 (0.30%) | pair fee (0.30% is really 0.3009%) | Uniswap V2, SushiSwap (Ethereum); PancakeSwap V2 with `param` 2500 (BNB Chain); Camelot V2 (Arbitrum) |
| `UniswapV3Adapter` | the pool | `0` = the pool's `fee()`, read for every loan; non-zero = a fixed fee in ppm | pool fee | Uniswap V3 (Ethereum, Base); PancakeSwap V3 (Ethereum, BNB Chain); Aerodrome Slipstream (Base); Velodrome Slipstream (Optimism); Shadow (Sonic) |
| `UniswapV4Adapter` | the PoolManager | `0` | free | Uniswap V4 (Ethereum, Base, Arbitrum, BNB Chain), tokens and **native ETH / BNB** |
| `SolidlyAdapter` | the pool, volatile or stable | `0` | the fee the DEX's factory sets, read for every loan | Aerodrome, Equalizer (Base); Velodrome V1 and V2 (Optimism); Thena (BNB Chain) |
| `AlgebraAdapter` | the pool | `0` = worked out by the adapter; non-zero = a fixed flash fee in ppm | Integral: flat 0.01%. V1: the pool's current swap fee, read for every loan | QuickSwap V3 (Polygon); Thena Fusion (BNB Chain); Camelot V4 (Arbitrum) and SwapX (Sonic), both Integral; Camelot V3 with `param` 100 (Arbitrum) |
| `PancakeInfinityAdapter` | the Vault | `0` | free | PancakeSwap Infinity (BNB Chain, Base), tokens and **native BNB / ETH** |
| `BalancerV2Adapter` | the Vault | `0` | protocol flash fee (usually 0) | Balancer V2 (Ethereum, Base, Arbitrum) |
| `BalancerV3Adapter` | the Vault | `0` | free | Balancer V3 (Ethereum, Base, Arbitrum) |
| `AaveV3Adapter` | the Pool | `0` | `FLASHLOAN_PREMIUM_TOTAL` | Aave V3 (Ethereum, Base, Arbitrum, BNB Chain); Spark (Ethereum) |
| `MorphoAdapter` | the Morpho contract | `0` | free | Morpho Blue (Ethereum, Base) |
| `EulerV2Adapter` | the vault (one per token) | `0` | free | Euler V2 (Ethereum) |
| `BancorV3Adapter` | the BancorNetwork | `0` | Bancor's flash-loan fee for the token (0 today) | Bancor V3 (Ethereum), tokens and **native ETH** |
| `ERC3156Adapter` | the lender | `0` | `flashFee()` | MakerDAO's DAI flash mint, Aave's GHO flash minter (Ethereum) |

Every adapter has been run against the live contracts on a fork of the chain named (see
[Tests](#tests)). The same protocol on another chain, or another fork of it, can differ in small
ways. **Before trusting an adapter with real money on your chain, run one small borrow through it
there.**

**Native ETH from the lenders that hold it.** Uniswap V4 and PancakeSwap Infinity pools, and
Bancor, keep the chain's real coin, not its wrapped token. Register the same lender address a second
time, for `address(0)`, and that coin is lent as it is: no `withdraw()`, no `deposit()`. Live, right
now: 41,800 ETH in Uniswap V4 on Ethereum, 6,500 on Base, 4,300 on Arbitrum; 14,500 BNB in Uniswap V4
and 7,500 BNB in PancakeSwap Infinity on BNB Chain; 1,140 ETH in Bancor. Every other adapter refuses
to be registered for `address(0)`.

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

A lender of native ETH (the PoolManager of Uniswap V4, the Vault of PancakeSwap Infinity, Bancor's
network), registered for `address(0)`:

```bash
cast send <AGGREGATOR> "addSource(address,address,address,uint96)" 0x0000000000000000000000000000000000000000 <V4_ADAPTER> <POOL_MANAGER> 0 --rpc-url <RPC> --private-key <KEY>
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
`setMinLiquidity(token, min)`, `setAggregatorFee(fee)`, `transferOwnership(newOwner)` +
`acceptOwnership()`, `rescue(token, to, amount)`.

`setMinLiquidity(token, min)` makes the aggregator ignore sources of `token` that can lend less than
`min` right now. Every lender in a loan costs gas, and anyone can send 1 wei to an empty lender to
make it join a loan. Set it to an amount not worth a lender's gas (for example 1 USDC = `1000000`).
The default, 0, ignores nothing.

### The aggregator's own fee

Off by default. The owner can switch it on, anywhere from 0 to 0.001% of the amount borrowed, and
never higher: the ceiling is a constant in the contract (`MAX_AGGREGATOR_FEE`), so no owner can
raise it.

```solidity
aggregator.setAggregatorFee(1e13);              // 0.001%, the most there is. Scaled by 1e18; 0 = off
aggregator.rescue(USDC, treasury, amount);       // take out USDC fees collected so far
aggregator.rescue(address(0), treasury, amount); // and native ETH ones
```

- It is charged on top of the lenders' fees and is part of the `fees` your strategy is told, of
  `quote()` and of `maxFees`. A strategy needs no change. 0.001% of 1,000,000 USDC is 10 USDC.
- It is taken in the coin that was borrowed (native ETH for a native loan), rounded down, and stays
  in the aggregator until the owner takes it out with `rescue(token, to, amount)`. What has been
  collected is simply the aggregator's balance of that coin.
- Only the owner can take it out, and not during a loan. Nobody else can move it, and a borrower cannot
  count it towards a repayment: what the aggregator already holds is set aside before the strategy
  runs, and the strategy must bring back everything borrowed plus the fees on top of it.

### Read-only helpers

Use `address(0)` for the combined native book. `tokens` and `amounts` are the same lists you would
give to `borrow`.

| Call | Returns |
|---|---|
| `quote(tokens, amounts)` | for each token, the total you must pay back (amount + all its fees) |
| `plan(tokens, amounts)` | the exact lenders, amounts and fees a borrow would use (`index` = which of your tokens a lender serves), and the fee per token |
| `available(token)` | the most you can borrow of one token right now, borrowed alone |
| `quoteWith(tokens, amounts, skip)` | `quote`, leaving out the lenders in `skip` |
| `planWith(tokens, amounts, skip)` | `plan`, leaving out the lenders in `skip` |
| `availableWith(token, skip)` | `available`, leaving out the lenders in `skip` |
| `tokens()`, `sources(token)`, `sourceCount(token)` | the registry |

`available` is for one token on its own. To see what is left for a second token after a first one,
pass the lenders `plan` chose for the first as `skip` to `availableWith`.

## Write a strategy

```solidity
import {IFlashStrategy} from "./interfaces/IFlashStrategy.sol";

contract MyStrategy is IFlashStrategy {
    address immutable AGGREGATOR;

    function execute(
        address initiator,
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external payable {
        // Anyone can call borrow() and name your contract. Without this check
        // a stranger can make your strategy pay their fees.
        require(msg.sender == AGGREGATOR && initiator == address(this));

        // ... everything you borrowed is here now: use it ...

        // give every token back with its fee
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

`execute` is called once per loan. The three lists are in the order you gave to `borrow`; a loan of
one token has lists of length 1. Native ETH arrives as the `msg.value` of the call.

Things to know:

- **A lender lends one token per loan.** See the top of this page. If the plan for your second
  token says `NotEnoughLiquidity(token, requested, available)`, the lenders it needed are already
  lending an earlier token: change the order, ask for less, or register more lenders.
- **A lender is locked while its loan is open.** Put the lenders your strategy trades on in `skip`
  when you call `borrowWith`; `skip` counts for every token in the loan. A `skip` entry is a lender's address, so how much you give up depends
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
  liquidity is gone by then (someone can remove it on purpose), the same call costs more. Pass
  `maxFees` (one limit per token) to `borrowWith`, or check `fees` inside your strategy.
- **A lender that is paused still reports its balance**, so a loan that includes it reverts. Skip
  it with `borrowWith` until the owner removes it with `removeSource`.
- **Native mode uses each lender once**, even one that holds two different WETHs, or native ETH
  and a WETH (Uniswap V4 lends its ETH or its WETH in a loan, whichever covers more), so the native
  book can be a little smaller than everything added together.
- **Free ETH that needs no unwrapping goes first.** Among lenders at the same price, the one that
  covers more of the loan is used first; when two cover it equally, the lender of native ETH itself
  wins, because unwrapping and re-wrapping WETH costs gas. On Ethereum a native loan up to what
  Uniswap V4 holds comes straight from it. With only that one lender registered, 1,000 ETH cost
  102k gas straight from V4, against 192k and 223k borrowed as WETH from Balancer and Morpho.
- **That lender is then taken for the rest of the loan.** In a loan of native ETH and tokens, ETH
  from Uniswap V4 means a later token cannot use V4. List first the token that most needs a
  particular lender, and look at `plan` before you send.
- **Every extra lender costs gas and call depth, and so does every extra token**: each token's
  sources are all asked what they can lend. A loan spread over many small pools is expensive; a
  strategy that needs a lot of gas should not be run through 15 lenders. See [Gas](#gas).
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
- The strategy must return `amount + fee` of every token it borrowed, each measured so that funds
  already sitting in the aggregator can never cover for it. One wei short on one token undoes the
  whole loan.
- No lender is borrowed from twice in a loan, whatever mix of tokens is asked for, and a token
  cannot be listed twice.
- Whatever adapters, lenders and the strategy do, `borrow()` reverts if the aggregator ends with
  less than it started with — even a lying adapter cannot drain it.
- A lender that never calls back is caught; a source that cannot even report its liquidity is left
  out instead of blocking the others.
- `borrowWith` refuses a fee above the caller's ceiling for that token and never touches a skipped
  lender, for any token in the loan.
- Adapters pass everything on within the same call. The one exception is rounding dust: the Aave
  adapter can be left with 1 wei per loan. The owner can recover anything that ends up in an adapter.
- No approval is left standing after a loan, on the aggregator or on any adapter.
- Amounts of any size, up to the largest number the EVM holds, fail with a named error and never an
  arithmetic panic. A source that reports absurd numbers is dropped from the plan.
- Funds sent to the aggregator or an adapter by anyone (tokens, ETH, ETH forced in with
  `selfdestruct`) change nothing: they stay put, no borrower can use them to repay, and the owner
  can recover them.
- The aggregator's fee can never be set above 0.001%. The fees it holds leave only through
  `rescue`, which is owner-only and closed while a loan runs. A borrower who repays less
  by what the aggregator holds, by one unit, or who pays the lenders but not the aggregator, is
  refused; so is one who tries the owner's functions, the callback or a second loan from inside.
- A failed loan leaves no state behind; the next loan works.

The contracts have not had a professional audit.

## Tests

| Suite | Where | What it does |
|---|---|---|
| Unit | `test/FlashAggregator.t.sol`, `Admin.t.sol`, `Adapters.t.sol`, `MoreAdapters.t.sol`, `Deploy.t.sol` | every function and adapter, against the real Uniswap V2 / V3 / V4, Balancer V2 and Morpho code and local models of the rest |
| Several tokens | `test/MultiToken.t.sol`, `MultiTokenProtocols.t.sol` | two, three, four, five and twelve tokens in one loan, with and without native ETH; one callback with everything in hand; exact fees and every lender repaid; a lender shared by two tokens is used for one only (real V3 pool, V2 pair, Balancer V2 Vault, Uniswap V4 PoolManager, Morpho), and the proof of why (the pool and the vaults refuse a second loan); order of the list decides who chooses first; per-token fee limits; skip for all tokens; duplicate tokens and bad lists refused; a strategy that is short on one token, keeps everything, or re-enters; random mixes |
| Native ETH | `test/Native.t.sol` | native ETH straight from the lenders that hold it (the real Uniswap V4 PoolManager, models of PancakeSwap Infinity and Bancor V3), alone and mixed with unwrapped WETH in one loan; only the WETH part is unwrapped; a native lender that charges is ranked by its price and paid its fee in ETH; free ETH goes first when it covers the loan; a lender of ETH and of WETH is used once; with tokens and a WETH in the same loan; skip; no WETH registered at all; dust limit; a strategy one wei short or keeping everything; ETH lying in the aggregator or sent to an adapter; forged callbacks; the ten adapters that hold tokens only refuse native; random amounts |
| Aggregator fee | `test/AggregatorFee.t.sol`, `test/fork/MainnetFee.t.sol` | the fee is 0 by default, owner-only, and refused above 0.001% for any value; it is exactly `amount x rate` rounded down, on top of the lenders' fees, in the quote, in what the strategy is told and against `maxFees`; kept in the coin borrowed (USDC, USDT, DAI, WETH, native ETH from a lender of ETH and from unwrapped WETH); only the owner takes it out (`rescue`), to the address they choose, and not while a loan is open; with fees held, a borrower short by all of them, half, or one unit is refused in tokens and in native ETH; paying the lenders but not the aggregator is refused; one token never covers another; every owner function, the callback, a second loan and `transferFrom` tried from inside a loan; random mixes of honest loans and cheats at random rates, the fees held always equal to the fees of the loans that went through; the same on Ethereum mainnet with the real tokens and lenders |
| Attacks | `test/Attacks.t.sol` | what an account with no special rights can try: forged callbacks through the real lenders, repaying one loan with another, strategies that are not strategies, a lender that calls back twice, a token with transfer hooks, overflow and underflow at every boundary, dust and donation griefing, forced ETH |
| Invariants | `test/Invariants.t.sol` | random sequences of loans of one token and of two to four tokens at once, abuse attempts, donations and forced ETH (8 properties, 3,200 random actions each per run), checking after every action that no lender, adapter or the aggregator lost anything (the lenders of native ETH included) and no forged call ever succeeded |
| Mainnet | `test/fork/Mainnet.t.sol` | every adapter against the live contracts on Ethereum: 1 wei, an odd amount and the lender's whole balance, for WETH, USDC, USDT and DAI; all lenders of a token emptied in one loan; native ETH; strategies that really trade during the loan (on a skipped V2 pair, directly on Uniswap V4 while borrowing from it, through a V4 router with the PoolManager skipped); the Balancer V2 lock; random amounts |
| Mainnet, several tokens | `test/fork/MainnetSeveral.t.sol` | USDC + WETH + USDT + DAI + native ETH in one loan through the live lenders, in every order; half of everything all five can give, at once (14 lenders); the Balancer V2 Vault lending one token per loan; three Uniswap V3 pools each holding two of three tokens, each lending one; borrowed together a token gets less than alone; fee limit per token; one wei short on one of five assets; random mixes of one to five assets; gas |
| Native ETH, live | `test/fork/NativeDirect.t.sol`, `MainnetNative.t.sol` | 1 wei, an odd amount and every coin the lender holds, borrowed as the native coin itself from Uniswap V4 (Ethereum, Base, Arbitrum, BNB Chain), PancakeSwap Infinity (BNB Chain, Base) and Bancor V3 (Ethereum); both native lenders of BNB Chain in one loan with no wrapped token registered; on Ethereum the whole native book in one loan, part straight and part unwrapped (17 lenders, 507k ETH); typical loans coming straight from Uniswap V4; WETH, native ETH and USDC together; a strategy that sells 100 borrowed ETH and buys it back on Uniswap V4 during the loan from V4; a borrower who takes extra ETH from the open PoolManager, keeps the loan, settles for the adapter or is one wei short; forged callbacks; gas of straight against unwrapped |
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
- **A bigger free WETH lender used to win every ordinary native loan.** With "bigger first" as the
  only tie-break, 500 ETH went to a WETH lender and was unwrapped, although Uniswap V4 held the same
  ETH ready to use at half the gas. The tie-break now looks at how much of the loan each lender
  covers, and prefers real ETH between equals.
- **Borrowing native ETH from the lenders that hold it adds 9% to the native book on Ethereum**
  (465k ETH through WETH alone, 507k with Uniswap V4's and Bancor's own ETH).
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
only its hash is kept. Each lender's callback reads it where it lies, without copying it out and
writing it again.

Measured on local pools (9 V2 pairs on one WETH, 3 V2 pairs + 4 V3 pools on the other), gas used by
`borrow()` with a strategy that only repays:

| Loan | Gas |
|---|---|
| 1 token, 1 lender | 203k (V3 pool) / 232k (V2 pair) |
| 1 token, 3 lenders | 411k |
| 1 token, 4 lenders | 469k (V3) / 507k (V2) |
| native, 16 lenders | 2,429k |
| 2 tokens, 1 lender each | 430k |
| 2 tokens, 4 lenders each | 1,047k |
| 1 token + native, 1 lender each | 553k |

The aggregator emits one event per token borrowed (`Borrowed`) and none per lender; a per-lender
event would cost 2.8k for every lender in the loan.

Taking lists costs a loan of one token about 13k more than the version that took a single token
did (219k then for the V2 case), and a loan through many lenders less (2,544k then for the 16).

Against the original single contract this project started from, the earlier comparison stands: on
the same pools, with a test strategy that also stored what it received, the original used 576k for
one lender and 1,005k for four, and the first version of this one 306k and 583k.

On Ethereum mainnet, with every lender in `test/fork/MainnetBase.sol` registered (12 for USDC, 16
for WETH, 9 for USDT, 7 for DAI, 2 for native ETH) and a strategy that only repays:

| Loan | Lenders used | Gas |
|---|---|---|
| 1M USDC | 1 | 0.35M |
| every USDC there is (728M) | 12 | 1.3M |
| every WETH there is (464k) | 16 | 1.8M |
| every native ETH there is (507k: 43k straight, 464k unwrapped) | 17 | 2.2M |
| 1M USDC + 500 WETH + 1M USDT + 1M DAI + 500 ETH | 5 | 1.8M |
| half of what all five can give, at once | 14 | 2.4M |

Most of a small loan's gas is the planning: every registered source of every token asked for is
asked what it can lend. Registering fewer, deeper lenders makes every loan cheaper.

1,000 native ETH from one registered lender, to compare the two ways of borrowing it:

| From | How | Gas |
|---|---|---|
| Uniswap V4 | straight, as ETH | 102k |
| Bancor V3 | straight, as ETH | 160k |
| Balancer V2 | as WETH, unwrapped and wrapped again | 192k |
| Morpho | as WETH, unwrapped and wrapped again | 223k |

The aggregator's own fee costs almost no gas: the same 1M USDC loan on mainnet used 323,219 gas
with the fee off and 323,543 with it on (the borrower holding a little USDC in both cases).
