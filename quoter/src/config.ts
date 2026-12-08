// Environment parsing. Every value has a safe default except the ones live mode needs.

export interface Config {
  dryRun: boolean;
  rpcUrl: string;
  chainId: number;
  hook?: `0x${string}`;
  currency0: `0x${string}`;
  currency1: `0x${string}`;
  fee: number;
  tickSpacing: number;
  decimals0: number;
  decimals1: number;
  hlUrl: string;
  hlCoin: string;
  hlCheckCoin?: string;
  hlMaxGapBps: number;
  spreadBps: number;
  maxSkewBps: number;
  target0: number;
  minRepostBps: number;
  intervalMs: number;
  maxSize0: bigint;
  maxSize1: bigint;
  dryInventory0: bigint;
  dryInventory1: bigint;
  privateKey?: `0x${string}`;
  port: number;
}

const ADDRESS = /^0x[0-9a-fA-F]{40}$/;

function str(env: NodeJS.ProcessEnv, name: string, fallback: string): string {
  const v = env[name];
  return v === undefined || v.trim() === "" ? fallback : v.trim();
}

function num(env: NodeJS.ProcessEnv, name: string, fallback: number, min: number, max: number): number {
  const raw = str(env, name, String(fallback));
  const v = Number(raw);
  if (!Number.isFinite(v) || v < min || v > max) throw new Error(`${name} must be a number in [${min}, ${max}], got ${raw}`);
  return v;
}

function addr(env: NodeJS.ProcessEnv, name: string, fallback?: string): `0x${string}` | undefined {
  const v = str(env, name, fallback ?? "");
  if (v === "") return undefined;
  if (!ADDRESS.test(v)) throw new Error(`${name} is not an address`);
  return v as `0x${string}`;
}

function big(env: NodeJS.ProcessEnv, name: string, fallback: string): bigint {
  const v = str(env, name, fallback);
  if (!/^\d+$/.test(v)) throw new Error(`${name} must be an integer in raw units`);
  return BigInt(v);
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  // anything other than an explicit "false" keeps the quoter in dry-run
  const dryRun = str(env, "DRY_RUN", "true").toLowerCase() !== "false";
  const key = str(env, "MM_PRIVATE_KEY", "");
  if (key !== "" && !/^0x[0-9a-fA-F]{64}$/.test(key)) throw new Error("MM_PRIVATE_KEY is malformed");

  const cfg: Config = {
    dryRun,
    rpcUrl: str(env, "RPC_URL", "https://rpc.elysium.kinetiq.xyz"),
    chainId: num(env, "CHAIN_ID", 99901, 1, 2 ** 32),
    hook: addr(env, "FLOW_HOOK"),
    currency0: addr(env, "CURRENCY0", "0x0000000000000000000000000000000000000000")!,
    currency1: addr(env, "CURRENCY1", "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65")!,
    fee: num(env, "POOL_FEE", 0, 0, 1_000_000),
    tickSpacing: num(env, "TICK_SPACING", 1, 1, 32_767),
    decimals0: num(env, "DECIMALS0", 18, 0, 36),
    decimals1: num(env, "DECIMALS1", 6, 0, 36),
    hlUrl: str(env, "HL_URL", "https://api.hyperliquid.xyz/info"),
    hlCoin: str(env, "HL_COIN", "HYPE"),
    hlCheckCoin: str(env, "HL_CHECK_COIN", "@107") || undefined,
    hlMaxGapBps: num(env, "HL_MAX_GAP_BPS", 50, 1, 10_000),
    spreadBps: num(env, "SPREAD_BPS", 25, 0, 1_000),
    maxSkewBps: num(env, "MAX_SKEW_BPS", 15, 0, 1_000),
    target0: num(env, "TARGET_SHARE0", 0.5, 0.05, 0.95),
    minRepostBps: num(env, "MIN_REPOST_BPS", 2, 0, 1_000),
    intervalMs: num(env, "INTERVAL_MS", 1_000, 100, 3_600_000),
    maxSize0: big(env, "MAX_SIZE0", "0"),
    maxSize1: big(env, "MAX_SIZE1", "0"),
    dryInventory0: big(env, "DRY_INVENTORY0", "100000000000000000000"), // 100 HYPE
    dryInventory1: big(env, "DRY_INVENTORY1", "5800000000"), // 5,800 USDC
    privateKey: key === "" ? undefined : (key as `0x${string}`),
    port: num(env, "PORT", 8080, 0, 65_535),
  };
  if (cfg.hlCheckCoin === "none") cfg.hlCheckCoin = undefined;
  if (!cfg.dryRun) {
    if (!cfg.privateKey) throw new Error("DRY_RUN=false needs MM_PRIVATE_KEY");
    if (!cfg.hook) throw new Error("DRY_RUN=false needs FLOW_HOOK");
  }
  if (cfg.currency0.toLowerCase() >= cfg.currency1.toLowerCase()) throw new Error("CURRENCY0 must sort below CURRENCY1");
  return cfg;
}

/** The config with secrets removed, for logs and /health. */
export function redact(cfg: Config): Record<string, unknown> {
  const { privateKey, ...rest } = cfg;
  return { ...rest, privateKey: privateKey ? "set" : "unset", maxSize0: String(cfg.maxSize0), maxSize1: String(cfg.maxSize1), dryInventory0: String(cfg.dryInventory0), dryInventory1: String(cfg.dryInventory1) };
}
