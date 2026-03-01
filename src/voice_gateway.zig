//! Discord Voice Gateway クライアント
//!
//! Discord のボイスチャンネル接続プロトコルを実装しています。
//!
//! 接続の流れ：
//! 1. メインGatewayで Voice State Update (op:4) を送信 → VC に参加
//! 2. voice_state_update イベントで session_id を取得
//! 3. voice_server_update イベントで endpoint + token を取得
//! 4. Voice Gateway WebSocket に接続 (wss://endpoint?v=4)
//! 5. UDP IP ディスカバリー
//! 6. XSalsa20Poly1305 暗号化 + Opus エンコードで音声を送信

const std = @import("std");

// libopus C バインディング (Homebrew: /opt/homebrew/lib/libopus.dylib)
const c = @cImport({
    @cInclude("opus/opus.h");
});

// ================================================================
// カスタム WebSocket クライアント (weebsocket 不使用)
// ================================================================

/// std.http.Client + 手製 WebSocket フレームで Voice Gateway に接続する
/// weebsocket との違い: Close フレームのコード/理由を直接ログできる
const VoiceWs = struct {
    http_client: std.http.Client,
    req: ?std.http.Client.Request,

    fn init(allocator: std.mem.Allocator) VoiceWs {
        return .{
            .http_client = .{ .allocator = allocator },
            .req = null,
        };
    }

    fn deinit(self: *VoiceWs) void {
        if (self.req) |*r| {
            if (r.connection) |hconn| hconn.closing = true;
            r.deinit();
            self.req = null;
        }
        self.http_client.deinit();
    }

    fn connect(self: *VoiceWs, url: []const u8) !void {
        const uri = try std.Uri.parse(url);

        // ランダムな Sec-WebSocket-Key を生成
        const B64 = std.base64.standard.Encoder;
        var raw: [16]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(@bitCast(std.time.microTimestamp()));
        prng.random().bytes(&raw);
        var key: [B64.calcSize(16)]u8 = undefined;
        _ = B64.encode(&key, &raw);

        const extra = [_]std.http.Header{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Sec-WebSocket-Key", .value = &key },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Origin", .value = "https://discord.com" },
        };
        var req = try self.http_client.request(.GET, uri, .{
            .headers = .{ .connection = .{ .override = "Upgrade" } },
            .extra_headers = &extra,
        });
        errdefer req.deinit();

        try req.sendBodiless();
        var resp_hdrs: [4096]u8 = undefined;
        const resp = try req.receiveHead(&resp_hdrs);
        if (resp.head.status != .switching_protocols) {
            std.log.err("🔴 Voice WS Upgrade 失敗: {d}", .{@intFromEnum(resp.head.status)});
            return error.UpgradeFailed;
        }

        // プールに戻らないようにする
        if (req.connection) |hconn| hconn.closing = true;
        self.req = req;
        std.log.debug("✅ Voice WS 接続完了 (HTTP 101 受信)", .{});
    }

    /// WebSocket マスク付きテキストフレームを送信
    fn sendText(self: *VoiceWs, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(@bitCast(std.time.microTimestamp()));
        prng.random().bytes(&mask);

        var hdr: [14]u8 = undefined;
        var hlen: usize = 2;
        hdr[0] = 0x81; // FIN=1, opcode=Text(1)
        if (payload.len <= 125) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 65535) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @as(u16, @intCast(payload.len)), .big);
            hlen += 2;
        } else return error.PayloadTooLarge;
        @memcpy(hdr[hlen..][0..4], &mask);
        hlen += 4;

        const hconn = self.req.?.connection.?;
        const w = hconn.writer();
        try w.writeAll(hdr[0..hlen]);
        for (payload, 0..) |b, i| try w.writeByte(b ^ mask[i % 4]);
        // 重要: connection.flush() を呼ぶことで TLS 暗号化バッファと TCP ストリームバッファの両方をフラッシュする
        // w.flush() だけだと TLS バッファ → stream_writer バッファ までしか行かずデータが TCP ソケットに届かない
        try hconn.flush();
    }

    /// ちょうど buf.len バイトを buf に読み込む
    fn readExact(self: *VoiceWs, buf: []u8) !void {
        const r = self.req.?.connection.?.reader();
        for (buf) |*b| {
            b.* = try r.takeInt(u8, .big);
        }
    }

    /// WebSocket フレームを受信してペイロードを返す
    /// テキスト/バイナリ → allocator で確保した []u8 (呼び出し元が free する)
    /// Close フレーム → コード/理由をログして error.ServerClosed を返す
    /// Ping → Pong 送信して次フレームへ
    fn recvText(self: *VoiceWs, allocator: std.mem.Allocator) ![]u8 {
        while (true) {
            var hdr2: [2]u8 = undefined;
            try self.readExact(&hdr2);
            const opcode: u8 = hdr2[0] & 0x0F;
            const masked: bool = (hdr2[1] & 0x80) != 0;
            var plen: u64 = hdr2[1] & 0x7F;
            if (plen == 126) {
                var ext: [2]u8 = undefined;
                try self.readExact(&ext);
                plen = std.mem.readInt(u16, &ext, .big);
            } else if (plen == 127) {
                var ext: [8]u8 = undefined;
                try self.readExact(&ext);
                plen = std.mem.readInt(u64, &ext, .big);
            }
            var mask4: [4]u8 = .{0} ** 4;
            if (masked) try self.readExact(&mask4);

            const data = try allocator.alloc(u8, @intCast(plen));
            // errdefer を使わず各ブランチで明示的に free (二重解放防止)
            self.readExact(data) catch |err| {
                allocator.free(data);
                return err;
            };
            if (masked) {
                for (data, 0..) |*b, i| b.* ^= mask4[i % 4];
            }

            switch (opcode) {
                0x1, 0x2 => { // テキスト / バイナリ
                    std.log.debug("📨 Voice WS 受信 ({d} bytes): {s}", .{
                        data.len,
                        data[0..@min(data.len, 200)],
                    });
                    return data;
                },
                0x8 => { // Close
                    if (data.len >= 2) {
                        const code: u16 = std.mem.readInt(u16, data[0..2], .big);
                        const reason = if (data.len > 2) data[2..] else "";
                        std.log.err("💪 Voice WS Close: code={d} reason='{s}'", .{ code, reason });
                    } else {
                        std.log.err("💪 Voice WS Close (ステータスなし)", .{});
                    }
                    allocator.free(data);
                    return error.ServerClosed;
                },
                0x9 => { // Ping → Pong (マスク付き, ペイロードなし)
                    allocator.free(data); // Ping ペイロードは不要
                    const hconn2 = self.req.?.connection.?;
                    try hconn2.writer().writeAll(&.{ 0x8A, 0x80, 0, 0, 0, 0 });
                    try hconn2.flush();
                    continue;
                },
                else => {
                    std.log.warn("⚠️ 未知 WS opcode=0x{x} ({d} bytes) - スキップ", .{ opcode, plen });
                    allocator.free(data);
                    continue;
                },
            }
        }
    }
};

/// Discord がサポートする音声暗号化モード
/// v3 以前の xsalsa20_poly1305 は廃止済み
const EncMode = enum {
    xchacha20_poly1305_rtpsize, // aead_xchacha20_poly1305_rtpsize (優先)
    aes256_gcm_rtpsize, // aead_aes256_gcm_rtpsize (フォールバック)

    fn name(self: EncMode) []const u8 {
        return switch (self) {
            .xchacha20_poly1305_rtpsize => "aead_xchacha20_poly1305_rtpsize",
            .aes256_gcm_rtpsize => "aead_aes256_gcm_rtpsize",
        };
    }
};

// ================================================================
// 定数定義
// ================================================================

/// Discord が要求するサンプルレート (48kHz)
const SAMPLE_RATE: c_int = 48000;
/// ステレオ (2チャンネル)
const CHANNELS: c_int = 2;
/// 20ms フレームサイズ (48000 * 0.02 = 960 サンプル)
const FRAME_SIZE: c_int = 960;
/// 1フレームのバイト数 (960 samples * 2 channels * 2 bytes/sample)
const FRAME_BYTES: usize = 960 * 2 * 2;
/// Discord が受け入れる最大 Opus パケットサイズ
const MAX_OPUS_BYTES: usize = 1276;

// ================================================================
// Voice 接続情報
// ================================================================

/// Voice Gateway に接続するための認証情報
pub const VoiceCredentials = struct {
    allocator: std.mem.Allocator,
    /// Voice サーバーのホスト名 (例: "us-east-xxx.discord.media")
    endpoint: []u8,
    /// Voice 接続用トークン
    token: []u8,
    /// ボットの Voice セッション ID
    session_id: []u8,
    /// ギルド (サーバー) ID
    guild_id: u64,
    /// ボットのユーザー ID
    user_id: u64,

    pub fn deinit(self: *VoiceCredentials) void {
        self.allocator.free(self.endpoint);
        self.allocator.free(self.token);
        self.allocator.free(self.session_id);
    }
};

// ================================================================
// 音声ファイルキュー (スレッドセーフ)
// ================================================================

/// メインスレッドからボイスゲートウェイスレッドへ音声データを渡すキュー (インメモリ)
pub const AudioQueue = struct {
    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    /// アロケータ (Zig 0.15.2 の ArrayList は外部アロケータ方式)
    allocator: std.mem.Allocator,
    /// 再生待ち WAV バイト列のリスト (所有済み)
    items: std.ArrayList([]u8) = .{},
    /// true になるとボイスゲートウェイスレッドが終了
    stop: bool = false,

    pub fn init(allocator: std.mem.Allocator) AudioQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *AudioQueue) void {
        for (self.items.items) |item| {
            self.allocator.free(item);
        }
        self.items.deinit(self.allocator);
    }

    /// WAV バイト列をキューに追加 (メインスレッドから呼ぶ)
    pub fn push(self: *AudioQueue, wav_bytes: []const u8) !void {
        const owned = try self.allocator.dupe(u8, wav_bytes);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.items.append(self.allocator, owned);
        self.condition.signal();
    }

    /// キューから WAV バイト列を取得 (ブロッキング・ボイススレッドから呼ぶ)
    /// stop が true になると null を返す
    pub fn pop(self: *AudioQueue) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.items.items.len == 0 and !self.stop) {
            self.condition.wait(&self.mutex);
        }
        if (self.items.items.len > 0) {
            return self.items.orderedRemove(0);
        }
        return null;
    }

    /// キューを停止してスレッドを終わらせる
    pub fn shutdown(self: *AudioQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stop = true;
        self.condition.signal();
    }
};

// ================================================================
// Voice Gateway スレッドのエントリポイント
// ================================================================

/// std.Thread.spawn から呼ばれる Voice Gateway スレッド関数
pub fn runVoiceGateway(
    allocator: std.mem.Allocator,
    creds: *VoiceCredentials,
    queue: *AudioQueue,
) void {
    voiceGatewayMain(allocator, creds, queue) catch |err| {
        std.log.err("🔴 Voice Gateway エラー: {}", .{err});
    };
    std.log.info("🎙️ Voice Gateway スレッド終了", .{});
}

// ================================================================
// Heartbeat スレッド
// ================================================================

/// Voice Gateway WebSocket のハートビートを管理するコンテキスト
const HeartbeatCtx = struct {
    /// 送信時に voice_ws への排他アクセスを保証するミューテックス
    mutex: *std.Thread.Mutex,
    conn: *VoiceWs,
    interval_ms: u64,
    stop: std.atomic.Value(bool),

    fn run(ctx: *HeartbeatCtx) void {
        var elapsed_ms: u64 = 0;
        while (!ctx.stop.load(.acquire)) {
            std.Thread.sleep(100 * std.time.ns_per_ms); // 100ms 刻みでチェック
            if (ctx.stop.load(.acquire)) break;
            elapsed_ms += 100;
            if (elapsed_ms >= ctx.interval_ms) {
                elapsed_ms = 0;
                var hb_buf: [64]u8 = undefined;
                if (std.fmt.bufPrint(&hb_buf, "{{\"op\":3,\"d\":{d}}}", .{std.time.milliTimestamp()})) |hb_json| {
                    ctx.mutex.lock();
                    ctx.conn.sendText(hb_json) catch {};
                    ctx.mutex.unlock();
                } else |_| {}
                std.log.debug("💓 Voice heartbeat 送信", .{});
            }
        }
    }
};

// ================================================================
// Voice Gateway メインロジック
// ================================================================

fn voiceGatewayMain(
    allocator: std.mem.Allocator,
    creds: *VoiceCredentials,
    queue: *AudioQueue,
) !void {
    // --------------------------------------------------------------
    // STEP 1: Voice Gateway WebSocket に接続
    // --------------------------------------------------------------
    // Discord の endpoint は "host:PORT" 形式のことがある
    // discord.py と同様に :80 と :443 のみ除去し、それ以外のポートはそのまま使う
    // 例: "c-nrt10-xxx.discord.media:2083" → wss://c-nrt10-xxx.discord.media:2083?v=4
    // ポートはセッションが紐づくボイスサーバーのインスタンスを示すため除去してはいけない
    var endpoint = creds.endpoint;
    if (std.mem.endsWith(u8, endpoint, ":443")) {
        endpoint = endpoint[0 .. endpoint.len - 4];
    } else if (std.mem.endsWith(u8, endpoint, ":80")) {
        endpoint = endpoint[0 .. endpoint.len - 3];
    }

    var url_buf: [512]u8 = undefined;
    // Discord Voice Gateway の WSS URL
    // https:// スキームを使って TLS 接続を確実にする
    const url_str = try std.fmt.bufPrint(&url_buf, "https://{s}/?v=4", .{endpoint});
    std.log.info("🔌 Voice Gateway 接続中: {s}", .{url_str});

    var voice_ws = VoiceWs.init(allocator);
    defer voice_ws.deinit();
    try voice_ws.connect(url_str);

    // --------------------------------------------------------------
    // STEP 2: Hello イベント受信 (op=8)
    // heartbeat_interval を取得してハートビート間隔を設定
    // --------------------------------------------------------------
    var heartbeat_interval_ms: u64 = 5000;
    {
        const hello_json = try voice_ws.recvText(allocator);
        defer allocator.free(hello_json);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            hello_json,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        if (parsed.value.object.get("op")) |op| {
            if (op.integer == 8) {
                if (parsed.value.object.get("d")) |d| {
                    if (d.object.get("heartbeat_interval")) |hi| {
                        heartbeat_interval_ms = switch (hi) {
                            .float => |f| @intFromFloat(f),
                            .integer => |i| @intCast(i),
                            else => 5000,
                        };
                    }
                }
            }
        }
        std.log.debug("✅ Hello 受信: heartbeat={d}ms", .{heartbeat_interval_ms});
    }

    // --------------------------------------------------------------
    // STEP 3: Identify 送信 (op=0)
    // Discord Voice Gateway は Hello 直後に Identify を最初のメッセージとして期待する
    // heartbeat より先に送る必要がある
    // --------------------------------------------------------------
    {
        var identify_buf: [512]u8 = undefined;
        const identify_json = try std.fmt.bufPrint(
            &identify_buf,
            "{{\"op\":0,\"d\":{{\"server_id\":\"{d}\",\"user_id\":\"{d}\",\"session_id\":\"{s}\",\"token\":\"{s}\"}}}}",
            .{ creds.guild_id, creds.user_id, creds.session_id, creds.token },
        );
        std.log.debug("📤 Voice Identify JSON: {s}", .{identify_json});
        try voice_ws.sendText(identify_json);
    }
    std.log.debug("📤 Voice Identify 送信", .{});

    // --------------------------------------------------------------
    // STEP 4: Ready イベント待機 (op=2)
    // SSRC (音声識別子)、Voice サーバーの IP/Port を取得
    // --------------------------------------------------------------
    var ssrc: u32 = 0;
    var voice_ip_buf: [65]u8 = undefined;
    var voice_ip_len: usize = 0;
    var voice_port: u16 = 0;
    // Discord Ready の modes リストから選択した暗号化モード
    var enc_mode: EncMode = .xchacha20_poly1305_rtpsize;

    ready_loop: while (true) {
        std.log.debug("⏳ Voice Ready 待機中 (op=2)...", .{});
        const msg_json = try voice_ws.recvText(allocator);
        defer allocator.free(msg_json);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            msg_json,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        const op_val = parsed.value.object.get("op") orelse continue;
        const op: i64 = switch (op_val) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => continue,
        };
        switch (op) {
            2 => { // Ready
                const d = parsed.value.object.get("d").?.object;
                ssrc = switch (d.get("ssrc").?) {
                    .integer => |i| @intCast(i),
                    .float => |f| @intFromFloat(f),
                    else => return error.InvalidSsrc,
                };
                const ip_str = d.get("ip").?.string;
                @memcpy(voice_ip_buf[0..ip_str.len], ip_str);
                voice_ip_len = ip_str.len;
                voice_port = switch (d.get("port").?) {
                    .integer => |i| @intCast(i),
                    .float => |f| @intFromFloat(f),
                    else => return error.InvalidPort,
                };
                // 暗号化モードを Discord が対応するモードリストから選択
                // 優先順: aead_xchacha20_poly1305_rtpsize > aead_aes256_gcm_rtpsize
                if (d.get("modes")) |modes_val| {
                    if (modes_val == .array) {
                        var found_xchacha = false;
                        var found_aes = false;
                        for (modes_val.array.items) |m| {
                            if (m == .string) {
                                if (std.mem.eql(u8, m.string, "aead_xchacha20_poly1305_rtpsize")) found_xchacha = true;
                                if (std.mem.eql(u8, m.string, "aead_aes256_gcm_rtpsize")) found_aes = true;
                            }
                        }
                        if (found_xchacha) {
                            enc_mode = .xchacha20_poly1305_rtpsize;
                        } else if (found_aes) {
                            enc_mode = .aes256_gcm_rtpsize;
                        }
                    }
                }
                std.log.debug("✅ Voice Ready: ssrc={d}, {s}:{d} enc={s}", .{
                    ssrc,
                    voice_ip_buf[0..voice_ip_len],
                    voice_port,
                    enc_mode.name(),
                });
                break :ready_loop;
            },
            6 => {}, // heartbeat ACK (無視)
            8 => {}, // 再度 Hello (無視)
            else => std.log.debug("⚠️  Voice Gateway 未知 op={d} (Ready 待機中)", .{op}),
        }
    }

    // --------------------------------------------------------------
    // Ready 受信後に Heartbeat スレッドを起動
    // ws_conn への送信は mutex で保護する
    // --------------------------------------------------------------
    var send_mutex = std.Thread.Mutex{};
    var hb_ctx = HeartbeatCtx{
        .mutex = &send_mutex,
        .conn = &voice_ws,
        .interval_ms = heartbeat_interval_ms,
        .stop = std.atomic.Value(bool).init(false),
    };
    const hb_thread = try std.Thread.spawn(.{}, HeartbeatCtx.run, .{&hb_ctx});
    defer {
        hb_ctx.stop.store(true, .release);
        hb_thread.join();
    }
    std.log.debug("💓 Heartbeat スレッド起動 (interval={d}ms)", .{heartbeat_interval_ms});

    // --------------------------------------------------------------
    // STEP 5: UDP ソケット作成 + IP ディスカバリー
    // Discord が外部 IP/Port を確認するための特殊 UDP パケットを送受信
    // --------------------------------------------------------------
    const udp_sock = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, 0);
    defer std.posix.close(udp_sock);

    const voice_ip_str = voice_ip_buf[0..voice_ip_len];
    const server_addr = try std.net.Address.parseIp4(voice_ip_str, voice_port);

    // IP ディスカバリーパケット (74バイト固定)
    // [type(2)] [length(2)] [ssrc(4)] [zeros(66)]
    var discovery: [74]u8 = .{0} ** 74;
    discovery[0] = 0x00;
    discovery[1] = 0x01; // Type: Request
    discovery[2] = 0x00;
    discovery[3] = 70; // Length
    std.mem.writeInt(u32, discovery[4..8], ssrc, .big);

    _ = try std.posix.sendto(
        udp_sock,
        &discovery,
        0,
        &server_addr.any,
        server_addr.getOsSockLen(),
    );

    // レスポンスから外部 IP/Port を解析
    var resp_buf: [74]u8 = undefined;
    var from_addr: std.posix.sockaddr = undefined;
    var from_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr);
    _ = try std.posix.recvfrom(udp_sock, &resp_buf, 0, &from_addr, &from_len);

    // レスポンス形式: [type(2)] [length(2)] [ssrc(4)] [ip(64, null終端)] [port(2)]
    var external_ip_buf: [65]u8 = undefined;
    var external_ip_len: usize = 0;
    var external_port: u16 = 0;

    if (resp_buf[0] == 0x00 and resp_buf[1] == 0x02) {
        var i: usize = 8;
        while (i < 72 and resp_buf[i] != 0) : (i += 1) {
            external_ip_buf[i - 8] = resp_buf[i];
        }
        external_ip_len = i - 8;
        external_port = std.mem.readInt(u16, resp_buf[72..74], .big);
        std.log.debug("🌐 外部IP発見: {s}:{d}", .{
            external_ip_buf[0..external_ip_len],
            external_port,
        });
    } else {
        return error.IpDiscoveryFailed;
    }

    // --------------------------------------------------------------
    // STEP 6: Select Protocol 送信 (op=1)
    // 使用する暗号化モードを Discord に通知
    // --------------------------------------------------------------
    {
        var proto_buf: [320]u8 = undefined;
        const proto_json = try std.fmt.bufPrint(
            &proto_buf,
            "{{\"op\":1,\"d\":{{\"protocol\":\"udp\",\"data\":{{\"address\":\"{s}\",\"port\":{d},\"mode\":\"{s}\"}}}}}}",
            .{ external_ip_buf[0..external_ip_len], external_port, enc_mode.name() },
        );
        send_mutex.lock();
        try voice_ws.sendText(proto_json);
        send_mutex.unlock();
    }
    std.log.debug("📤 Select Protocol 送信 ({s})", .{enc_mode.name()});

    // --------------------------------------------------------------
    // STEP 7: Session Description 受信 (op=4)
    // 32バイトの暗号化キーを取得
    // --------------------------------------------------------------
    var secret_key: [32]u8 = undefined;

    session_loop: while (true) {
        const msg_json = try voice_ws.recvText(allocator);
        defer allocator.free(msg_json);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            msg_json,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        const op_val2 = parsed.value.object.get("op") orelse continue;
        const op2: i64 = switch (op_val2) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => continue,
        };
        if (op2 == 4) {
            const d = parsed.value.object.get("d").?.object;
            const key_arr = d.get("secret_key").?.array;
            for (key_arr.items, 0..) |item, i| {
                secret_key[i] = switch (item) {
                    .integer => |v| @intCast(v),
                    .float => |v| @intFromFloat(v),
                    else => 0,
                };
            }
            std.log.debug("🔑 Session Description 受信: 暗号鍵取得完了", .{});
            break :session_loop;
        }
    }

    // --------------------------------------------------------------
    // STEP 8: Speaking 送信 (op=5)
    // 音声を送信する準備ができたことを Discord に通知
    // --------------------------------------------------------------
    {
        var speak_buf: [128]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&speak_buf);
        try fbs.writer().print(
            "{{\"op\":5,\"d\":{{\"speaking\":1,\"delay\":0,\"ssrc\":{d}}}}}",
            .{ssrc},
        );
        const speak_json = fbs.getWritten();
        send_mutex.lock();
        try voice_ws.sendText(speak_json);
        send_mutex.unlock();
    }
    std.log.info("🎤 Voice Gateway 接続完了！音声待機中...", .{});

    // --------------------------------------------------------------
    // STEP 9: 音声ストリーミングループ
    // キューから WAV ファイルを取得して再生
    // --------------------------------------------------------------
    var rtp_sequence: u16 = 0;
    var rtp_timestamp: u32 = 0;
    // rtpsize モードの暗号化 nonce カウンタ (パケットの末尾 4 バイトに付加)
    var nonce_ctr: u32 = 0;

    while (true) {
        // キューから次の WAV データを取得 (ブロッキング)
        const wav_data = queue.pop() orelse break;
        defer queue.allocator.free(wav_data);

        std.log.debug("🔊 音声再生: {d} bytes", .{wav_data.len});

        // Speaking フラグを再送 (音声の途切れ後)
        {
            var speak_buf: [128]u8 = undefined;
            var speak_fbs = std.io.fixedBufferStream(&speak_buf);
            if (speak_fbs.writer().print(
                "{{\"op\":5,\"d\":{{\"speaking\":1,\"delay\":0,\"ssrc\":{d}}}}}",
                .{ssrc},
            )) {
                send_mutex.lock();
                voice_ws.sendText(speak_fbs.getWritten()) catch {};
                send_mutex.unlock();
            } else |_| {}
        }

        streamAudio(
            allocator,
            udp_sock,
            server_addr,
            wav_data,
            ssrc,
            secret_key,
            enc_mode,
            &rtp_sequence,
            &rtp_timestamp,
            &nonce_ctr,
        ) catch |err| {
            std.log.err("音声ストリームエラー: {}", .{err});
        };

        // 音声終了後、Speaking を false に
        {
            var speak_buf: [128]u8 = undefined;
            var speak_fbs = std.io.fixedBufferStream(&speak_buf);
            if (speak_fbs.writer().print(
                "{{\"op\":5,\"d\":{{\"speaking\":0,\"delay\":0,\"ssrc\":{d}}}}}",
                .{ssrc},
            )) {
                send_mutex.lock();
                voice_ws.sendText(speak_fbs.getWritten()) catch {};
                send_mutex.unlock();
            } else |_| {}
        }

        std.log.debug("✅ 音声再生完了", .{});
    }
}

// ================================================================
// 音声ストリーミング
// ================================================================

/// WAV バイト列を ffmpeg でデコード → Opus エンコード → 暗号化 → UDP 送信 (インメモリ)
fn streamAudio(
    allocator: std.mem.Allocator,
    udp_sock: std.posix.socket_t,
    server_addr: std.net.Address,
    wav_data: []const u8,
    ssrc: u32,
    secret_key: [32]u8,
    enc_mode: EncMode,
    rtp_sequence: *u16,
    rtp_timestamp: *u32,
    nonce_ctr: *u32,
) !void {
    // ffmpeg で stdin (pipe:0) から WAV を読み込み、48kHz ステレオ 16-bit PCM に変換して stdout (pipe:1) に出力
    var ffmpeg = std.process.Child.init(
        &.{
            "ffmpeg",
            "-i", "pipe:0", // stdin から WAV データを読み込む
            "-ar", "48000", // サンプルレート: 48kHz
            "-ac", "2", // チャンネル数: ステレオ
            "-f",        "s16le", // フォーマット: 16-bit リトルエンディアン PCM
            "-loglevel", "quiet",
            "pipe:1",
        },
        allocator,
    );
    ffmpeg.stdin_behavior = .Pipe;
    ffmpeg.stdout_behavior = .Pipe;
    ffmpeg.stderr_behavior = .Ignore;
    try ffmpeg.spawn();

    // WAV データを ffmpeg の stdin に書き込んで閉じる
    try ffmpeg.stdin.?.writeAll(wav_data);
    ffmpeg.stdin.?.close();
    ffmpeg.stdin = null;

    const stdout = ffmpeg.stdout.?;
    defer {
        ffmpeg.stdout = null;
        _ = ffmpeg.wait() catch {};
    }

    // Opus エンコーダーを初期化
    var opus_error: c_int = 0;
    const encoder = c.opus_encoder_create(
        SAMPLE_RATE,
        CHANNELS,
        c.OPUS_APPLICATION_VOIP, // 音声通話向け最適化
        &opus_error,
    );
    if (opus_error != c.OPUS_OK or encoder == null) {
        return error.OpusEncoderInitFailed;
    }
    defer c.opus_encoder_destroy(encoder);

    // PCM バッファ (20ms フレーム)
    var pcm_buf: [FRAME_BYTES]u8 = undefined;
    // Opus エンコード後のバッファ
    var opus_buf: [MAX_OPUS_BYTES]u8 = undefined;
    // 送信用パケットバッファ
    // rtpsize レイアウト: RTPヘッダ(12) | 暗号文(opus_len) | 認証タグ(16) | nonce_counter(4)
    var packet_buf: [12 + MAX_OPUS_BYTES + 16 + 4]u8 = undefined;

    while (true) {
        // 20ms 分の PCM データを読み込む
        const bytes_read = stdout.readAll(&pcm_buf) catch break;
        if (bytes_read == 0) break;

        // 不完全なフレームはゼロパディング (最後のフレーム)
        if (bytes_read < FRAME_BYTES) {
            @memset(pcm_buf[bytes_read..], 0);
        }

        // Opus エンコード
        // pcm_buf の int16 配列として渡す
        const pcm_i16: [*]const i16 = @ptrCast(@alignCast(&pcm_buf));
        const opus_len = c.opus_encode(
            encoder,
            pcm_i16,
            FRAME_SIZE, // 1チャンネルあたりのサンプル数 (960)
            &opus_buf,
            MAX_OPUS_BYTES,
        );
        if (opus_len < 0) {
            std.log.err("Opus エンコードエラー: {d}", .{opus_len});
            continue;
        }
        const opus_data = opus_buf[0..@intCast(opus_len)];

        // ------------------------------------------------------
        // RTP ヘッダー構築 (12バイト)
        // [ver=2, pad=0, ext=0, cc=0] [marker=0, pt=120(Opus)]
        // [sequence(2)] [timestamp(4)] [ssrc(4)]
        // ------------------------------------------------------
        packet_buf[0] = 0x80; // Version=2, Padding=0, Extension=0, CC=0
        packet_buf[1] = 0x78; // Marker=0, Payload Type=120 (Opus)
        std.mem.writeInt(u16, packet_buf[2..4], rtp_sequence.*, .big);
        std.mem.writeInt(u32, packet_buf[4..8], rtp_timestamp.*, .big);
        std.mem.writeInt(u32, packet_buf[8..12], ssrc, .big);

        // ------------------------------------------------------
        // 暗号化: rtpsize モード
        // パケットレイアウト: RTP_header(12) | ciphertext(opus_len) | auth_tag(16) | nonce_counter(4)
        // AAD (Additional Authenticated Data) = RTP ヘッダー
        // nonce_counter はリトルエンディアン 32bit, パケットごとに +1
        // ------------------------------------------------------
        const opus_usize: usize = @intCast(opus_len);
        var tag: [16]u8 = undefined;
        switch (enc_mode) {
            .xchacha20_poly1305_rtpsize => {
                // nonce: 4バイトカウンタ (LE) を 24 バイトにサイズ拡張
                var nonce24: [24]u8 = .{0} ** 24;
                std.mem.writeInt(u32, nonce24[0..4], nonce_ctr.*, .little);
                std.crypto.aead.chacha_poly.XChaCha20Poly1305.encrypt(
                    packet_buf[12..][0..opus_usize], // 暗号文
                    &tag, // 認証タグ
                    opus_data, // 平文 (Opus)
                    packet_buf[0..12], // AAD = RTP ヘッダー
                    nonce24,
                    secret_key,
                );
            },
            .aes256_gcm_rtpsize => {
                // AES-GCM の nonce は 12 バイト (4バイトカウンタ + 8バイトゼロ)
                var nonce12: [12]u8 = .{0} ** 12;
                std.mem.writeInt(u32, nonce12[0..4], nonce_ctr.*, .little);
                std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(
                    packet_buf[12..][0..opus_usize],
                    &tag,
                    opus_data,
                    packet_buf[0..12], // AAD = RTP ヘッダー
                    nonce12,
                    secret_key,
                );
            },
        }
        // タグと nonce_counter をパケット末尾に付加
        @memcpy(packet_buf[12 + opus_usize ..][0..16], &tag);
        std.mem.writeInt(u32, packet_buf[12 + opus_usize + 16 ..][0..4], nonce_ctr.*, .little);
        nonce_ctr.* +%= 1;

        // RTP パケットを UDP で送信
        const packet_len: usize = 12 + opus_usize + 16 + 4;
        _ = std.posix.sendto(
            udp_sock,
            packet_buf[0..packet_len],
            0,
            &server_addr.any,
            server_addr.getOsSockLen(),
        ) catch |err| {
            std.log.err("UDP 送信エラー: {}", .{err});
        };

        // シーケンス番号とタイムスタンプを更新
        rtp_sequence.* +%= 1;
        rtp_timestamp.* +%= @intCast(FRAME_SIZE);

        // 20ms 待機 (リアルタイム音声レート)
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
}
