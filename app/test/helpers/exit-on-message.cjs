// `node --require` で子プロセスに読ませる。Windows の kill() は強制終了でカバレッジが
// 書き出されないので、IPC で "exit" を受けたら process.exit(0) で終わらせる。
process.on("message", (m) => {
  if (m === "exit") process.exit(0);
});
