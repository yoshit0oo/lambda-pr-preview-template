// 本物の index.js を子プロセスで起動して HTTP で当てる。在庫はプロセス内にあるので、
// テストごとに起動し直す。親の process.env は子に引き継がない（helpers/start-app.js）
const test = require("node:test");
const assert = require("node:assert/strict");
const { startApp } = require("./helpers/start-app.js");

const GIT_SHA = "0123456789abcdef0123456789abcdef01234567";
const PR_NUMBER = "4242";
const BUILT_AT = "2026-11-28T00:00:00Z";
const PREVIEW_ENV = {
  PREVIEW_ID: `pr-${PR_NUMBER}`,
  PR_NUMBER,
  GIT_SHA,
  BUILT_AT,
};
const INITIAL_ITEMS = [
  { id: 1, name: "詰め替え用インク", qty: 3 },
  { id: 2, name: "A4 コピー用紙", qty: 12 },
];
const QTY_ERROR = "数量は 0 以上の整数で指定してください";

async function boot(t, options) {
  const app = await startApp(options);
  t.after(() => app.stop());
  return app;
}

function postForm(app, fields) {
  return fetch(`${app.baseUrl}/items`, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams(fields),
    // 302 そのものを見るため、リダイレクトを追わない
    redirect: "manual",
  });
}

function postJson(app, body) {
  return fetch(`${app.baseUrl}/items`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
    redirect: "manual",
  });
}

async function getJson(app, path) {
  const res = await fetch(`${app.baseUrl}${path}`);
  assert.equal(res.status, 200);
  return res.json();
}

async function getHtml(app) {
  const res = await fetch(`${app.baseUrl}/`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get("content-type"), /^text\/html/);
  return res.text();
}

function logLines(app) {
  const lines = [];
  for (const line of app.stdout().split("\n")) {
    try {
      lines.push(JSON.parse(line));
    } catch {
      // JSON でない行（警告など）は読み飛ばす
    }
  }
  return lines;
}

// 標準出力は HTTP の応答より遅れて届くことがあるので、ログが出るまで待つ
async function waitForLog(app, predicate, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const found = logLines(app).find(predicate);
    if (found) return found;
    if (Date.now() >= deadline) {
      assert.fail(`${timeoutMs}ms 待っても目的のログが出なかった\n--- stdout ---\n${app.stdout()}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

test("GET /healthz は 7 フィールドを返し、sha は GIT_SHA の先頭 7 文字", async (t) => {
  const app = await boot(t, { env: PREVIEW_ENV });
  const res = await fetch(`${app.baseUrl}/healthz`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get("content-type"), /^application\/json/);
  const body = await res.json();

  // デプロイ後のヘルスチェックがこの形を前提にしているので、キーの増減も型の変化も落とす
  assert.deepEqual(Object.keys(body).sort(), [
    "built_at",
    "env_id",
    "ok",
    "pr",
    "preview",
    "sha",
    "uptime_ms",
  ]);
  assert.equal(body.ok, true);
  assert.match(body.env_id, /^[0-9a-f]{8}$/);
  assert.equal(body.preview, `pr-${PR_NUMBER}`);
  assert.equal(body.pr, PR_NUMBER);
  assert.equal(body.sha, GIT_SHA.slice(0, 7));
  assert.equal(body.built_at, BUILT_AT);
  assert.equal(typeof body.uptime_ms, "number");
  assert.ok(body.uptime_ms >= 0);
});

test("環境変数が無いときの既定値（preview=local, pr=-, sha=unknown, built_at=unknown）", async (t) => {
  const app = await boot(t);
  const body = await getJson(app, "/healthz");
  assert.equal(body.preview, "local");
  assert.equal(body.pr, "-");
  assert.equal(body.sha, "unknown");
  assert.equal(body.built_at, "unknown");
});

test("GET /api/items は env_id・preview・初期データ 2 件を返す", async (t) => {
  const app = await boot(t, { env: PREVIEW_ENV });
  const body = await getJson(app, "/api/items");
  assert.deepEqual(Object.keys(body).sort(), ["env_id", "items", "preview"]);
  assert.match(body.env_id, /^[0-9a-f]{8}$/);
  assert.equal(body.preview, `pr-${PR_NUMBER}`);
  assert.deepEqual(body.items, INITIAL_ITEMS);
});

test("POST /items（フォーム）が成功すると / へ 302 し、3 件目が増える", async (t) => {
  const app = await boot(t);
  const res = await postForm(app, { name: "ホチキス針", qty: "2" });
  assert.equal(res.status, 302);
  assert.equal(res.headers.get("location"), "/");

  const { items } = await getJson(app, "/api/items");
  assert.equal(items.length, 3);
  assert.deepEqual(items[2], { id: 3, name: "ホチキス針", qty: 2 });
});

test("POST /items は 41 文字の name を 40 文字に切り詰める", async (t) => {
  const app = await boot(t);
  const name41 = "a".repeat(40) + "b";
  const res = await postForm(app, { name: name41, qty: "1" });
  assert.equal(res.status, 302);

  const { items } = await getJson(app, "/api/items");
  assert.equal(items[2].name, "a".repeat(40));
  assert.equal(items[2].name.length, 40);
});

test("POST /items は空の name を 400「品目が空です」で断り、在庫を変えない", async (t) => {
  const app = await boot(t);
  const res = await postForm(app, { name: "", qty: "1" });
  assert.equal(res.status, 400);
  assert.equal(await res.text(), "品目が空です");

  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items, INITIAL_ITEMS);
});

test("POST /items（フォーム）の数量 abc・空文字・-5・1.5 はどれも 400 で、在庫を変えない", async (t) => {
  const app = await boot(t);
  for (const qty of ["abc", "", "-5", "1.5"]) {
    const res = await postForm(app, { name: `数量 ${JSON.stringify(qty)}`, qty });
    assert.equal(res.status, 400, `qty=${JSON.stringify(qty)}`);
    assert.equal(await res.text(), QTY_ERROR, `qty=${JSON.stringify(qty)} の本文`);
  }

  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items, INITIAL_ITEMS);
});

test("POST /items（JSON 本文）でも追加でき、qty は数値のまま入る", async (t) => {
  const app = await boot(t);
  const res = await postJson(app, { name: "付箋", qty: 5 });
  assert.equal(res.status, 302);

  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items[2], { id: 3, name: "付箋", qty: 5 });
  assert.equal(typeof items[2].qty, "number");
});

test("本文なしの POST /items は 400 で、在庫を変えない", async (t) => {
  const app = await boot(t);
  const res = await fetch(`${app.baseUrl}/items`, { method: "POST", redirect: "manual" });
  assert.equal(res.status, 400);
  assert.equal(await res.text(), "品目が空です");

  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items, INITIAL_ITEMS);
});

test("GET / の帯に PR 番号とコミット SHA が出て、title に PR 番号が入る", async (t) => {
  const app = await boot(t, { env: PREVIEW_ENV });
  const html = await getHtml(app);

  assert.ok(html.includes(`<title>備品在庫 (PR #${PR_NUMBER})</title>`), "title");
  assert.ok(html.includes(`<span>PR #${PR_NUMBER}</span>`), "帯の PR 番号");
  assert.ok(html.includes(`commit <code>${GIT_SHA.slice(0, 7)}</code>`), "帯のコミット SHA");
  assert.ok(html.includes("<td>詰め替え用インク</td>"), "在庫の表");
});

test("<script> を含む品目名は GET / でエスケープされ、生の <script> が出ない", async (t) => {
  const app = await boot(t);
  const payload = "<script>alert(1)</script>";
  const res = await postForm(app, { name: payload, qty: "1" });
  assert.equal(res.status, 302);

  const html = await getHtml(app);
  assert.ok(!html.includes("<script>"), "生の <script> が出ていない");
  assert.ok(
    html.includes("<td>&lt;script&gt;alert(1)&lt;/script&gt;</td>"),
    "エスケープされて表に入っている",
  );
});

test("AWS_LAMBDA_HTTP_ENDPOINT があればそのアドレスで listen し、PORT では応答しない", async (t) => {
  const app = await boot(t, { env: PREVIEW_ENV, lambdaEndpoint: true });
  assert.notEqual(app.target, `127.0.0.1:${app.port}`, "注入先と PORT は別のポート");

  const body = await getJson(app, "/healthz");
  assert.equal(body.ok, true);

  const bootLog = logLines(app).find((obj) => obj.evt === "boot");
  assert.equal(bootLog.listen, app.target, "boot ログの listen が注入されたアドレス");

  await assert.rejects(
    fetch(`http://127.0.0.1:${app.port}/healthz`, { signal: AbortSignal.timeout(3000) }),
    "PORT のほうには誰も listen していない",
  );
});

test("環境変数由来の値も帯と title でエスケープされる", async (t) => {
  // 画面に出るのは GIT_SHA の先頭 7 文字だけなので、そこに < > " を入れる
  const app = await boot(t, {
    env: {
      PR_NUMBER: '<b>"7"</b>',
      GIT_SHA: '<i>"abc-rest-of-sha',
      BUILT_AT: "<u>now</u>",
    },
  });
  const html = await getHtml(app);

  assert.ok(!html.includes("<b>"), "PR 番号の生のタグが出ていない");
  assert.ok(!html.includes("<i>"), "SHA の生のタグが出ていない");
  assert.ok(!html.includes("<u>"), "ビルド時刻の生のタグが出ていない");
  assert.ok(
    html.includes("<title>備品在庫 (PR #&lt;b&gt;&quot;7&quot;&lt;/b&gt;)</title>"),
    "title の PR 番号",
  );
  assert.ok(html.includes("<span>PR #&lt;b&gt;&quot;7&quot;&lt;/b&gt;</span>"), "帯の PR 番号");
  assert.ok(html.includes("commit <code>&lt;i&gt;&quot;abc</code>"), "帯のコミット SHA");
  assert.ok(html.includes("build &lt;u&gt;now&lt;/u&gt;"), "帯のビルド時刻");
});

test("数量 0 は受け付け、数量を送らなければ 1 で入る", async (t) => {
  const app = await boot(t);
  const zero = await postForm(app, { name: "在庫切れの品目", qty: "0" });
  assert.equal(zero.status, 302, "数量 0");
  const omitted = await postForm(app, { name: "数量なし" });
  assert.equal(omitted.status, 302, "数量を送らない");

  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items.slice(2), [
    { id: 3, name: "在庫切れの品目", qty: 0 },
    { id: 4, name: "数量なし", qty: 1 },
  ]);
});

test("POST /items（JSON 本文）の数量 -1・2.5・\"x\" は 400、\"3\" は数値の 3 で入る", async (t) => {
  const app = await boot(t);
  for (const qty of [-1, 2.5, "x"]) {
    const res = await postJson(app, { name: `数量 ${JSON.stringify(qty)}`, qty });
    assert.equal(res.status, 400, `qty=${JSON.stringify(qty)}`);
    assert.equal(await res.text(), QTY_ERROR, `qty=${JSON.stringify(qty)} の本文`);
  }
  const before = await getJson(app, "/api/items");
  assert.deepEqual(before.items, INITIAL_ITEMS, "不正な数量では在庫が変わらない");

  const res = await postJson(app, { name: "クリップ", qty: "3" });
  assert.equal(res.status, 302);
  const { items } = await getJson(app, "/api/items");
  assert.deepEqual(items[2], { id: 3, name: "クリップ", qty: 3 });
  assert.equal(typeof items[2].qty, "number");
});

test("追加時のログに品目名が出ず、evt / id / qty / count だけが出る", async (t) => {
  const marker = "log-marker-7f3a9c";
  const app = await boot(t, { env: PREVIEW_ENV });
  const res = await postForm(app, { name: `品目 ${marker}`, qty: "4" });
  assert.equal(res.status, 302);

  const addLog = await waitForLog(app, (obj) => obj.evt === "add");
  assert.deepEqual(Object.keys(addLog).sort(), ["count", "env_id", "evt", "id", "preview", "qty"]);
  assert.equal(addLog.id, 3);
  assert.equal(addLog.qty, 4);
  assert.equal(addLog.count, 3);
  assert.ok(!app.stdout().includes(marker), "標準出力に品目名が出ていない");
  assert.ok(!app.stderr().includes(marker), "標準エラー出力にも品目名が出ていない");
});
