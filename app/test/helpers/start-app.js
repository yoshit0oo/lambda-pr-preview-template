// テスト用の起動ヘルパー。index.js を子プロセスとして起動し、HTTP で叩ける状態になるまで待つ。
//
// index.js を require せず子プロセスにする理由:
//   - index.js は読み込んだ瞬間に listen し、在庫をモジュール内の配列に持つ。同じプロセスで
//     読み込むと起動の分岐（AWS_LAMBDA_HTTP_ENDPOINT の有無）を 1 回しか試せず、在庫も共有される
//   - 子プロセスなら、テストごとに環境変数と在庫をまっさらにできる。index.js にテスト用の分岐を持ち込まない
//
// listen の失敗の見分け方:
//   Express 5 の app.listen は 'error' イベントを listen のコールバックに渡すだけで投げない
//   （node_modules/express/lib/application.js の app.listen）。index.js はそのコールバックの
//   引数を見ずに boot ログを出すので、ポートの取り合い（EADDRINUSE）に負けても子は落ちず、
//   標準エラー出力にも何も出ない。そこで「boot ログの env_id」と「/healthz が返した env_id」を
//   突き合わせ、違っていたら別のプロセスがそのポートで待っていると判断する。
//   子が EADDRINUSE を出して終了した場合（Express の挙動が変わった場合）も同じ扱いにする。
const { spawn } = require("node:child_process");
const net = require("node:net");
const path = require("node:path");

const APP_DIR = path.resolve(__dirname, "..", "..");
const PRELOAD = path.join(__dirname, "exit-on-message.cjs");

const READY_TIMEOUT_MS = 10_000;
const POLL_INTERVAL_MS = 100;
const REQUEST_TIMEOUT_MS = 1_000;
const STOP_TIMEOUT_MS = 5_000;

// 親の process.env からはこれだけ渡す。ランナーや手元の環境変数（PREVIEW_ID など）で
// テストの結果が変わらないようにするため。
//   PATH            : 起動に要る最小限
//   SystemRoot      : Windows では名前解決など一部の機能がこれを参照し、欠けると失敗することがある
//   NODE_V8_COVERAGE: `node --test --experimental-test-coverage` が子のカバレッジを集める先。
//                     結果には影響しない
const PASSTHROUGH_ENV = ["PATH", "SystemRoot", "NODE_V8_COVERAGE"];

class PortConflictError extends Error {}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// 空きポートを 1 つ得る。閉じてから子に渡すので、その間に他に取られる余地は残る
// （その場合は PortConflictError になり、startApp が 1 回だけやり直す）。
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
    // IPC が既に切れている。下の上限待ちのあと kill に落ちる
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
    // Lambda が注入する host:port の形を真似る。PORT とは別のポートにして、
    // index.js がどちらで listen したかを見分けられるようにする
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
        // 応答したのは自分の子ではない。子を止めてからやり直しを促す
        await handle.stop();
        throw new PortConflictError(
          `ポート ${target} で別のプロセスが応答した（status=${status}）`,
        );
      }
      // 応答は来たが boot ログがまだ届いていない。標準出力のパイプは HTTP と順序が保証されない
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

// index.js を子プロセスで起動し、/healthz が自分の子から 200 を返すまで待つ。
// ポートの取り合いに負けたときだけ、新しいポートで 1 回やり直す。2 回目の失敗はそのまま投げる。
//   env            : 子に渡す環境変数（PREVIEW_ID / PR_NUMBER / GIT_SHA / BUILT_AT など）
//   entry          : 起動するファイル（既定 index.js。起動失敗のテストで差し替える）
//   lambdaEndpoint : true なら AWS_LAMBDA_HTTP_ENDPOINT=127.0.0.1:<空きポート> を注入し、
//                    そのアドレスで待つ。PORT には別の空きポートが入る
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
