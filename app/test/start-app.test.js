// 起動ヘルパー自身のテスト。ここが壊れると app.test.js の結果を信用できない
const test = require("node:test");
const assert = require("node:assert/strict");
const { startApp, READY_TIMEOUT_MS } = require("./helpers/start-app.js");

test("存在しないエントリを起動させると、待ちの上限より前に失敗を報告する", async () => {
  const startedAt = Date.now();
  await assert.rejects(startApp({ entry: "does-not-exist.js" }), (err) => {
    assert.match(err.message, /起動前に終了/);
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
