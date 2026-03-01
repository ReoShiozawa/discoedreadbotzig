const std = @import("std");
const zigcord = @import("zigcord");
const voice_gateway = @import("voice_gateway.zig");

/// デフォルトログレベルを info に設定
/// std.log.debug 呼び出しはビルドモードに関わらず出力されなくなる
/// デバッグ出力が必要な場合は `zig build -Dlog-level=debug` でオーバーライド可
pub const std_options: std.Options = .{
    .log_level = .info,
};

// ==============================================================
// .env ファイルパーサー
// ==============================================================
fn loadEnvFile(allocator: std.mem.Allocator) !std.StringHashMap([]const u8) {
    var env_map = std.StringHashMap([]const u8).init(allocator);

    // .env ファイルを開く
    const env_file = std.fs.cwd().openFile(".env", .{}) catch |err| {
        std.log.warn(".env ファイルが見つかりません: {}", .{err});
        return env_map;
    };
    defer env_file.close();

    // ファイル内容を読み込む
    const file_content = try env_file.readToEndAlloc(allocator, 64 * 1024);
    defer allocator.free(file_content);

    // 行単位でパース
    var lines = std.mem.splitSequence(u8, file_content, "\n");
    while (lines.next()) |line| {
        // コメント行と空行をスキップ
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) {
            continue;
        }

        // key=value をパース
        if (std.mem.indexOf(u8, trimmed, "=")) |eq_pos| {
            const key = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
            const value = std.mem.trim(u8, trimmed[eq_pos + 1 ..], " \t\"");

            // map に追加（重複する場合は最後の値を使用）
            try env_map.put(try allocator.dupe(u8, key), try allocator.dupe(u8, value));
        }
    }

    return env_map;
}

// ==============================================================
// URL パーセントエンコード (RFC 3986)
// 日本語などのマルチバイト文字を %XX 形式にエンコードする
// ==============================================================
fn urlPercentEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .{};
    defer result.deinit(allocator);
    for (input) |byte| {
        // 非予約文字はそのまま (ALPHA / DIGIT / "-" / "_" / "." / "~")
        if (std.ascii.isAlphanumeric(byte) or
            byte == '-' or byte == '_' or byte == '.' or byte == '~')
        {
            try result.append(allocator, byte);
        } else {
            var buf: [3]u8 = undefined;
            const encoded = try std.fmt.bufPrint(&buf, "%{X:0>2}", .{byte});
            try result.appendSlice(allocator, encoded);
        }
    }
    return result.toOwnedSlice(allocator);
}

// ==============================================================
// 設定管理構造体
// .envファイルから設定を読み込む
// ==============================================================
const Config = struct {
    token: []const u8,
    voicevox_url: []const u8,
    voicevox_speaker_id: i32,
    allocator: std.mem.Allocator,

    /// .env ファイルと環境変数から設定を読み込む
    fn loadFromEnv(allocator: std.mem.Allocator) !Config {
        var env_map = try loadEnvFile(allocator);
        defer {
            var iter = env_map.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            env_map.deinit();
        }

        // Token を読み込む（.env または環境変数から）
        const token = env_map.get("TOKEN") orelse std.process.getEnvVarOwned(allocator, "TOKEN") catch |err| {
            std.log.err("TOKEN が見つかりません (.env または環境変数 TOKEN を設定してください)", .{});
            return err;
        };
        const token_copy = try allocator.dupe(u8, token);

        // VOICEVOX URL
        const voicevox_url = env_map.get("VOICEVOX_URL") orelse "http://127.0.0.1:50021";
        const voicevox_url_copy = try allocator.dupe(u8, voicevox_url);

        // VOICEVOX スピーカー ID
        const speaker_id_str = env_map.get("VOICEVOX_SPEAKER_ID") orelse "0";
        const voicevox_speaker_id = try std.fmt.parseInt(i32, speaker_id_str, 10);

        return Config{
            .token = token_copy,
            .voicevox_url = voicevox_url_copy,
            .voicevox_speaker_id = voicevox_speaker_id,
            .allocator = allocator,
        };
    }

    /// リソースの解放
    fn deinit(self: *Config) void {
        self.allocator.free(self.token);
        self.allocator.free(self.voicevox_url);
    }
};

// ==============================================================
// VOICEVOX API クライアント
// ==============================================================
const VoiceVoxClient = struct {
    allocator: std.mem.Allocator,
    base_url: []const u8,
    speaker_id: i32,

    /// VOICEVOXクライアントを初期化
    fn init(allocator: std.mem.Allocator, base_url: []const u8, speaker_id: i32) VoiceVoxClient {
        return VoiceVoxClient{
            .allocator = allocator,
            .base_url = base_url,
            .speaker_id = speaker_id,
        };
    }

    /// テキストを音声に変換して WAV バイト列をメモリに返す (ディスク書き込みなし)
    /// 戻り値: allocator で確保した WAV バイト列 (呼び出し元が free すること)
    fn synthesizeToMemory(self: VoiceVoxClient, allocator: std.mem.Allocator, text: []const u8) ![]u8 {
        std.log.debug("音声合成を開始: '{s}'", .{text});

        // ------------------------------------------------------
        // Step 1: /audio_query で音声クエリ JSON を取得
        // テキストを URL パーセントエンコードして渡す
        // ------------------------------------------------------
        const encoded_text = try urlPercentEncode(allocator, text);
        defer allocator.free(encoded_text);

        const query_url = try std.fmt.allocPrint(
            allocator,
            "{s}/audio_query?text={s}&speaker={}",
            .{ self.base_url, encoded_text, self.speaker_id },
        );
        defer allocator.free(query_url);

        var curl1 = std.process.Child.init(
            &.{ "curl", "-s", "-X", "POST", query_url },
            allocator,
        );
        curl1.stdout_behavior = .Pipe;
        curl1.stderr_behavior = .Ignore;
        try curl1.spawn();

        const json_bytes = try curl1.stdout.?.readToEndAlloc(allocator, 1024 * 1024);
        defer allocator.free(json_bytes);
        _ = try curl1.wait();

        if (json_bytes.len == 0) return error.VoicevoxQueryFailed;
        // VOICEVOX エラーレスポンスは {"detail":"..."} 形式
        // 正常な audio_query レスポンスは {"speedScale":... などで始まる
        // detail キーがあればエラーと判断
        if (std.mem.indexOf(u8, json_bytes, "\"detail\"") != null and
            std.mem.indexOf(u8, json_bytes, "\"speedScale\"") == null)
        {
            std.log.err("VOICEVOX audio_query エラー: {s}", .{json_bytes[0..@min(json_bytes.len, 200)]});
            return error.VoicevoxQueryFailed;
        }

        // ------------------------------------------------------
        // Step 2: /synthesis に POST して WAV バイト列を取得
        // ------------------------------------------------------
        const synth_url = try std.fmt.allocPrint(
            allocator,
            "{s}/synthesis?speaker={}",
            .{ self.base_url, self.speaker_id },
        );
        defer allocator.free(synth_url);

        var curl2 = std.process.Child.init(
            &.{
                "curl",                           "-s",
                "-X",                             "POST",
                synth_url,                        "-H",
                "Content-Type: application/json", "--data-binary",
                "@-",
            },
            allocator,
        );
        curl2.stdin_behavior = .Pipe;
        curl2.stdout_behavior = .Pipe;
        curl2.stderr_behavior = .Ignore;
        try curl2.spawn();

        try curl2.stdin.?.writeAll(json_bytes);
        curl2.stdin.?.close();
        curl2.stdin = null;

        const wav_bytes = try curl2.stdout.?.readToEndAlloc(allocator, 10 * 1024 * 1024);
        _ = try curl2.wait();

        // WAV ファイルはマジックバイト "RIFF" で始まる
        if (wav_bytes.len < 4 or !std.mem.eql(u8, wav_bytes[0..4], "RIFF")) {
            std.log.err("VOICEVOX synthesis 失敗 (WAV ではない): {d} bytes, 先頭={s}", .{
                wav_bytes.len,
                if (wav_bytes.len > 0) wav_bytes[0..@min(wav_bytes.len, 60)] else "(空)",
            });
            allocator.free(wav_bytes);
            return error.VoicevoxSynthesisFailed;
        }

        std.log.debug("音声合成完了: {d} bytes", .{wav_bytes.len});
        return wav_bytes;
    }
};

// ==============================================================
// Voice セッション状態管理
// voice_state_update と voice_server_update の両方が揃ったら
// Voice Gateway スレッドを起動する
// ==============================================================
const VoiceSession = struct {
    allocator: std.mem.Allocator,

    /// !join を実行して接続待ち中か
    pending: bool = false,
    /// Voice Gateway スレッドが起動済みか
    connected: bool = false,

    // voice_state_update から取得するボットの session_id
    my_session_id: ?[]u8 = null,
    // voice_server_update から取得する接続情報
    voice_token: ?[]u8 = null,
    voice_endpoint: ?[]u8 = null,
    voice_guild_id: ?u64 = null,

    /// Voice Gateway スレッド
    voice_thread: ?std.Thread = null,
    creds: ?*voice_gateway.VoiceCredentials = null,

    /// 音声ファイルキュー (!read → Voice Gateway スレッドに渡す)
    audio_queue: voice_gateway.AudioQueue,

    fn init(allocator: std.mem.Allocator) VoiceSession {
        return .{
            .allocator = allocator,
            .audio_queue = voice_gateway.AudioQueue.init(allocator),
        };
    }

    fn deinit(self: *VoiceSession) void {
        if (self.my_session_id) |s| self.allocator.free(s);
        if (self.voice_token) |t| self.allocator.free(t);
        if (self.voice_endpoint) |e| self.allocator.free(e);
        self.audio_queue.deinit();
    }

    /// session_id と voice_server_update の両方が揃ったら
    /// Voice Gateway スレッドを起動する
    fn tryConnect(self: *VoiceSession, my_user_id: u64) void {
        if (self.connected) return;
        if (!self.pending) return;
        const session_id = self.my_session_id orelse return;
        const token = self.voice_token orelse return;
        const endpoint = self.voice_endpoint orelse return;
        const guild_id = self.voice_guild_id orelse return;

        std.log.info("✅ Voice 接続情報が揃いました。スレッド起動...", .{});

        // VoiceCredentials をヒープに確保 (スレッドが使用するため)
        const creds = self.allocator.create(voice_gateway.VoiceCredentials) catch {
            std.log.err("VoiceCredentials のメモリ確保失敗", .{});
            return;
        };
        creds.* = voice_gateway.VoiceCredentials{
            .allocator = self.allocator,
            .endpoint = endpoint,
            .token = token,
            .session_id = session_id,
            .guild_id = guild_id,
            .user_id = my_user_id,
        };

        // 所有権を creds に移したのでポインタをクリア
        self.voice_endpoint = null;
        self.voice_token = null;
        self.my_session_id = null;
        self.creds = creds;
        self.connected = true;

        // Voice Gateway スレッドを起動
        self.voice_thread = std.Thread.spawn(
            .{},
            voice_gateway.runVoiceGateway,
            .{ self.allocator, creds, &self.audio_queue },
        ) catch {
            std.log.err("Voice Gateway スレッド起動失敗", .{});
            creds.deinit();
            self.allocator.destroy(creds);
            self.creds = null;
            self.connected = false;
            return;
        };
        std.log.info("🎙️ Voice Gateway スレッド起動完了！", .{});
    }

    /// VC から退出してリソースをリセット
    fn disconnect(self: *VoiceSession) void {
        self.audio_queue.shutdown();
        if (self.voice_thread) |t| {
            t.join();
            self.voice_thread = null;
        }
        if (self.creds) |cr| {
            cr.deinit();
            self.allocator.destroy(cr);
            self.creds = null;
        }
        // キューをリセット
        self.audio_queue.deinit();
        self.audio_queue = voice_gateway.AudioQueue.init(self.allocator);

        self.pending = false;
        self.connected = false;
        if (self.my_session_id) |s| {
            self.allocator.free(s);
            self.my_session_id = null;
        }
        if (self.voice_token) |t| {
            self.allocator.free(t);
            self.voice_token = null;
        }
        if (self.voice_endpoint) |e| {
            self.allocator.free(e);
            self.voice_endpoint = null;
        }
        self.voice_guild_id = null;
    }
};

// ==============================================================
// メイン関数
// ==============================================================
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{
        .stack_trace_frames = if (std.debug.sys_can_stack_trace) 100 else 0,
    }){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var config = try Config.loadFromEnv(allocator);
    defer config.deinit();

    std.log.info("=== Zig 読み上げBot (Voice 対応版) ===", .{});
    std.log.info("VOICEVOX URL: {s}", .{config.voicevox_url});

    // Discord REST API クライアント
    var endpoint_client = zigcord.EndpointClient.init(allocator, .{ .bot = config.token });
    defer endpoint_client.deinit();

    // Discord Gateway クライアント
    // guild_voice_states = true : VC の参加/退出イベントを受信するために必要
    var gateway_client = try zigcord.gateway.Client.init(
        allocator,
        config.token,
        zigcord.model.Intents{
            .guild_messages = true,
            .message_content = true,
            .guild_voice_states = true, // VC 参加状態の追跡に必須
        },
    );
    defer gateway_client.deinit();

    // ボット自身のユーザー ID を Ready イベントから取得
    const my_user_id = gateway_client.getReadyEvent().user.id.asU64();
    std.log.info("ボット起動完了 (user_id={})", .{my_user_id});

    // VOICEVOX クライアント
    var voicevox = VoiceVoxClient.init(allocator, config.voicevox_url, config.voicevox_speaker_id);

    // ユーザーの VC 状態を追跡するマップ (user_id → channel_id)
    var user_voice_states = std.AutoHashMap(u64, u64).init(allocator);
    defer user_voice_states.deinit();

    // Voice セッション管理
    var voice_session = VoiceSession.init(allocator);
    defer voice_session.deinit();

    // ==========================================================
    // メインイベントループ
    // ==========================================================
    while (true) {
        const event = gateway_client.readEvent() catch |err| switch (err) {
            // Discord が送る heartbeat ACK やその他未対応イベントは無視して続行
            error.JsonError => {
                std.log.warn("イベント解析エラー (スキップ): {}", .{err});
                continue;
            },
            // zigcord reconnect 失敗 (errno 49 等の一時的なネットワークエラー後)
            error.Disconnected => {
                std.log.warn("Gateway 切断 (再接続中…): {}", .{err});
                std.Thread.sleep(1000 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        defer event.deinit();

        const event_data = event.event orelse continue;

        switch (event_data) {
            // --------------------------------------------------
            // VC への参加/退出イベント
            // すべてのユーザーの VC 状態を追跡する
            // --------------------------------------------------
            .voice_state_update => |vsu| {
                const uid = vsu.user_id.asU64();
                const cid: u64 = if (vsu.channel_id) |ch| ch.asU64() else 0;

                // VC 状態マップを更新
                if (cid == 0) {
                    _ = user_voice_states.remove(uid);
                } else {
                    try user_voice_states.put(uid, cid);
                }

                // ボット自身の voice_state_update → session_id を保存
                if (uid == my_user_id and voice_session.pending) {
                    std.log.debug("ボットの session_id 取得", .{});
                    const sid = try allocator.dupe(u8, vsu.session_id);
                    if (voice_session.my_session_id) |old| allocator.free(old);
                    voice_session.my_session_id = sid;
                    voice_session.tryConnect(my_user_id);
                }
            },

            // --------------------------------------------------
            // Voice サーバー情報イベント
            // Voice Gateway への接続情報が含まれる
            // --------------------------------------------------
            .voice_server_update => |vsu| {
                if (!voice_session.pending) continue;

                const endpoint = vsu.endpoint orelse {
                    std.log.err("voice_server_update の endpoint が null", .{});
                    continue;
                };

                std.log.debug("voice_server_update 受信: endpoint={s}", .{endpoint});

                const token_copy = try allocator.dupe(u8, vsu.token);
                const endpoint_copy = try allocator.dupe(u8, endpoint);
                if (voice_session.voice_token) |old| allocator.free(old);
                if (voice_session.voice_endpoint) |old| allocator.free(old);
                voice_session.voice_token = token_copy;
                voice_session.voice_endpoint = endpoint_copy;
                voice_session.voice_guild_id = vsu.guild_id.asU64();
                voice_session.tryConnect(my_user_id);
            },

            // --------------------------------------------------
            // テキストメッセージイベント
            // --------------------------------------------------
            .message_create => |msg_event| {
                const content = msg_event.message.content;
                std.log.debug("メッセージ: {s}", .{content});

                if (std.mem.eql(u8, content, "!join")) {
                    // VC に参加
                    if (voice_session.connected) {
                        (try endpoint_client.createMessage(
                            msg_event.message.channel_id,
                            .{ .content = .initSome("⚠️ 既に VC に接続中です。`!leave` で退出してから再接続してください") },
                        )).deinit();
                        continue;
                    }

                    // コマンド送信者のユーザー ID
                    const author_id: u64 = switch (msg_event.message.author) {
                        .user => |u| u.id.asU64(),
                        .webhook => 0,
                    };

                    // ギルド ID を取得
                    const guild_id = msg_event.guild_id.asSome() orelse {
                        (try endpoint_client.createMessage(
                            msg_event.message.channel_id,
                            .{ .content = .initSome("❌ このコマンドはサーバー内でのみ使用できます") },
                        )).deinit();
                        continue;
                    };

                    // 送信者の現在 VC チャンネルを検索
                    const channel_id = user_voice_states.get(author_id) orelse {
                        (try endpoint_client.createMessage(
                            msg_event.message.channel_id,
                            .{ .content = .initSome(
                                "❌ あなたが VC にいません。\n" ++
                                    "先にボイスチャンネルに参加してから `!join` を実行してください",
                            ) },
                        )).deinit();
                        continue;
                    };

                    // Discord Gateway に Voice State Update を送信 (VC 参加要求)
                    try gateway_client.writeEvent(zigcord.gateway.SendEvent.updateVoiceState(.{
                        .guild_id = guild_id,
                        .channel_id = zigcord.model.Snowflake.fromU64(channel_id),
                        .self_mute = false,
                        .self_deaf = false,
                    }));

                    voice_session.pending = true;
                    std.log.debug("Voice State Update 送信 (guild={}, channel={})", .{
                        guild_id.asU64(), channel_id,
                    });

                    (try endpoint_client.createMessage(
                        msg_event.message.channel_id,
                        .{ .content = .initSome("🔌 VC に接続中... しばらくお待ちください") },
                    )).deinit();
                } else if (std.mem.eql(u8, content, "!leave")) {
                    // VC から退出
                    if (!voice_session.connected and !voice_session.pending) {
                        (try endpoint_client.createMessage(
                            msg_event.message.channel_id,
                            .{ .content = .initSome("❌ ボットは VC に接続していません") },
                        )).deinit();
                        continue;
                    }

                    const guild_id = msg_event.guild_id.asSome() orelse continue;

                    // Discord に VC 退出を通知 (channel_id = null)
                    try gateway_client.writeEvent(zigcord.gateway.SendEvent.updateVoiceState(.{
                        .guild_id = guild_id,
                        .channel_id = null,
                        .self_mute = false,
                        .self_deaf = false,
                    }));

                    voice_session.disconnect();

                    (try endpoint_client.createMessage(
                        msg_event.message.channel_id,
                        .{ .content = .initSome("👋 VC から退出しました") },
                    )).deinit();
                } else if (std.mem.eql(u8, content, "!ping")) {
                    (try endpoint_client.createMessage(
                        msg_event.message.channel_id,
                        .{ .content = .initSome("🏓 Pong!") },
                    )).deinit();
                } else if (std.mem.eql(u8, content, "!help")) {
                    (try endpoint_client.createMessage(
                        msg_event.message.channel_id,
                        .{ .content = .initSome(
                            "📚 **Zig 読み上げBot (自動読み上げ版)**\n\n" ++
                                "**🎤 VC コマンド:**\n" ++
                                "• `!join` - ボットをあなたの VC に参加させます\n" ++
                                "• `!leave` - ボットを VC から退出させます\n\n" ++
                                "**📝 その他:**\n" ++
                                "• `!ping` - 応答テスト\n" ++
                                "• `!help` - このヘルプを表示\n\n" ++
                                "**🚀 使い方:**\n" ++
                                "1. ボイスチャンネルに参加する\n" ++
                                "2. `!join` でボットを VC に招待\n" ++
                                "3. テキストチャンネルに書き込むと自動で読み上げ！\n" ++
                                "4. `!leave` でボットを退出\n\n" ++
                                "**⚙️ 必要なもの:**\n" ++
                                "• VOICEVOX (http://127.0.0.1:50021 で起動していること)\n" ++
                                "• ボットに VC への接続権限",
                        ) },
                    )).deinit();
                } else if (!std.mem.startsWith(u8, content, "!")) {
                    // ------------------------------------------
                    // 自動読み上げ: VC 接続中かつ通常メッセージ
                    // ------------------------------------------
                    if (voice_session.connected and content.len > 0) {
                        const wav_bytes = voicevox.synthesizeToMemory(allocator, content) catch |err| {
                            std.log.err("自動読み上げ 音声合成エラー: {}", .{err});
                            continue;
                        };
                        // push がコピーするので元スライスは即 free
                        defer allocator.free(wav_bytes);
                        try voice_session.audio_queue.push(wav_bytes);
                    }
                }
            },

            else => {},
        }
    }
}
