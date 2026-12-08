# Flow on X

**Handle ideas:** @flowonely · @flow_quotes · @flowpropamm
**Name:** Flow
**Bio (≤160):** HYPE/USDC on Elysium, priced by a market maker’s quote as often as every block. Limits live in the contract. 20% of every spread burns $FLOW.
**Location:** Elysium · **Link:** the site
**Avatar:** `x-avatar.png` (400×400) · **Header:** `x-banner.png` (1500×500) · **Link card:** `og-image.png` (1200×630) · **Pinned video:** `flow-trailer.mp4` (22 s, 1280×720, H.264)

## Pinned thread

1/ Most AMMs price off their reserves, so they’re always late: the pool only moves when an arbitrageur moves it, and LPs pay for the lag.

Flow is a HYPE/USDC pool on Elysium where a market maker posts the price instead. [attach trailer]

2/ A quoted pool is only as good as its quoter, so the limits are in the Uniswap v4 hook, not in a promise:
- a quote posted in block N fills from block N+1, never in the block your swap lands
- it can move at most 0.3% per block
- it must sit within 3% of the Ramses V3 10-minute TWAP
- spread is capped at 10%

3/ If the quoter goes quiet: 30 blocks (about 3.4 s on Elysium) after the last quote, fills carry at least a 1% spread. After 300 blocks (about 34 s), swaps halt until a fresh quote lands. Your minimum-received limit applies to every swap either way.

4/ 20% of every spread accrues in HYPE inside the hook. Anyone can push it to the BurnEngine, which can do one thing: buy $FLOW on Montra and send it to 0x…dEaD. It has no withdraw. The fee destination is set once, and the protocol share is capped at 50% in code.

5/ Everything is on-chain and on the site: the live quote next to the Hyperliquid mid, spread, volume, what the maker’s inventory has earned, and every $FLOW burned.
Hook: [address] · $FLOW: [Montra link] · Source: github.com/jaycarson373-tech/Flow · Site: [link]
Unaudited. One market maker. Size accordingly.

## Launch-day posts

- **Deployed:** “Flow is live on Elysium. Hook [address], router [address], pool id [id]. First quote landed in block [n]: [tx].” Post only after the tx confirms.
- **Quote vs book:** a screenshot of the site’s pool strip (Flow quote, Hyperliquid mid, gap in bps), with the block number in frame.
- **Burn receipts:** “Burn #N: [x] HYPE → [y] $FLOW → 0x…dEaD [tx].” Read x and y from the `Burned` event, not from the site.
- **Weekly card:** volume, maker spread earned, HYPE sent to the engine, $FLOW burned, stale fills. All from `statsOf(poolId)` and the engine’s `totalHypeSpent` / `totalBurned`.

## Numbers you can use today (all from the contract or measured)

| Claim | Source |
|---|---|
| Quote effective from the next block | `Flow.setQuote`, `_effective` |
| 0.3% max move per block | `defaultConfig().maxMoveBpsPerBlock = 30` |
| Within 3% of a 10-minute Ramses V3 TWAP | `oracleBandBps = 300`, `twapWindow = 600`, pool `0xD329…EEBc2` |
| 1% stale spread after 30 blocks, halt after 300 | `maxQuoteAge = 30`, `fallbackSpreadBps = 100`, `staleCutoff = 300` |
| About 0.11 s per Elysium block | 1,000 blocks took 114 s (measured 2026-12-08) |
| 20% of spread to the burn, capped at 50% | `protocolShareBps = 2000`, `MAX_PROTOCOL_SHARE_BPS = 5000` |
| 10% spread cap | `MAX_SPREAD_BPS = 1000` |

## Rules

- Post only real numbers. Every burn gets a tx link. Every pool stat gets a block number.
- Before launch there is no volume, no burn, and no $FLOW price. Don’t imply otherwise.
- Never promise returns or tight spreads. The maker sets the spread inside a 10% cap.
- Say “unaudited” until an audit exists.
