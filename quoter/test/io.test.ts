import { test } from "node:test";
import assert from "node:assert/strict";
import { fetchCheckedMid, fetchMid, type FetchLike } from "../src/hyperliquid.ts";
import { loadConfig, redact } from "../src/config.ts";
import { poolId } from "../src/chain.ts";
import { tick } from "../src/main.ts";

const fakeFetch = (body: unknown, ok = true): FetchLike => async () => ({ ok, status: ok ? 200 : 503, json: async () => body });

test("fetchMid reads allMids", async () => {
  assert.equal(await fetchMid("u", "HYPE", fakeFetch({ HYPE: "58.0155", "@107": "58.006" })), "58.0155");
});

test("fetchMid rejects missing, malformed and non-positive mids", async () => {
  await assert.rejects(fetchMid("u", "HYPE", fakeFetch({})));
  await assert.rejects(fetchMid("u", "HYPE", fakeFetch({ HYPE: "NaN" })));
  await assert.rejects(fetchMid("u", "HYPE", fakeFetch({ HYPE: "0" })));
  await assert.rejects(fetchMid("u", "HYPE", fakeFetch({ HYPE: "58" }, false)));
});

test("perp and spot mids must agree", async () => {
  const ok = await fetchCheckedMid("u", "HYPE", "@107", 50, fakeFetch({ HYPE: "58.0155", "@107": "58.006" }));
  assert.equal(ok.mid, "58.0155");
  assert.ok(ok.gapBps! < 2);
  await assert.rejects(fetchCheckedMid("u", "HYPE", "@107", 50, fakeFetch({ HYPE: "60", "@107": "58" })));
});

test("config is dry-run by default and blank values fall back", () => {
  const cfg = loadConfig({ DRY_RUN: "", MM_PRIVATE_KEY: "", FLOW_HOOK: "" });
  assert.equal(cfg.dryRun, true);
  assert.equal(cfg.chainId, 99901);
  assert.equal(cfg.hook, undefined);
  assert.equal(cfg.currency1, "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65");
});

test("live mode needs a key and a hook, and never logs the key", () => {
  assert.throws(() => loadConfig({ DRY_RUN: "false" }), /MM_PRIVATE_KEY/);
  const key = "0x" + "11".repeat(32);
  assert.throws(() => loadConfig({ DRY_RUN: "false", MM_PRIVATE_KEY: key }), /FLOW_HOOK/);
  const cfg = loadConfig({ DRY_RUN: "false", MM_PRIVATE_KEY: key, FLOW_HOOK: "0x567F1a27780A1093A3A602a3BA33d381f4730888" });
  assert.equal(cfg.dryRun, false);
  assert.ok(!JSON.stringify(redact(cfg)).includes("11111111"));
  assert.throws(() => loadConfig({ SPREAD_BPS: "5000" }), /SPREAD_BPS/);
});

test("pool id matches the deploy script's HYPE/USDC pool", () => {
  // printed by `forge script script/DeployFlow.s.sol` dry run for hook 0x567F...0888
  const cfg = loadConfig({ FLOW_HOOK: "0x567F1a27780A1093A3A602a3BA33d381f4730888" });
  assert.equal(poolId(cfg), "0xa20612023bf5128778697d731856cd8938a287d9650d183c12a42b4502677415");
});

test("a dry-run tick with no hook quotes the Hyperliquid mid and sends nothing", async () => {
  const realFetch = globalThis.fetch;
  globalThis.fetch = (async () => ({ ok: true, status: 200, json: async () => ({ HYPE: "58.0155", "@107": "58.006" }) })) as unknown as typeof fetch;
  try {
    const cfg = loadConfig({});
    const r = await tick(cfg, undefined, { value: false, resume: false });
    assert.equal(r.decision, "post");
    assert.equal(r.price, "58015500");
    assert.equal(r.tx, undefined);
  } finally {
    globalThis.fetch = realFetch;
  }
});
