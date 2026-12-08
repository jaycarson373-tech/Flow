// Hyperliquid public info API. No key needed.
// HYPE perp mid is "HYPE" in allMids; HYPE/USDC spot is "@107".

export type FetchLike = (url: string, init: RequestInit) => Promise<Pick<Response, "ok" | "status" | "json">>;

export async function fetchMid(
  url: string,
  coin: string,
  fetchImpl: FetchLike = fetch,
  timeoutMs = 3_000,
): Promise<string> {
  const res = await fetchImpl(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ type: "allMids" }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) throw new Error(`hyperliquid ${res.status}`);
  const mids = (await res.json()) as Record<string, unknown>;
  const mid = mids?.[coin];
  if (typeof mid !== "string" || !/^\d+(\.\d+)?$/.test(mid) || Number(mid) <= 0) {
    throw new Error(`hyperliquid returned no usable mid for ${coin}`);
  }
  return mid;
}

/** Perp and spot mids for the dashboard / sanity check. Rejects if they disagree by more than maxGapBps. */
export async function fetchCheckedMid(
  url: string,
  primary: string,
  secondary: string | undefined,
  maxGapBps: number,
  fetchImpl: FetchLike = fetch,
): Promise<{ mid: string; secondary?: string; gapBps?: number }> {
  const mid = await fetchMid(url, primary, fetchImpl);
  if (!secondary) return { mid };
  const other = await fetchMid(url, secondary, fetchImpl);
  const gapBps = (Math.abs(Number(mid) - Number(other)) / Number(other)) * 10_000;
  if (gapBps > maxGapBps) throw new Error(`${primary}=${mid} and ${secondary}=${other} disagree by ${gapBps.toFixed(1)} bps`);
  return { mid, secondary: other, gapBps };
}
