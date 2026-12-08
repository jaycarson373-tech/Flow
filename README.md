# Flow

[![test](https://github.com/jaycarson373-tech/Flow/actions/workflows/test.yml/badge.svg)](https://github.com/jaycarson373-tech/Flow/actions/workflows/test.yml)

**A per-block, market-maker-quoted AMM on Elysium**, built as a Uniswap v4 hook (a "prop AMM").

Passive AMMs price off their reserves, so they are always late: the pool moves only when an arbitrageur
moves it, and LPs pay for the lag. In Flow a market maker posts the price instead, as often as every
block, and every swap fills at that quote from the maker's inventory. Any v4 router can trade the pool.
Public liquidity is disabled.

The launch pool is **native HYPE / USDC** on Elysium (chainId 99901, ~0.114 s blocks).

## Safety rails (enforced in `src/Flow.sol`)

The market maker is trusted to quote, but only within these limits:

| Rail | Launch value | Hard cap in code |
|---|---|---|
| Next-block commit: a quote posted in block N fills from N+1 | always on | n/a |
| Max quote move, per block since the previous quote | 0.3% (30 bps) | 10% per block |
| Normal fills while quote age ≤ `maxQuoteAge` | 30 blocks (~3.4 s) | 1,000 blocks |
| Stale quote: fills at ≥ `fallbackSpreadBps`, then halts after `staleCutoff` | 1% until 300 blocks (~34 s) | 10% / 100,000 blocks |
| Oracle band vs Ramses V3 USDC/WHYPE TWAP (`0xD329…EEBc2`) | within 3% of a 10-min TWAP | 20% band, 60 s–1 day window |
| Maker spread | set per quote | 10% |
| Protocol share of the spread (to the $FLOW burn) | 20% | 50% |

The oracle is read only when a quote is posted, and it fails closed: if `observe` reverts, so does `setQuote`.
The fee sink can be set exactly once. Protocol fees are kept apart from maker inventory, so the maker can't
withdraw them. Takers still set `minOut`. `FlowRouter` enforces it, along with a deadline.

## $FLOW flywheel

`protocolShareBps` of every fill's spread accrues in **native HYPE** (currency0). A HYPE-in swap pays it from
the input, and a HYPE-out swap pays it from the spread on the output. Anyone can call
`collectProtocolFees(native)` to push it to the `BurnEngine`. The engine is reused from Slipstream; only
an import and its docs changed. It can do one thing: buy $FLOW in its Montra v4 pool and send it to
`0x…dEaD`. It has no withdraw and no sweep. The operator burns with an explicit `minOut`, capped per run and
per cooldown. If the operator goes quiet, anyone can run a small burn.

## Layout

```
src/Flow.sol                    the hook: quotes, rails, fills, native HYPE inventory, protocol fees
src/FlowRouter.sol              exact-input router (native or ERC-20, minOut, deadline), no owner
src/BurnEngine.sol              buys and burns $FLOW with HYPE (from Slipstream)
src/libraries/TwapOracle.sol    Uniswap v3 / Ramses V3 TWAP in Flow's price units
script/DeployFlow.s.sol         mines the hook salt, deploys, initializes HYPE/USDC, sets the rails
script/ElysiumConfig.sol        Elysium addresses and launch parameters
test/Flow.t.sol                 unit tests
test/Flow.fork.t.sol            fork tests against live Elysium
quoter/                         Node 22 TypeScript quoter (Hyperliquid mid, inventory skew), Railway-ready
public/                         the site (static, served by Vercel)
scripts/site-check.mjs          Playwright: screenshots at 1440/768/390, console errors, horizontal scroll
scripts/e2e-anvil.sh            deploy on an anvil fork and swap through the site's UI, with no keys
brand/                          launch kit: trailer, X banner/avatar, OG image, X.md
```

## Build and test

```sh
git submodule update --init --recursive
forge build
forge test                                                   # 48 unit tests (fork suite skips)
ELYSIUM_RPC=https://rpc.elysium.kinetiq.xyz forge test --mc Fork -vv   # 8 fork tests on live Elysium
cd quoter && npm ci && npm run typecheck && npm test         # 17 quoter tests
```

The fork tests use the real PoolManager, real USDC, the live Ramses TWAP and the live Hyperliquid mid
(via ffi). One test launches a token through the **real Montra factory** on the fork, routes Flow's
protocol fees to a BurnEngine and burns it.

## Deploy (Elysium)

The deploy script mines a CREATE2 salt so the hook address carries its permission flags
(`beforeSwap | beforeSwapReturnDelta | beforeAddLiquidity`). It deploys through the canonical deployer
`0x4e59…956C`, then deploys the router, initializes the pool near the TWAP and applies `defaultConfig()`.

```sh
# dry run against a fork: nothing is broadcast and no key is needed
MARKET_MAKER=0x... forge script script/DeployFlow.s.sol --fork-url https://rpc.elysium.kinetiq.xyz --sender <deployer>
# real deploy, from an encrypted keystore (never a raw key in env or git)
MARKET_MAKER=0x... OWNER=<safe> [FLOW_TOKEN=0x... ENGINE_OPERATOR=0x...] \
  forge script script/DeployFlow.s.sol --rpc-url https://rpc.elysium.kinetiq.xyz --account <keystore> --broadcast
```

The hook address depends on the deployer, because the deployer is the initial owner and that is part of
the constructor args. Without `FLOW_TOKEN`, protocol fees accrue in the hook until the owner calls
`setFeeSink(engine)` once.

## Launch steps

1. (Owner) Launch **$FLOW** on Montra (factory `0x38D3…cD15`). Record the token address.
2. (Owner) Deploy with `DeployFlow` from a keystore, with `FLOW_TOKEN` set so the BurnEngine is deployed and wired.
   Use a multisig as `OWNER` and a dedicated hot wallet as `MARKET_MAKER`. Verify the sources.
3. (Owner) From the maker wallet: `deposit(native, x)` with `msg.value = x`, and `approve` + `deposit(USDC, y)`.
4. Run the quoter on Railway (`quoter/`). Keep `DRY_RUN` unset for at least a day and compare its
   `would-post` lines to the Hyperliquid mid. Then set `MM_PRIVATE_KEY` (Railway variables only),
   `FLOW_HOOK` and `DRY_RUN=false`, with small `MAX_SIZE0/1` caps.
5. Put the hook, router, pool id, engine and token addresses in `public/elysium.json`. The site's stats and
   swap card switch on by themselves. Deploy `public/` to Vercel.
6. Make a small swap in each direction through the site. Then `collectProtocolFees(native)`, and after
   the engine cooldown `burn(minOut)`. Post the txs (see `brand/X.md`).

## Trust model and status

This is a **proprietary** AMM. One market maker sets the price within the rails above. Users trust it not
to quote badly inside those limits: a 10% spread is allowed. The owner can pause, replace the maker, tune
the rails within the hard caps, and set the fee sink once. **Unaudited.** The tests are necessary, not
sufficient. Get a professional review of the custom-curve settlement, the fee accounting and the oracle
path before putting in meaningful inventory.

The earlier Tempo Moderato testnet deployment (Nov 30, 2026) ran the pre-Elysium hook. Its fixtures were
removed in this branch and remain in git history.
