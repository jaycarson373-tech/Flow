# Flow

[![test](https://github.com/jaycarson373-tech/Flow/actions/workflows/test.yml/badge.svg)](https://github.com/jaycarson373-tech/Flow/actions/workflows/test.yml)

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

## Status

`forge test` runs in CI on every push (`.github/workflows/test.yml`) — **12/12 passing** on Foundry
1.10.1 against Uniswap v4-core: quote pricing (both directions), preview-matches-fill, and every
guard (stale quote, exact-output rejected, disabled, paused, per-swap size cap, no public liquidity,
owner/market-maker access control).

Inventory is held as **ERC-6909 claims** inside the PoolManager (v4 flash accounting). `deposit` and
`withdraw` convert real tokens to/from claims through the unlock callback; swaps take the input as
claims and pay the output by burning claims. (An earlier real-token settlement reverted on every
swap because the PoolManager holds no balance at `beforeSwap` time — the test run caught it.)

**Still not safe for mainnet funds without an audit.** Green tests are necessary, not sufficient, for
a hook that custodies inventory and prices every swap. Before mainnet:

1. **More tests** — add fuzz/invariant tests for the pricing and inventory math and multi-swap sequences.
2. **Testnet** — deploy, run a bot that quotes every block, trade it under load.
3. **Audit** — a professional review of the custom-curve settlement, the raw-unit `price` decimals
   assumption (a quoting bot must scale for token decimals), freshness bounds, and inventory-drain /
   griefing paths.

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

## Hosted quote simulator

The [Flow web simulator](https://flow-livid-six.vercel.app) runs in the browser. Its arithmetic follows the two integer divisions in the hook using equal-decimal example tokens. Advance blocks to test the example freshness limit or refresh the quote. This frontend does not submit swaps or operate a quoting bot. Vercel serves the public directory.

## Public onchain acceptance · Tempo Moderato (42431)

On November 30, 2026 the pinned v4-core PoolManager, Flow hook, two mintable ERC-20 fixtures, PoolSwapTest router and a testnet-only fixed quote desk were deployed as an isolated pool. See [addresses and verified receipts](public/moderato.json). The direct tests compared both wallet and hook inventory deltas in both directions. The public desk refreshes its mock price atomically and accepts exactly one input token. The liquidity, faucet and price are test fixtures. The live web controls use each visitor’s wallet.

To reproduce a new pool: initialize recursive submodules, run `forge test` and `forge build lib/v4-core/src/test/TestERC20.sol testnet/ModeratoDesk.sol`, fund a fresh test-only signer via Tempo’s faucet, then run `python3 scripts/moderato_pool.py --help`. Use a private persistent journal, encrypted keystore and password file. Never repeat an ambiguously broadcast step without checking its recorded hash and sender nonce.

For mainnet: choose the chain and verify its canonical v4 PoolManager and production router; select real currencies and normalize their decimals; cap sizes and losses on both sides; commission independent review and invariant testing of accounting, bounds and withdrawals; separate owner controls from the maker, fund inventory, and operate a price source and quoting service with staleness and inventory alarms. Validate actual router minimum-output enforcement in a mainnet fork before funding. The fixed-price test desk and upstream test router are only for test tokens.

To recheck the four recorded swaps and deployed code from a clean clone, run `node scripts/check-moderato.mjs` with Node 22 or newer. It reads the public Moderato RPC, checks the chain and contract code, and verifies each successful receipt includes a log from the configured hook.
