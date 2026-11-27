# Flow

A **per-block market-maker-quoted AMM**, built as a Uniswap v4 hook.

Passive AMMs price off stale reserves, so they constantly leak value to arbitrageurs when the real
price moves ("on-chain prices are always late"). Flow fixes that: a designated market maker posts a
fresh quote **every block**, and every swap fills against that quote instead of a constant-product
curve. Any Uniswap v4 router can trade the pool like a normal pool — public liquidity provision is
turned off, so all depth comes from the market maker's inventory.

## How it works

Flow is a v4 hook with `beforeSwap` + `beforeSwapReturnDelta` (the "custom curve" pattern):

1. The market maker calls `setQuote(key, price, spreadBps, maxSize0, maxSize1)` — stamped with the
   current block number. `price` is token1 per token0 in raw units scaled by `1e18`.
2. On a swap, `beforeSwap` checks the quote is **fresh** (`block.number ≤ quoteBlock + maxQuoteAge`),
   computes the output from the quote minus the spread, and makes the hook the counterparty: it
   `take`s the input currency from the PoolManager and `settle`s the output from inventory, returning
   a `BeforeSwapDelta` that zeroes out the pool's native curve.
3. `beforeAddLiquidity` reverts — there is no public LP to pick off.

Exact-input swaps only. The market maker funds depth with `deposit(currency, amount)` and pulls it
with `withdraw(currency, amount, to)`.

## Trust model (read this)

This is a **proprietary** AMM. The market maker is trusted to quote honestly: they set the price, so
they can set a bad one. That is by design — Flow replaces an open passive curve with an accountable
quoter, the same shape as an RFQ/PropAMM venue. The owner can change the market maker, set
`maxQuoteAge`, and pause. Takers are protected by the router's own `amountOutMin` slippage check and
by the freshness bound; they are **not** protected from a malicious market maker, so the market maker
must be a party the pool's users trust (or a contract with its own constraints).

## Build & test

```sh
# dependencies (Foundry)
forge install Uniswap/v4-core Uniswap/v4-periphery foundry-rs/forge-std transmissions11/solmate OpenZeppelin/openzeppelin-contracts
forge build
forge test -vvv
```

(The `lib/` deps are git submodules — a fresh clone needs `git submodule update --init --recursive`
or the `forge install` line above.)

## Deploy

A v4 hook must live at an address whose low bits encode its permissions, so deployment mines a CREATE2
salt (`script/DeployFlow.s.sol` uses `HookMiner`).

```sh
export POOL_MANAGER=0x...        # the v4 PoolManager on your chain
export MARKET_MAKER=0x...        # the wallet that posts quotes
export OWNER=0x...               # admin (pause / set MM / set max age)
export MAX_QUOTE_AGE=2           # a quote is valid this many blocks
forge script script/DeployFlow.s.sol --rpc-url $RPC --broadcast
```

Then initialize a pool with Flow as the hook, have the market maker `deposit` inventory and `setQuote`.

## Status — NOT mainnet ready yet

This repo is a complete, type-correct implementation (it compiles against Uniswap v4-core and ships a
full Foundry test suite), but it **has not been audited and has not been run through CI in the
environment it was written in.** A hook that custodies the market maker's inventory and prices every
swap is high-stakes code. Before it touches mainnet liquidity:

1. **`forge test` green** — run the suite and add property/fuzz tests for the pricing and inventory math.
2. **Testnet** — deploy, wire a quoting bot that posts every block, and trade it under load.
3. **Audit** — a professional review of the custom-curve settlement, the decimals assumption in
   `price` (it is raw-unit, so a quoting bot must scale for token decimals), freshness bounds,
   reentrancy, and inventory-drain / griefing paths.

Do not put real funds on an unaudited AMM hook.

## Layout

```
src/Flow.sol                     the hook
src/BaseHook.sol                 minimal self-contained v4 hook base
src/interfaces/IFlow.sol         external interface + Quote struct
src/libraries/CurrencySettler.sol  settle/take helpers (canonical v4 pattern)
test/Flow.t.sol                  Foundry tests
script/DeployFlow.s.sol          CREATE2 deploy with HookMiner
```
