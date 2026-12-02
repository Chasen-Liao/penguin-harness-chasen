#!/usr/bin/env node
/**
 * Runs TLC (tla2tools.jar v1.7.4, SHA-256 verified) against
 * .agents/skills/verify-core-turn-resume/spec/CoreTurnResume.tla.
 *
 * Usage:
 *   node .agents/skills/verify-core-turn-resume/scripts/check.mjs
 *
 * Honors TLA2TOOLS (path to tla2tools.jar) and JAVA (path to java >= 11).
 * If TLA2TOOLS is unset, downloads pinned v1.7.4 into the user cache directory
 * and verifies its SHA-256 before running.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const TLC_VERSION = "v1.7.4";
const TLC_URL = `https://github.com/tlaplus/tlaplus/releases/download/${TLC_VERSION}/tla2tools.jar`;
const TLC_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const specDir = path.resolve(scriptDir, "..", "spec");
const specFile = path.join(specDir, "CoreTurnResume.tla");
const cfgFile = path.join(specDir, "CoreTurnResume.cfg");

function defaultJarPath() {
  if (process.platform === "win32") {
    const base = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
    return path.join(base, "tlaplus", TLC_VERSION, "tla2tools.jar");
  }
  const base = process.env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache");
  return path.join(base, "tlaplus", TLC_VERSION, "tla2tools.jar");
}

function sha256File(file) {
  const hash = crypto.createHash("sha256");
  hash.update(fs.readFileSync(file));
  return hash.digest("hex");
}

async function ensureJar() {
  if (process.env.TLA2TOOLS) {
    if (!fs.existsSync(process.env.TLA2TOOLS)) {
      throw new Error(`TLA2TOOLS points to a missing file: ${process.env.TLA2TOOLS}`);
    }
    return process.env.TLA2TOOLS;
  }
  const jar = defaultJarPath();
  if (fs.existsSync(jar)) {
    const actual = sha256File(jar);
    if (actual === TLC_SHA256) return jar;
    await fsp.rm(jar, { force: true });
  }
  await fsp.mkdir(path.dirname(jar), { recursive: true });
  process.stderr.write(`Downloading tla2tools.jar ${TLC_VERSION} to ${jar}...\n`);
  const res = await fetch(TLC_URL);
  if (!res.ok) {
    throw new Error(`Failed to download ${TLC_URL}: HTTP ${res.status}`);
  }
  const bytes = Buffer.from(await res.arrayBuffer());
  const tmp = `${jar}.${process.pid}.tmp`;
  await fsp.writeFile(tmp, bytes);
  const actual = sha256File(tmp);
  if (actual !== TLC_SHA256) {
    await fsp.rm(tmp, { force: true });
    throw new Error(`SHA-256 mismatch for ${TLC_URL}: got ${actual}, expected ${TLC_SHA256}`);
  }
  await fsp.rename(tmp, jar);
  return jar;
}

const jar = await ensureJar();
const java = process.env.JAVA || "java";
const metaDir = await fsp.mkdtemp(path.join(os.tmpdir(), "tlc-core-turn-resume-"));

try {
  const result = spawnSync(
    java,
    [
      "-XX:+UseParallelGC",
      "-cp",
      jar,
      "tlc2.TLC",
      "-workers",
      "1",
      "-fp",
      "0",
      "-lncheck",
      "final",
      "-metadir",
      metaDir,
      "-config",
      cfgFile,
      specFile,
    ],
    { stdio: "inherit" },
  );
  if (result.error) {
    process.stderr.write(`Failed to run ${java}: ${result.error.message}\n`);
    process.exit(2);
  }
  process.exit(result.status ?? 1);
} finally {
  await fsp.rm(metaDir, { recursive: true, force: true });
}
