// Flow quoter: every INTERVAL_MS, read the Hyperliquid HYPE mid, skew it for inventory, fit it inside the
// hook's rails and post it. DRY_RUN (the default) does everything except send transactions.
import { createServer } from "node:http";
import { loadConfig, redact, type Config } from "./config.ts";
import { fetchCheckedMid } from "./hyperliquid.ts";
import { decide, priceToMid, type Decision } from "./pricing.ts";
import { makeChain } from "./chain.ts";

type Log = (event: string, data?: Record<string, unknown>) => void;
const log: Log = (event, data = {}) =>
  console.log(JSON.stringify({ t: new Date().toISOString(), event, ...data }, (_, v) => (typeof v === "bigint" ? v.toString() : v)));

/** value: halted by this quoter and not yet re-quoted. resume: the quoter (not a human) disabled the pool. */
export interface Halt {
  value: boolean;
  resume: boolean;
}

export interface TickResult {
  at: string;
  mid?: string;
  decision?: Decision["action"];
  price?: string;
  humanPrice?: number;
  reason?: string;
  tx?: string;
  error?: string;
}

export async function tick(cfg: Config, chain: ReturnType<typeof makeChain> | undefined, halted: Halt): Promise<TickResult> {
  const at = new Date().toISOString();
  const { mid, secondary, gapBps } = await fetchCheckedMid(cfg.hlUrl, cfg.hlCoin, cfg.hlCheckCoin, cfg.hlMaxGapBps);
  const state = chain ? await chain.read() : undefined;
  if (state?.paused) return { at, mid, decision: "skip", reason: "hook paused by owner" };

  const d = decide({
    mid,
    decimals0: cfg.decimals0,
    decimals1: cfg.decimals1,
    spreadBps: cfg.spreadBps,
    maxSkewBps: cfg.maxSkewBps,
    target0: cfg.target0,
    inventory0: state?.inventory0 ?? cfg.dryInventory0,
    inventory1: state?.inventory1 ?? cfg.dryInventory1,
    block: state?.block,
    lastPrice: state && state.lastPrice > 0n ? state.lastPrice : undefined,
    lastBlock: state?.lastBlock,
    maxMoveBpsPerBlock: state?.maxMoveBpsPerBlock,
    twap: state && state.twap > 0n ? state.twap : undefined,
    oracleBandBps: state?.oracleBandBps,
    maxQuoteAge: state?.maxQuoteAge,
    minRepostBps: cfg.minRepostBps,
  });
  const base = { mid, check: secondary, gapBps: gapBps?.toFixed(2), skewBps: d.skewBps, block: state?.block, twap: state?.twap };
  const result: TickResult = { at, mid, decision: d.action, reason: d.reason };

  if (d.action === "halt") {
    log("halt", { ...base, reason: d.reason });
    if (!cfg.dryRun && chain && state?.enabled && !halted.value) {
      result.tx = await chain.setEnabled(false);
      halted.value = true;
      halted.resume = true;
    }
    return result;
  }
  result.price = d.price.toString();
  result.humanPrice = priceToMid(d.price, cfg.decimals0, cfg.decimals1);
  if (d.action === "skip") {
    if (!cfg.dryRun && chain && state && !state.enabled && halted.resume && !halted.value) {
      result.tx = await chain.setEnabled(true); // the re-quote from the last tick is effective now
      halted.resume = false;
    }
    return result;
  }

  log(cfg.dryRun ? "would-post" : "post", { ...base, price: d.price, humanPrice: result.humanPrice, spreadBps: d.spreadBps });
  if (!cfg.dryRun && chain) {
    result.tx = await chain.post(d.price, d.spreadBps);
    // Resume one tick later, once this quote is effective (quotes apply from the next block), so the
    // pool never reopens on the stale quote it halted with.
    if (halted.value) halted.value = false;
    else if (state && !state.enabled && halted.resume) {
      await chain.setEnabled(true);
      halted.resume = false;
    }
    log("sent", { tx: result.tx });
  }
  return result;
}

async function main() {
  const cfg = loadConfig();
  const once = process.argv.includes("--once");
  log("start", { config: redact(cfg), mode: cfg.dryRun ? "dry-run" : "LIVE" });
  const chain = cfg.hook ? makeChain(cfg) : undefined;
  if (chain && !cfg.dryRun) await chain.checkSigner();
  if (!chain) log("no-hook", { note: "FLOW_HOOK unset: quoting against DRY_INVENTORY0/1 with no on-chain rails" });

  const halted: Halt = { value: false, resume: false };
  let last: TickResult = { at: new Date().toISOString() };
  let failures = 0;

  const server = once
    ? undefined
    : createServer((req, res) => {
        const healthy = failures < 5;
        res.writeHead(req.url === "/health" && !healthy ? 503 : 200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: healthy, mode: cfg.dryRun ? "dry-run" : "live", failures, last }));
      }).listen(cfg.port);

  let stopping = false;
  const stop = () => {
    stopping = true;
    server?.close();
  };
  process.on("SIGTERM", stop);
  process.on("SIGINT", stop);

  while (!stopping) {
    const started = Date.now();
    try {
      last = await tick(cfg, chain, halted);
      failures = 0;
    } catch (e) {
      failures++;
      last = { at: new Date().toISOString(), error: String((e as Error).message ?? e).slice(0, 300) };
      log("error", { failures, error: last.error });
      // a quote that can't be refreshed ages out on-chain: the hook widens to the fallback spread and then halts
    }
    if (once) break;
    await new Promise((r) => setTimeout(r, Math.max(0, cfg.intervalMs - (Date.now() - started))));
  }
  log("stopped");
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => {
    log("fatal", { error: String(e?.message ?? e) });
    process.exit(1);
  });
}
