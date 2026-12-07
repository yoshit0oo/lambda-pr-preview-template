// プレビュー対象の小さなアプリ。
//
// Lambda Web Functions に載せるうえで外せない約束が 2 つある:
//   1. listen 先は Lambda が注入する AWS_LAMBDA_HTTP_ENDPOINT（host:port）から取る。
//      固定ポートで待つと revision も endpoint も Active 表示のまま、リクエストが 1 本も届かない
//      （Lambda は listen の開始を検証しない）
//   2. エントリは既定でパッケージ直下の index.js。ハンドラーの概念は無い
//
// 「いま開いている版（revision）がどの PR のものか」を画面で見分けられるように、
// PR 番号・コミット SHA・ビルド時刻を環境変数で受け、画面上部の帯に出す。
//
// endpoint は認証なしの公開 HTTPS で、URL を知っていれば誰でも書き込める。そのため
// 画面に埋め込む値はすべてエスケープし、入力は受け付ける形を絞り、利用者の入力はログに出さない。
const crypto = require("node:crypto");
const express = require("express");

const ENV_ID = crypto.randomUUID().slice(0, 8);
const BOOT_AT = new Date();
const META = {
  preview: process.env.PREVIEW_ID ?? "local",
  pr: process.env.PR_NUMBER ?? "-",
  sha: (process.env.GIT_SHA ?? "unknown").slice(0, 7),
  builtAt: process.env.BUILT_AT ?? "unknown",
};

// デモ用の在庫。あえてプロセス内に置く。実行環境が複数立つと、環境ごとに在庫が食い違うことを
// 画面で確かめられる（Web Functions ではプロセス内の状態は共有されない）
const items = [
  { id: 1, name: "詰め替え用インク", qty: 3 },
  { id: 2, name: "A4 コピー用紙", qty: 12 },
];

const app = express();
app.use(express.json());

function log(obj) {
  console.log(JSON.stringify({ env_id: ENV_ID, preview: META.preview, ...obj }));
}

// HTML に埋め込む値は、利用者の入力も環境変数由来の値も必ずここを通す。
// 環境変数は CI が PR の情報から組むが、値の中身までは保証しないので、入力と同じ扱いにする
function escapeHtml(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

// 数量は 0 以上の安全な整数（Number.MAX_SAFE_INTEGER まで）だけを受け付ける。
// フォームからは文字列、JSON からは数値か文字列で届く。Number() にそのまま渡すと
// "abc" が NaN、"" が 0、"1e3" が 1000 になって通ってしまうので、文字列は数字だけの並びに限る。
// 未指定（undefined / null）は 1。受け付けられない値は null を返す
function parseQty(raw) {
  if (raw === undefined || raw === null) return 1;
  let qty;
  if (typeof raw === "number") {
    qty = raw;
  } else if (typeof raw === "string" && /^[0-9]+$/.test(raw)) {
    qty = Number(raw);
  } else {
    return null;
  }
  return Number.isSafeInteger(qty) && qty >= 0 ? qty : null;
}

function banner() {
  return `<div class="banner">
  <strong>プレビュー環境</strong>
  <span>PR #${escapeHtml(META.pr)}</span><span>commit <code>${escapeHtml(META.sha)}</code></span>
  <span>build ${escapeHtml(META.builtAt)}</span><span>env <code>${escapeHtml(ENV_ID)}</code></span>
</div>`;
}

const style = `<style>
body{font-family:system-ui;margin:0 0 3rem}
.banner{background:#1f2933;color:#fff;padding:.6rem 1rem;display:flex;gap:1rem;flex-wrap:wrap;font-size:.85rem}
.banner code{background:#333f4d;padding:0 .25rem;border-radius:3px}
main{margin:1.5rem}
table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:.35rem .7rem}
form{margin-top:1rem;display:flex;gap:.5rem}
input{padding:.3rem}
</style>`;

app.get("/", (_req, res) => {
  const rows = items
    .map(
      (i) =>
        `<tr><td>${escapeHtml(i.id)}</td><td>${escapeHtml(i.name)}</td><td>${escapeHtml(i.qty)}</td></tr>`,
    )
    .join("\n");
  res.type("html").send(`<!doctype html><meta charset="utf-8"><title>備品在庫 (PR #${escapeHtml(META.pr)})</title>
${style}${banner()}
<main>
<h1>備品在庫</h1>
<table><tr><th>ID</th><th>品目</th><th>数量</th></tr>
${rows}</table>
<form method="post" action="/items">
  <input name="name" placeholder="品目" required>
  <input name="qty" type="number" value="1" min="0" style="width:5rem">
  <button type="submit">追加</button>
</form>
<p><a href="/healthz">/healthz</a> ・ <a href="/api/items">/api/items</a></p>
</main>`);
});

app.post("/items", express.urlencoded({ extended: false }), (req, res) => {
  // Content-Type も本文も無いリクエストでは、どちらのパーサーも動かず req.body が undefined のまま残る。
  // そのまま読むと例外で 500 になるので、空の本文として扱い、下の検査で 400 にする
  const body = req.body ?? {};
  const name = String(body.name ?? "").slice(0, 40);
  if (name === "") {
    res.status(400).send("品目が空です");
    return;
  }
  const qty = parseQty(body.qty);
  if (qty === null) {
    res.status(400).send("数量は 0 以上の整数で指定してください");
    return;
  }
  const id = items.length + 1;
  items.push({ id, name, qty });
  // 品目名は出さない。認証なしの公開 endpoint なので、第三者が入力した文字列がそのままログに残る
  log({ evt: "add", id, qty, count: items.length });
  res.redirect("/");
});

app.get("/api/items", (_req, res) => {
  res.json({ env_id: ENV_ID, preview: META.preview, items });
});

app.get("/healthz", (_req, res) => {
  res.json({
    ok: true,
    env_id: ENV_ID,
    preview: META.preview,
    pr: META.pr,
    sha: META.sha,
    built_at: META.builtAt,
    uptime_ms: Date.now() - BOOT_AT.getTime(),
  });
});

const injected = process.env.AWS_LAMBDA_HTTP_ENDPOINT;
if (!injected) {
  // ローカルで動かすときだけのフォールバック。Lambda 上では必ず注入される
  const port = Number(process.env.PORT ?? 3000);
  app.listen(port, () => log({ evt: "boot", listen: `local:${port}` }));
} else {
  const [host, port] = injected.split(":");
  app.listen(Number(port), host, () =>
    log({ evt: "boot", listen: injected, boot_ms: Date.now() - BOOT_AT.getTime() }),
  );
}
