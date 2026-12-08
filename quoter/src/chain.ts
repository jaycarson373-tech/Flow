// Elysium I/O: read Flow's state, post quotes. Only this file touches the chain.
import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  http,
  keccak256,
  parseAbi,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import type { Config } from "./config.ts";

export const flowAbi = parseAbi([
  "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }",
  "struct Quote { uint256 price; uint64 blockNumber; uint32 spreadBps; uint128 maxSize0; uint128 maxSize1; }",
  "struct PoolConfig { uint32 maxQuoteAge; uint32 staleCutoff; uint32 fallbackSpreadBps; uint32 maxMoveBpsPerBlock; uint32 protocolShareBps; address oracle; uint32 twapWindow; uint32 oracleBandBps; bool invertOracle; bool enabled; }",
  "function latestQuoteOf(bytes32 id) view returns (Quote)",
  "function configOf(bytes32 id) view returns (PoolConfig)",
  "function availableOf(address currency) view returns (uint256)",
  "function oraclePrice(bytes32 id) view returns (uint256)",
  "function marketMaker() view returns (address)",
  "function paused() view returns (bool)",
  "function setQuote(PoolKey key, uint256 price, uint32 spreadBps, uint128 maxSize0, uint128 maxSize1)",
  "function setEnabled(PoolKey key, bool enabled)",
]);

export function elysium(cfg: Config) {
  return defineChain({
    id: cfg.chainId,
    name: "Elysium",
    nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
    rpcUrls: { default: { http: [cfg.rpcUrl] } },
  });
}

export function poolKey(cfg: Config) {
  return {
    currency0: cfg.currency0,
    currency1: cfg.currency1,
    fee: cfg.fee,
    tickSpacing: cfg.tickSpacing,
    hooks: cfg.hook as Address,
  };
}

export function poolId(cfg: Config): Hex {
  const k = poolKey(cfg);
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
      [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks],
    ),
  );
}

export interface ChainState {
  block: bigint;
  lastPrice: bigint;
  lastBlock: bigint;
  inventory0: bigint;
  inventory1: bigint;
  twap: bigint;
  maxQuoteAge: number;
  maxMoveBpsPerBlock: number;
  oracleBandBps: number;
  enabled: boolean;
  paused: boolean;
}

export function makeChain(cfg: Config) {
  const chain = elysium(cfg);
  const pub = createPublicClient({ chain, transport: http(cfg.rpcUrl, { timeout: 5_000 }) });
  const hook = cfg.hook as Address;
  const id = poolId(cfg);
  const key = poolKey(cfg);
  const account = cfg.privateKey ? privateKeyToAccount(cfg.privateKey) : undefined;
  const wallet = account ? createWalletClient({ chain, account, transport: http(cfg.rpcUrl) }) : undefined;

  async function read(): Promise<ChainState> {
    const call = <T>(functionName: string, args: unknown[] = []) =>
      pub.readContract({ address: hook, abi: flowAbi, functionName: functionName as never, args: args as never }) as Promise<T>;
    const [block, quote, config, inv0, inv1, paused] = await Promise.all([
      pub.getBlockNumber(),
      call<{ price: bigint; blockNumber: bigint }>("latestQuoteOf", [id]),
      call<{ maxQuoteAge: number; maxMoveBpsPerBlock: number; oracle: Address; oracleBandBps: number; enabled: boolean }>("configOf", [id]),
      call<bigint>("availableOf", [cfg.currency0]),
      call<bigint>("availableOf", [cfg.currency1]),
      call<boolean>("paused"),
    ]);
    const twap = config.oracle === "0x0000000000000000000000000000000000000000" ? 0n : await call<bigint>("oraclePrice", [id]);
    return {
      block,
      lastPrice: quote.price,
      lastBlock: quote.blockNumber,
      inventory0: inv0,
      inventory1: inv1,
      twap,
      maxQuoteAge: config.maxQuoteAge,
      maxMoveBpsPerBlock: config.maxMoveBpsPerBlock,
      oracleBandBps: config.oracleBandBps,
      enabled: config.enabled,
      paused,
    };
  }

  async function post(price: bigint, spreadBps: number): Promise<Hex> {
    if (!wallet) throw new Error("no signer");
    return wallet.writeContract({
      address: hook,
      abi: flowAbi,
      functionName: "setQuote",
      args: [key, price, spreadBps, cfg.maxSize0, cfg.maxSize1],
    });
  }

  async function setEnabled(enabled: boolean): Promise<Hex> {
    if (!wallet) throw new Error("no signer");
    return wallet.writeContract({ address: hook, abi: flowAbi, functionName: "setEnabled", args: [key, enabled] });
  }

  async function checkSigner(): Promise<void> {
    if (!account) return;
    const [chainId, mm] = await Promise.all([
      pub.getChainId(),
      pub.readContract({ address: hook, abi: flowAbi, functionName: "marketMaker" }),
    ]);
    if (chainId !== cfg.chainId) throw new Error(`RPC is chain ${chainId}, expected ${cfg.chainId}`);
    if (mm.toLowerCase() !== account.address.toLowerCase()) throw new Error(`signer ${account.address} is not the hook's market maker ${mm}`);
  }

  return { read, post, setEnabled, checkSigner, id, signer: account?.address };
}
