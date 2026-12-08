// Pure quote math. Every price here is Flow's on-chain unit: raw token1 per raw token0, scaled by 1e18.
// For native HYPE (18 dp) / USDC (6 dp), a $58.0155 mid is 58_015_500n.

export const WAD = 10n ** 18n;
export const BPS = 10_000n;

/** Parse a non-negative decimal string ("58.0155") into a 1e18-scaled bigint, exactly. */
export function decimalToWad(value: string): bigint {
  if (!/^\d+(\.\d+)?$/.test(value)) throw new Error(`not a decimal: ${JSON.stringify(value)}`);
  const [whole, frac = ""] = value.split(".");
  return BigInt(whole) * WAD + BigInt(frac.slice(0, 18).padEnd(18, "0"));
}

/** A USD mid (token1 per token0, human units) to Flow's raw price. */
export function midToPrice(mid: string, decimals0: number, decimals1: number): bigint {
  return (decimalToWad(mid) * 10n ** BigInt(decimals1)) / 10n ** BigInt(decimals0);
}

/** Flow's raw price back to a human mid, as a number (display and logging only). */
export function priceToMid(price: bigint, decimals0: number, decimals1: number): number {
  return Number((price * 10n ** BigInt(decimals0)) / 10n ** BigInt(decimals1)) / 1e18;
}

export function applyBps(price: bigint, bps: number): bigint {
  return (price * (BPS + BigInt(Math.round(bps)))) / BPS;
}

/** |a - b| / ref in basis points, rounded up (matches Flow._distanceBps). */
export function distanceBps(ref: bigint, x: bigint): number {
  if (ref === 0n) return Infinity;
  const diff = x > ref ? x - ref : ref - x;
  return Number((diff * BPS + ref - 1n) / ref);
}

/**
 * Inventory skew. When the maker holds more token0 value than token1, shade the price down so takers buy
 * token0 and sellers of token0 get less, pulling inventory back toward `target0` (the token0 share by value).
 * Returns a signed shift in bps, bounded by maxSkewBps.
 */
export function inventorySkewBps(
  inventory0: bigint,
  inventory1: bigint,
  price: bigint,
  maxSkewBps: number,
  target0 = 0.5,
): number {
  const value0 = (inventory0 * price) / WAD; // in token1 raw units
  const total = value0 + inventory1;
  if (total === 0n || maxSkewBps === 0) return 0;
  const share0 = Number((value0 * 1_000_000n) / total) / 1_000_000;
  const imbalance = (share0 - target0) / Math.max(target0, 1 - target0); // -1 .. 1
  const skew = -imbalance * maxSkewBps;
  const bounded = Math.max(-maxSkewBps, Math.min(maxSkewBps, Math.round(skew * 100) / 100));
  return bounded === 0 ? 0 : bounded; // no -0
}

/** Keep a target inside `bandBps` of `ref`, with a safety margin (0.9 = use 90% of the allowance). */
export function clampToBand(target: bigint, ref: bigint, bandBps: number, margin = 0.9): bigint {
  if (ref === 0n || !Number.isFinite(bandBps)) return target;
  const allowed = BigInt(Math.floor(bandBps * margin));
  const hi = (ref * (BPS + allowed)) / BPS;
  const lo = (ref * (BPS - allowed)) / BPS;
  return target > hi ? hi : target < lo ? lo : target;
}

export interface QuoteInputs {
  mid: string; // Hyperliquid mid, human units
  decimals0: number;
  decimals1: number;
  spreadBps: number;
  maxSkewBps: number;
  target0: number;
  inventory0: bigint;
  inventory1: bigint;
  // on-chain state (omit in a pure dry run without a deployed hook)
  block?: bigint;
  lastPrice?: bigint;
  lastBlock?: bigint;
  maxMoveBpsPerBlock?: number;
  twap?: bigint;
  oracleBandBps?: number;
  maxQuoteAge?: number;
  minRepostBps: number;
}

export type Decision =
  | { action: "post"; price: bigint; spreadBps: number; skewBps: number; target: bigint; reason: string }
  | { action: "skip"; price: bigint; target: bigint; skewBps: number; reason: string }
  | { action: "halt"; target: bigint; skewBps: number; reason: string };

/**
 * Decide what to post this tick. The result always satisfies the hook's move bound and oracle band (with
 * margin), so a posted quote cannot revert on them. If honoring the rails would leave the quote further from
 * the market than the spread itself, the maker halts the pool instead of posting a bad price.
 */
export function decide(i: QuoteInputs): Decision {
  const fair = midToPrice(i.mid, i.decimals0, i.decimals1);
  const skewBps = inventorySkewBps(i.inventory0, i.inventory1, fair, i.maxSkewBps, i.target0);
  const target = applyBps(fair, skewBps);
  let price = target;

  if (i.lastPrice && i.lastBlock !== undefined && i.block !== undefined && i.maxMoveBpsPerBlock) {
    // the quote lands at least one block after `block`; measure from the last quote like the hook does
    const elapsed = Number(i.block - i.lastBlock) + 1;
    price = clampToBand(price, i.lastPrice, i.maxMoveBpsPerBlock * Math.max(elapsed, 1));
  }
  if (i.twap && i.oracleBandBps) price = clampToBand(price, i.twap, i.oracleBandBps);

  const gap = distanceBps(target, price);
  if (gap > i.spreadBps) {
    return { action: "halt", target, skewBps, reason: `rails keep the quote ${gap} bps from the target` };
  }
  if (i.lastPrice && i.lastBlock !== undefined && i.block !== undefined) {
    const age = Number(i.block - i.lastBlock);
    const freshEnough = i.maxQuoteAge === undefined || age < Math.max(1, Math.floor(i.maxQuoteAge / 2));
    if (freshEnough && distanceBps(i.lastPrice, price) < i.minRepostBps) {
      return { action: "skip", price, target, skewBps, reason: `moved < ${i.minRepostBps} bps, age ${age}` };
    }
  }
  return { action: "post", price, spreadBps: i.spreadBps, skewBps, target, reason: "fresh quote" };
}
