import { test } from "node:test";
import assert from "node:assert/strict";
import {
  applyBps,
  clampToBand,
  decide,
  decimalToWad,
  distanceBps,
  inventorySkewBps,
  midToPrice,
  priceToMid,
  type QuoteInputs,
} from "../src/pricing.ts";

test("decimalToWad is exact", () => {
  assert.equal(decimalToWad("58.0155"), 58_015_500_000_000_000_000n);
  assert.equal(decimalToWad("1"), 10n ** 18n);
  assert.throws(() => decimalToWad("-1"));
  assert.throws(() => decimalToWad("1e3"));
});

test("HYPE/USDC mid maps to Flow's raw price (USDC raw per HYPE raw, x1e18)", () => {
  const price = midToPrice("58.0155", 18, 6);
  assert.equal(price, 58_015_500n);
  // 1 HYPE in -> 58.0155 USDC out, exactly as the hook computes amountIn * price / 1e18
  assert.equal((10n ** 18n * price) / 10n ** 18n, 58_015_500n);
  assert.equal(priceToMid(price, 18, 6), 58.0155);
});

test("distanceBps rounds up like the hook", () => {
  assert.equal(distanceBps(10_000n, 10_001n), 1);
  assert.equal(distanceBps(100n, 101n), 100);
  assert.equal(distanceBps(3n, 4n), 3334);
});

test("inventory skew shades the price toward rebalancing", () => {
  const price = 58_000_000n;
  const hype = 100n * 10n ** 18n; // worth 5,800 USDC
  assert.equal(inventorySkewBps(hype, 5_800_000_000n, price, 20), 0, "balanced: no skew");
  assert.ok(inventorySkewBps(hype * 3n, 5_800_000_000n, price, 20) < 0, "long HYPE: quote lower");
  assert.ok(inventorySkewBps(hype, 3n * 5_800_000_000n, price, 20) > 0, "long USDC: quote higher");
  assert.equal(inventorySkewBps(hype, 0n, price, 20), -20, "all HYPE: full skew");
  assert.equal(inventorySkewBps(0n, 1n, price, 20), 20);
  assert.equal(inventorySkewBps(0n, 0n, price, 20), 0);
});

test("clampToBand keeps a margin inside the band", () => {
  assert.equal(clampToBand(110n * 10_000n, 100n * 10_000n, 300), 1_027_000n); // 3% band * 0.9 = 2.7%
  assert.equal(clampToBand(90n * 10_000n, 100n * 10_000n, 300), 973_000n);
  assert.equal(clampToBand(1_010_000n, 1_000_000n, 300), 1_010_000n);
  assert.equal(applyBps(1_000_000n, -25), 997_500n);
});

const base: QuoteInputs = {
  mid: "58",
  decimals0: 18,
  decimals1: 6,
  spreadBps: 25,
  maxSkewBps: 15,
  target0: 0.5,
  inventory0: 100n * 10n ** 18n,
  inventory1: 5_800_000_000n,
  minRepostBps: 2,
};

test("dry run without a hook posts the mid when inventory is balanced", () => {
  const d = decide(base);
  assert.equal(d.action, "post");
  if (d.action === "post") assert.equal(d.price, 58_000_000n);
});

test("respects the hook's per-block move bound", () => {
  const d = decide({ ...base, mid: "60", lastPrice: 58_000_000n, lastBlock: 100n, block: 100n, maxMoveBpsPerBlock: 30, spreadBps: 1000 });
  assert.equal(d.action, "post");
  if (d.action === "post") {
    assert.ok(distanceBps(58_000_000n, d.price) <= 30, "within one block of movement");
    assert.ok(d.price > 58_000_000n, "moves toward the mid");
  }
});

test("halts instead of posting a price the rails pin far from the market", () => {
  const d = decide({ ...base, mid: "60", lastPrice: 58_000_000n, lastBlock: 100n, block: 100n, maxMoveBpsPerBlock: 30 });
  assert.equal(d.action, "halt");
});

test("clamps into the oracle band, halting if that is too far", () => {
  const d = decide({ ...base, mid: "58", twap: 57_000_000n, oracleBandBps: 300 });
  assert.equal(d.action, "post"); // 1.75% from the TWAP is inside 2.7%
  const far = decide({ ...base, mid: "62", twap: 57_000_000n, oracleBandBps: 300 });
  assert.equal(far.action, "halt");
});

test("skips a repost when the price hasn't moved and the quote is young", () => {
  const d = decide({ ...base, lastPrice: 58_000_000n, lastBlock: 100n, block: 103n, maxQuoteAge: 30, maxMoveBpsPerBlock: 30 });
  assert.equal(d.action, "skip");
  const old = decide({ ...base, lastPrice: 58_000_000n, lastBlock: 100n, block: 120n, maxQuoteAge: 30, maxMoveBpsPerBlock: 30 });
  assert.equal(old.action, "post", "refreshes before the quote reaches half its max age");
});
