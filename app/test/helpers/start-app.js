// index.js は読み込んだ時点で listen し、在庫も持つので、require せず子プロセスで起動する。
// Express 5 の app.listen はポート競合（EADDRINUSE）でも投げずに boot ログを出す。そこで
// boot ログと /healthz の env_id を突き合わせ、別プロセスの応答を見分ける。
const { spawn } = require("node:child_process");
const net = require("node:net");
const path = require("node:path");

const APP_DIR = path.resolve(__dirname, "..", "..");
const PRELOAD = path.join(__dirname, "exit-on-message.cjs");

const READY_TIMEOUT_MS = 10_000;
const POLL_INTERVAL_MS = 100;
const REQUEST_TIMEOUT_MS = 1_000;
const STOP_TIMEOUT_MS = 5_000;

// 手元の環境変数（PREVIEW_ID など）で結果が変わらないよう、渡すのはこれだけ。
// SystemRoot は Windows で要り、NODE_V8_COVERAGE は子のカバレッジを集めるのに使う
const PASSTHROUGH_ENV = ["PATH", "SystemRoot", "NODE_V8_COVERAGE"];

class PortConflictError extends Error {}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// 閉じてから子に渡すので、その間に他に取られることがある（startApp が 1 回やり直す）
function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, () => {
      const { port } = server.address();
      server.close((err) => (err ? reject(err) : resolve(port)));
    });
  });
}

function baseEnv() {
  const env = {};
  for (const key of PASSTHROUGH_ENV) {
    if (process.env[key] !== undefined) env[key] = process.env[key];
  }
  return env;
}

function findBootEnvId(stdout) {
  for (const line of stdout.split("\n")) {
    try {
      const obj = JSON.parse(line);
      if (obj && obj.evt === "boot") return obj.env_id;
    } catch {
      // JSON でない行（警告など）は読み飛ばす
    }
  }
  return undefined;
}

async function stopChild(child, exited) {
  if (child.exitCode !== null || child.signalCode !== null) {
    return { ...(await exited), forced: false };
  }
  try {
    if (child.connected) child.send("exit");
  } catch {
    // IPC が切れていれば、上限まで待ってから kill する
  }
  let timer;
  const timedOut = new Promise((resolve) => {
    timer = setTimeout(() => resolve("timeout"), STOP_TIMEOUT_MS);
  });
  const first = await Promise.race([exited, timedOut]);
  clearTimeout(timer);
  if (first !== "timeout") return { ...first, forced: false };
  child.kill();
  return { ...(await exited), forced: true };
}

async function launch({ env = {}, entry = "index.js", lambdaEndpoint = false }) {
  const port = await freePort();
  const childEnv = { ...baseEnv(), PORT: String(port), ...env };
  let target = `127.0.0.1:${port}`;
  if (lambdaEndpoint) {
    const injectedPort = await freePort();
    target = `127.0.0.1:${injectedPort}`;
    childEnv.AWS_LAMBDA_HTTP_ENDPOINT = target;
  }

  const child = spawn(process.execPath, ["--require", PRELOAD, entry], {
    cwd: APP_DIR,
    env: childEnv,
    stdio: ["ignore", "pipe", "pipe", "ipc"],
  });
  let stdout = "";
  let stderr = "";
  let spawnError;
  child.stdout.setEncoding("utf8").on("data", (chunk) => (stdout += chunk));
  child.stderr.setEncoding("utf8").on("data", (chunk) => (stderr += chunk));
  child.on("error", (err) => (spawnError = err));
  const exited = new Promise((resolve) => {
    child.once("exit", (code, signal) => resolve({ code, signal }));
  });

  const baseUrl = `http://${target}`;
  const handle = {
    baseUrl,
    port,
    target,
    child,
    stdout: () => stdout,
    stderr: () => stderr,
    stop: () => stopChild(child, exited),
  };

  const deadline = Date.now() + READY_TIMEOUT_MS;
  for (;;) {
    if (spawnError) throw new Error(`子プロセスを起動できない: ${spawnError.message}`);
    if (child.exitCode !== null || child.signalCode !== null) {
      const output = stdout + stderr;
      if (output.includes("EADDRINUSE")) {
        throw new PortConflictError(`ポート ${target} を取れなかった（子が終了した）`);
      }
      throw new Error(
        `子プロセスが起動前に終了した（code=${child.exitCode} signal=${child.signalCode}）\n--- stderr ---\n${stderr}`,
      );
    }

    let body;
    let status;
    try {
      const res = await fetch(`${baseUrl}/healthz`, {
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      status = res.status;
      body = await res.json().catch(() => undefined);
    } catch {
      // まだ listen していない（接続拒否・応答なし）。待ち続ける
    }

    if (status !== undefined) {
      const bootEnvId = findBootEnvId(stdout);
      if (bootEnvId !== undefined) {
        if (status === 200 && body && body.env_id === bootEnvId) return handle;
        await handle.stop();
        throw new PortConflictError(
          `ポート ${target} で別のプロセスが応答した（status=${status}）`,
        );
      }
      // boot ログは HTTP の応答より遅れて届くことがある
    }

    if (Date.now() >= deadline) {
      await handle.stop();
      throw new Error(
        `${READY_TIMEOUT_MS}ms 以内に ${baseUrl}/healthz が 200 を返さなかった\n--- stderr ---\n${stderr}`,
      );
    }
    await sleep(POLL_INTERVAL_MS);
  }
}

// /healthz が自分の子から 200 を返すまで待つ。ポート競合に負けたときだけ 1 回やり直す。
// lambdaEndpoint: true なら PORT とは別の空きポートを AWS_LAMBDA_HTTP_ENDPOINT に注入する
async function startApp(options = {}) {
  try {
    return await launch(options);
  } catch (err) {
    if (!(err instanceof PortConflictError)) throw err;
    return launch(options);
  }
}

module.exports = {
  startApp,
  freePort,
  PortConflictError,
  READY_TIMEOUT_MS,
  STOP_TIMEOUT_MS,
};
