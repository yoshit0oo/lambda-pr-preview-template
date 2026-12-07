// テスト用の前置きスクリプト。`node --require` で子プロセスに読ませる。index.js は変えない。
//
// 子プロセスをシグナルで止めない理由:
//   - Windows の ChildProcess#kill() は SIGTERM を送っても受け側のハンドラを通らず、即座に終了させる
//     （Node のドキュメント: Windows では POSIX シグナルが無く、kill はプロセスを強制終了する）
//   - 強制終了では V8 のカバレッジ（NODE_V8_COVERAGE）が書き出されない
// そこで親から IPC で "exit" を受けたら process.exit(0) で正常終了させる。
// process.exit なら OS を問わずカバレッジの書き出しが走る余地が残る。
process.on("message", (m) => {
  if (m === "exit") process.exit(0);
});
