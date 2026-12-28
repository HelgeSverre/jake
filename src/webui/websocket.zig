// websocket.zig - RFC 6455 WebSocket framing, handshake helpers, and client I/O.

const std = @import("std");

/// WebSocket magic GUID for handshake (RFC 6455).
pub const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const WebSocketOpcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

pub const WebSocketFrame = struct {
    fin: bool = true,
    opcode: WebSocketOpcode,
    payload: []u8,
};

pub fn computeAcceptKey(key: []const u8, out: *[28]u8) []const u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update(WS_GUID);
    var hash: [20]u8 = undefined;
    hasher.final(&hash);
    return std.base64.standard.Encoder.encode(out, &hash);
}

pub fn findHeader(request: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, request, "\r\n");
    _ = lines.next(); // Skip request line

    while (lines.next()) |line| {
        if (line.len == 0) break; // End of headers

        if (std.mem.indexOfScalar(u8, line, ':')) |colon_pos| {
            const header_name = line[0..colon_pos];
            if (std.ascii.eqlIgnoreCase(header_name, name)) {
                var value = line[colon_pos + 1 ..];
                while (value.len > 0 and value[0] == ' ') {
                    value = value[1..];
                }
                return value;
            }
        }
    }
    return null;
}

pub fn isWebSocketUpgrade(request: []const u8) bool {
    const upgrade = findHeader(request, "Upgrade") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade, " \t"), "websocket");
}

pub fn readExact(reader: anytype, buf: []u8) !void {
    if (@TypeOf(reader) == std.net.Stream) {
        // Use Zig 0.15's Stream.Reader (WSARecv + OVERLAPPED on Windows,
        // streaming readv on POSIX); deprecated Stream.read calls ReadFile on
        // Windows sockets which fails with error.Unexpected.
        var stream_reader = reader.reader(&.{});
        stream_reader.interface().readSliceAll(buf) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return stream_reader.getError() orelse error.EndOfStream,
        };
        return;
    }
    var offset: usize = 0;
    while (offset < buf.len) {
        const n = try reader.read(buf[offset..]);
        if (n == 0) return error.EndOfStream;
        offset += n;
    }
}

/// WebSocket client connection.
pub const WebSocketClient = struct {
    stream: std.net.Stream,
    allocator: std.mem.Allocator,

    write_mutex: std.Thread.Mutex = .{},
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Shutdown unblocks I/O without recycling the descriptor while the reader
    /// still owns it. Only deinit closes it, after all users are excluded.
    pub fn shutdown(self: *WebSocketClient) void {
        if (!self.stopped.swap(true, .acq_rel)) std.posix.shutdown(self.stream.handle, .both) catch {};
    }

    pub fn deinit(self: *WebSocketClient) void {
        self.stream.close();
    }

    /// Read a WebSocket frame from a client (RFC 6455 section 5.1 requires masking).
    pub fn readClientFrame(self: *WebSocketClient) !WebSocketFrame {
        return self.readFrameInternal(true);
    }

    /// Read a WebSocket frame without requiring masking (used for server-sent frames in tests).
    pub fn readFrame(self: *WebSocketClient) !WebSocketFrame {
        return self.readFrameInternal(false);
    }

    fn readFrameInternal(self: *WebSocketClient, require_mask: bool) !WebSocketFrame {
        var header: [2]u8 = undefined;
        try readExact(self.stream, &header);

        const fin = (header[0] & 0x80) != 0;
        const opcode: WebSocketOpcode = @enumFromInt(header[0] & 0x0F);
        const masked = (header[1] & 0x80) != 0;
        if (require_mask and !masked) return error.UnmaskedClientFrame;
        var payload_len: u64 = header[1] & 0x7F;

        if (payload_len == 126) {
            var ext: [2]u8 = undefined;
            try readExact(self.stream, &ext);
            payload_len = std.mem.readInt(u16, &ext, .big);
        } else if (payload_len == 127) {
            var ext: [8]u8 = undefined;
            try readExact(self.stream, &ext);
            payload_len = std.mem.readInt(u64, &ext, .big);
        }

        var mask: [4]u8 = .{ 0, 0, 0, 0 };
        if (masked) {
            try readExact(self.stream, &mask);
        }

        const MAX_PAYLOAD_SIZE: u64 = 16 * 1024 * 1024; // 16 MB
        var payload: []u8 = &.{};
        if (payload_len > 0) {
            if (payload_len > MAX_PAYLOAD_SIZE) return error.PayloadTooLarge;
            payload = try self.allocator.alloc(u8, @intCast(payload_len));
            errdefer self.allocator.free(payload);
            readExact(self.stream, payload) catch return error.EndOfStream;

            if (masked) {
                for (payload, 0..) |*byte, i| {
                    byte.* ^= mask[i % 4];
                }
            }
        }

        return WebSocketFrame{
            .fin = fin,
            .opcode = opcode,
            .payload = payload,
        };
    }

    pub fn sendText(self: *WebSocketClient, text: []const u8) !void {
        try self.writeFrame(.text, text);
    }

    pub fn sendPong(self: *WebSocketClient, payload: []const u8) !void {
        try self.writeFrame(.pong, payload);
    }

    fn writeFrame(self: *WebSocketClient, opcode: WebSocketOpcode, payload: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.stopped.load(.acquire)) return error.EndOfStream;
        errdefer self.shutdown();

        // Server frames are not masked.
        var header: [10]u8 = undefined;
        var header_len: usize = 2;

        header[0] = 0x80 | @as(u8, @intFromEnum(opcode)); // FIN + opcode

        if (payload.len < 126) {
            header[1] = @intCast(payload.len);
        } else if (payload.len < 65536) {
            header[1] = 126;
            std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header[1] = 127;
            std.mem.writeInt(u64, header[2..10], payload.len, .big);
            header_len = 10;
        }

        try self.stream.writeAll(header[0..header_len]);
        if (payload.len > 0) {
            try self.stream.writeAll(payload);
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "computeAcceptKey matches RFC 6455 test vector" {
    var accept_buf: [28]u8 = undefined;
    const accept = computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept_buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", accept);
}
