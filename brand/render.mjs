// Renders the launch kit: X banner, avatar, OG image (PNG) and the ~22 s trailer (H.264, 1280x720).
//   NODE_PATH=$(npm root -g) node brand/render.mjs
import { createRequire } from "node:module";
import { mkdir, rm, copyFile } from "node:fs/promises";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { join } from "node:path";

const require = createRequire(import.meta.url);
const { chromium } = require("playwright");
const dir = fileURLToPath(new URL(".", import.meta.url));
const url = (f) => "file://" + join(dir, f);
const browser = await chromium.launch();

async function still(file, width, height, out) {
  const page = await browser.newPage({ viewport: { width, height } });
  await page.goto(url(file), { waitUntil: "networkidle" });
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: join(dir, out) });
  await page.close();
}
await still("banner.html", 1500, 500, "x-banner.png");
await still("avatar.html", 400, 400, "x-avatar.png");
await still("og.html", 1200, 630, "og-image.png");
await copyFile(join(dir, "og-image.png"), join(dir, "../public/og.png"));

const fps = 30;
const seconds = 22;
const frames = join(dir, ".frames");
await rm(frames, { recursive: true, force: true });
await mkdir(frames);
const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
await page.goto(url("trailer.html"), { waitUntil: "networkidle" });
await page.evaluate(() => document.fonts.ready);
for (let f = 0; f < fps * seconds; f++) {
  await page.evaluate((t) => window.render(t), f / fps);
  await page.screenshot({ path: join(frames, String(f).padStart(4, "0") + ".jpg"), type: "jpeg", quality: 92 });
}
await browser.close();
execFileSync("ffmpeg", ["-loglevel", "error", "-y", "-framerate", String(fps), "-i", join(frames, "%04d.jpg"),
  "-c:v", "libx264", "-preset", "slow", "-crf", "20", "-pix_fmt", "yuv420p", "-profile:v", "high", "-movflags", "+faststart",
  join(dir, "flow-trailer.mp4")]);
await rm(frames, { recursive: true, force: true });
console.log("kit rendered");
