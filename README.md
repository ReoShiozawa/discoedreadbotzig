# zig-yomiage

[![Zig](https://img.shields.io/badge/Zig-0.15.2-F7A41D?logo=zig&logoColor=white)](https://ziglang.org/)
[![Discord](https://img.shields.io/badge/Discord-Bot-5865F2?logo=discord&logoColor=white)](https://discord.com/developers/applications)
[![VOICEVOX](https://img.shields.io/badge/VOICEVOX-TTS-00BCD4)](https://voicevox.hiroshiba.jp/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**Zig で実装した Discord 自動読み上げBot**

ボイスチャンネルに参加中に、テキストチャンネルへ投稿されたメッセージを [VOICEVOX](https://voicevox.hiroshiba.jp/) で音声合成してリアルタイムに読み上げます。

---

## 特徴

- **自動読み上げ** — `!join` 後、テキストチャンネルへの投稿を自動で読み上げ（`!` コマンドは除外）
- **ゼロ依存バイナリ** — Zig の標準ライブラリ + libopus のみ。Python ランタイム不要
- **完全な Voice Gateway 実装** — UDP IP Discovery・Opus エンコード・RTP 暗号化（`aead_xchacha20_poly1305_rtpsize`）をフルスクラッチ実装
- **インメモリ処理** — WAV ファイルをディスクに書き出さずメモリ上で合成〜送信

---

## 必要環境

| 依存 | バージョン | 備考 |
|---|---|---|
| [Zig](https://ziglang.org/) | 0.15.2 以上 | `zig version` で確認 |
| [VOICEVOX Engine](https://github.com/VOICEVOX/voicevox_engine) | 最新 | デフォルト `http://127.0.0.1:50021` |
| libopus | — | macOS: `brew install opus` |
| ffmpeg | — | macOS: `brew install ffmpeg` |

---

## セットアップ

### 1. リポジトリをクローン

```bash
git clone https://github.com/ReoShiozawa/discoedreadbotzig.git
cd discoedreadbotzig
```

### 2. 依存ライブラリをインストール（macOS）

```bash
brew install opus ffmpeg
```

### 3. `.env` ファイルを作成

```dotenv
# Discord Bot Token
# https://discord.com/developers/applications
TOKEN=your_discord_bot_token_here

# VOICEVOX Engine URL（デフォルトのまま通常は変更不要）
VOICEVOX_URL=http://127.0.0.1:50021

# VOICEVOX 話者 ID（0 = 四国めたん デフォルト）
VOICEVOX_SPEAKER_ID=0
```

### 4. VOICEVOX Engine を起動

VOICEVOX アプリまたは Engine を起動して `http://127.0.0.1:50021` が応答することを確認します。

```bash
curl http://127.0.0.1:50021/version
```

### 5. ビルド & 実行

```bash
zig build install
./zig-out/bin/zig-yomiage
```

---

## コマンド一覧

| コマンド | 説明 |
|---|---|
| `!join` | 送信者がいるボイスチャンネルにボットを参加させる |
| `!leave` | ボットを VC から退出させる |
| `!ping` | 応答テスト（`🏓 Pong!`） |
| `!help` | コマンド一覧を表示 |

**自動読み上げについて**  
ボットが VC に参加している間、`!` で始まらない通常メッセージが投稿されると自動で読み上げます。

---

## Discord Bot 設定

1. [Discord Developer Portal](https://discord.com/developers/applications) で Application を作成
2. **Bot** タブ → **Reset Token** でトークンを取得し `.env` に記入
3. **Privileged Gateway Intents** で以下を有効化
   - ✅ **Message Content Intent**
   - ✅ **Server Members Intent**
4. **OAuth2 → URL Generator** で Bot を招待

   推奨 Permissions:
   - `Send Messages`、`Read Messages / View Channels`
   - `Connect`（VC 参加）、`Speak`（音声送信）

---

## アーキテクチャ

```
src/
├── main.zig            — Discord Gateway 接続・イベントループ・VOICEVOX クライアント
└── voice_gateway.zig   — Voice Gateway WebSocket・IP Discovery・RTP 音声送信
```

### 音声送信フロー

```
テキスト投稿
    │
    ▼
VOICEVOX /audio_query → /synthesis（HTTP）
    │
    ▼ WAV バイト列（メモリ上）
    │
    ▼
ffmpeg（サブプロセス）: WAV → 生 PCM（48kHz 2ch）
    │
    ▼
libopus: PCM → Opus フレーム（20ms 単位）
    │
    ▼
XChaCha20-Poly1305 暗号化（aead_xchacha20_poly1305_rtpsize）
    │
    ▼
UDP RTP パケット → Discord Voice サーバー
```

---

## デバッグログを有効にする

デフォルトでは `std.log.info` 以上のみ出力されます。詳細ログが必要な場合は `src/main.zig` を変更してください：

```diff
 pub const std_options: std.Options = .{
-    .log_level = .info,
+    .log_level = .debug,
 };
```

---

## トラブルシューティング

### VOICEVOX に接続できない

```bash
curl http://127.0.0.1:50021/version
```

Engine が起動していない場合は VOICEVOX アプリケーションを先に起動してください。

### `!join` してもボットが VC に参加しない

- 送信者が VC に参加していることを確認してください
- ボットに `Connect`・`Speak` 権限が付与されているか確認してください
- `.env` の `TOKEN` が正しいか確認してください

### 音声が途切れる・聞こえない

- `ffmpeg` と `libopus` が正しくインストールされているか確認してください
- VOICEVOX Engine が安定して動作しているか確認してください

---

## 依存ライブラリ

- [zigcord](https://codeberg.org/lipfang/zigcord) — Zig 向け Discord API ライブラリ
- [libopus](https://opus-codec.org/) — Opus 音声コーデック
- [VOICEVOX Engine](https://github.com/VOICEVOX/voicevox_engine) — テキスト音声合成エンジン

---

## ライセンス

MIT License

Copyright (c) 2025 kinoko

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
