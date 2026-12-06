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
borrows from the lenders listed in `skip`.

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

| Adapter | `lender` is | `param` | Fee | Tested against |
|---|---|---|---|---|
| `UniswapV2Adapter` | the pair | swap fee in ppm, `0` = 3000 (0.30%) | pair fee (0.30% is really 0.3009%) | real V2 bytecode, plus a renamed-callback fork |
| `UniswapV3Adapter` | the pool | `0` = read from pool; non-zero overrides (ppm) | pool fee | real V3 bytecode, plus a renamed-callback fork |
| `UniswapV4Adapter` | the PoolManager | `0` | free | real PoolManager bytecode |
| `BalancerV2Adapter` | the Vault | `0` | protocol flash fee (usually 0) | real Vault bytecode |
| `MorphoAdapter` | the Morpho contract | `0` | free | real Morpho Blue source |
| `AaveV3Adapter` | the Pool | `0` | `FLASHLOAN_PREMIUM_TOTAL` | a mock written from Aave's `FlashLoanLogic` |
| `ERC3156Adapter` | the lender | `0` | `flashFee()` | the reference lender from the EIP |
| `BalancerV3Adapter` | the Vault | `0` | free | a mock of the Vault's unlock / sendTo / settle |

The last three were not run against the live protocol. **Before trusting any adapter with real
money on your chain, run one small borrow through it** (or a fork test: `forge test --fork-url <RPC>`).

Singletons (V4 PoolManager, Balancer Vault, Aave Pool, Morpho) lend many tokens: add them once per
token you want to borrow from them.

Not supported, and why:

- **Uniswap V1** has no flash loans or flash swaps at all. No contract can borrow from it.
- **Bancor** is not included yet: its contract source was not available to check an adapter against,
  and an adapter written from memory is not something to put money through. It fits the adapter
  interface (it has a `flashLoan` with a callback), so it is one small file once checked against the
  deployed contract.
- **Native ETH held inside Uniswap V4** is not borrowed directly; native mode goes through WETH tokens.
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

`npm install` brings Foundry with it; `npm run forge -- <args>` runs it. If you already have Foundry
installed, plain `forge <args>` does the same.

The first test run uses the `paris` EVM (works on every chain). The second uses Cancun, which the
real Uniswap V4 PoolManager needs; on `paris` those two tests are skipped.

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

Also: `addSources(...)` (batch), `removeSource(token, lender)`, `removeToken(token)`,
`transferOwnership(newOwner)` + `acceptOwnership()`, `rescue(token, to, amount)`.

### Read-only helpers

Use `token = address(0)` for the combined native book.

| Call | Returns |
|---|---|
| `quote(token, amount)` | total you must pay back (amount + all fees) |
| `available(token)` | the most you can borrow right now |
| `plan(token, amount)` | the exact lenders, amounts and fees a borrow would use |
| `planWith(token, amount, skip)` | the same, leaving out the lenders in `skip` |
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

- **A lender is locked while its loan is open.** A V2 pair or V3 pool you borrowed from will revert
  if your strategy tries to swap on it in the same transaction, the Balancer V2 Vault refuses swaps
  while it is lending, and routers cannot open a second `unlock` on the V4 PoolManager or Balancer V3
  Vault. Put the lenders your strategy trades on in `skip` when you call `borrowWith`.
- **The fee is decided when the transaction runs**, not when you called `quote()`. If the cheap
  liquidity is gone by then (someone can remove it on purpose), the same call costs more. Pass a
  `maxFee` to `borrowWith`, or check `fee` inside your strategy.
- **A lender that is paused still reports its balance**, so a loan that includes it reverts. Skip
  it with `borrowWith` until the owner removes it with `removeSource`.
- **Native mode uses each lender once**, even one that holds two different WETHs, so the native
  book can be a little smaller than the per-token books added together.
- **Every extra lender costs gas and call depth.** A loan spread over many small pools is expensive;
  a strategy that needs a lot of gas should not be run through 15 lenders.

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

The contracts have not had a professional audit.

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
