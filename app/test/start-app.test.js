// 起動ヘルパー自身のテスト。
// ヘルパーが失敗を黙って待ち続けたり、子プロセスを残したりすると、app.test.js の結果が
// 信用できなくなる。そこでヘルパーの 2 つの約束だけを先に確かめる。
const test = require("node:test");
const assert = require("node:assert/strict");
const { startApp, READY_TIMEOUT_MS } = require("./helpers/start-app.js");

test("存在しないエントリを起動させると、待ちの上限より前に失敗を報告する", async () => {
  const startedAt = Date.now();
  await assert.rejects(startApp({ entry: "does-not-exist.js" }), (err) => {
    assert.match(err.message, /起動前に終了/);
    // 子の標準エラー出力（モジュールが見つからない旨）を添えて返す
    assert.match(err.message, /does-not-exist\.js/);
    return true;
  });
  assert.ok(
    Date.now() - startedAt < READY_TIMEOUT_MS,
    "子が落ちたことを上限まで待たずに報告すること",
  );
});

test("stop() のあとに子プロセスが残っていない", async () => {
  const app = await startApp();
  const result = await app.stop();
  assert.equal(typeof app.child.exitCode, "number", "子が終了コードを持って終わっていること");
  assert.equal(result.forced, false, "IPC の exit で正常終了し、kill に落ちていないこと");
  assert.equal(result.code, 0);
});
