# AI Terminal

A native macOS terminal built for running multiple AI coding agents side by side (AppKit + `libghostty`, MIT License).

Monitor per-tab process-tree memory and agent working/waiting state every 3 seconds, hibernate idle sessions to reclaim gigabytes of RAM while preserving terminal history and session IDs (Claude Code, Codex, Antigravity, OpenCode), and automatically resume the exact conversation when you select the tab again.

---

Mac で複数の AI コーディングエージェントと並行して作業するためのネイティブターミナルです（MIT ライセンス）。1 つのタブに 1 つの端末を開き、タブごとの子プロセスツリーのメモリ使用量と稼働状態を見ながら、待機中の会話を休眠させてメモリを空け、タブを選び直したときに同じ会話を再開できます。

画面には AppKit と Ghostty（`libghostty`）を使い、`lmux` の端末表示、日本語入力、コピーと貼り付けの処理を取り込んでいます。

## ビルド・テスト・インストール

macOS 14 以降と Xcode（Swift 6 以降）が必要です。初回実行時は `scripts/bootstrap.sh` が固定コミット（`GHOSTTY_COMMIT`）の Ghostty と Zig を取得し、SHA-256 を照合したうえで `GhosttyKit.xcframework` をビルドします。

```bash
# アプリケーションバンドルのビルド（build/AITerminal.app）
bash scripts/bundle.sh release

# /Applications/AITerminal.app へのインストール
bash scripts/bundle.sh release --install

# 単体テストの実行
swift test
```

## タブとウィンドウを開く

AI Terminal をもう一度開いたり、Dock でアイコンをクリックしたりすると、最後に使ったウィンドウが前に出ます。タブは増えません。ウィンドウを閉じた後や最小化した後も、元のウィンドウが戻ります。Finder からフォルダを開いたときは、フォルダごとにタブができます。

- **新しいタブ**は `⌘T` または左上の「＋ 新規タブ」で開きます。
- **別のウィンドウ**は `⌘N` で開きます。Dock のアイコンを右クリックして「新規タブ」「新規ウィンドウ」を選ぶこともできます。
- **作業中のタブを別のウィンドウに移す**には、タブが 2 つ以上あるときにタブを右クリックして「新しいウィンドウに移動」を選びます。

ウィンドウを複数開いても、Dock のアプリアイコンは 1 つです。赤い閉じるボタンまたは `⇧⌘W` でウィンドウを閉じると、その中のタブは作業を続けたまま残りのウィンドウに移ります。最後のウィンドウを閉じると、タブを残して画面を隠します。タブの作業を終了するには `⌘W` でタブを閉じます。

## 対話を始めていないタブをまとめて閉じる

「セッション」メニューかタブの右クリックで「対話を始めていないタブをすべて閉じる」を選びます。すべてのウィンドウで、シェルだけのタブと、AI を起動して最初の入力を待っているタブを閉じます。対話を始めたタブ、入力途中のタブ、コマンドを実行中のタブは残ります。

## タブの状態とメモリ使用量

左の一覧には、タブごとに状態を示すアイコン、タイトル、メモリ使用量が約 3 秒ごとに更新されて表示されます。表示していない裏タブは GPU 描画を休止してメモリを解放しつつ、裏で進む出力は受け取り続けます。

- **回る緑の輪**: AI が回答や作業を進めています。
- **灰色のキーボード**: AI が入力待ちの状態です。
- **緑の再生マーク**: AI 以外のコマンドを実行しています。
- **端末のマーク**: シェルだけのタブです。
- **月のマーク / 赤い一時停止マーク**: 休眠中 / 一時停止中です。

## 休眠・会話の自動再開・メモリ上限保護

- **休眠（Hibernation）**: タブを一覧に残したまま中のプロセスを終了してメモリを解放します。タブを選ぶと前の画面控えと作業フォルダが戻り、特定済みの AI 会話（Claude Code・Codex・Antigravity・OpenCode）を許可された安全な起動フラグのみで再開します。プロンプトや未知のフラグを含む起動引数は再送しません。
- **メモリ上限保護**: 初期設定ではタブの使用量が 4 GB を 30 秒超えて続いた場合にそのタブの処理を自動一時停止します。Mac 全体のメモリ逼迫時には、自動休眠が有効な場合に待機時間の長い裏タブから順に休眠します。
- **出力履歴の保存**: 制御シーケンスを除去した端末出力を `~/Library/Application Support/AITerminal/` にパーミッション `0600` でタブごとに記録し、50 MB ごとに直前 1 世代を残してローテーションします。タブを閉じると履歴と画面控えを削除します。

## 主なショートカット

- `⌘T`: 新規タブ ／ `⌘1`〜`⌘9` または `⇧⌘[`・`⇧⌘]`: タブ移動
- `⌘W`: 現在のタブを閉じる
- `⇧⌘M`: 現在のタブを手動休眠 ／ `⇧⌘H`: 待機中の裏タブを一括休眠
- `⇧⌘P`: ピン留め切替 ／ `⇧⌘J`: 入力待ちまたは一時停止中のタブへ移動
- `⇧⌘L`: 選択中タブの出力履歴を開く

## ライセンス

[LICENSE](LICENSE)（MIT License）。同梱・リンクしているコンポーネント（Ghostty / `libghostty`、`lmux` 等）の著作権表示とライセンス全文は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) に記載しています。
