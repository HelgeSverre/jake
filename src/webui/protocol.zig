// protocol.zig - JSON protocol encoding and client command parsing for Jake Web UI.

const std = @import("std");
const event_emitter = @import("../output/event_emitter.zig");

pub const ExecutionRequest = struct {
    task_name: []u8,
    positional_args: []const []const u8,
    dry_run: bool,

    pub fn deinit(self: *ExecutionRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.task_name);
        for (self.positional_args) |arg| {
            allocator.free(arg);
        }
        allocator.free(self.positional_args);
    }
};

pub const ConfirmResponse = struct {
    confirm_id: u64,
    approved: bool,
};

pub const ClientCommand = union(enum) {
    run: ExecutionRequest,
    confirm: ConfirmResponse,
    stop: void,
};

/// Append a string to an ArrayListUnmanaged with JSON escaping and UTF-8
/// sanitization (replaces invalid UTF-8 bytes with U+FFFD so binary command
/// output cannot cause browsers to close the WebSocket with code 1007).
pub fn appendJsonEscaped(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(u8), str: []const u8) !void {
    const replacement = "\xef\xbf\xbd"; // U+FFFD
    var i: usize = 0;
    while (i < str.len) {
        const c = str[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try list.appendSlice(allocator, "\\\""),
                '\\' => try list.appendSlice(allocator, "\\\\"),
                '\n' => try list.appendSlice(allocator, "\\n"),
                '\r' => try list.appendSlice(allocator, "\\r"),
                '\t' => try list.appendSlice(allocator, "\\t"),
                else => {
                    if (c < 0x20) {
                        try list.appendSlice(allocator, "\\u00");
                        const hex = "0123456789abcdef";
                        try list.append(allocator, hex[c >> 4]);
                        try list.append(allocator, hex[c & 0x0F]);
                    } else {
                        try list.append(allocator, c);
                    }
                },
            }
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
                try list.appendSlice(allocator, replacement);
                i += 1;
                continue;
            };
            if (i + seq_len <= str.len) {
                if (std.unicode.utf8Decode(str[i .. i + seq_len])) |_| {
                    try list.appendSlice(allocator, str[i .. i + seq_len]);
                    i += seq_len;
                    continue;
                } else |_| {}
            }
            try list.appendSlice(allocator, replacement);
            i += 1;
        }
    }
}

pub fn parseClientCommand(allocator: std.mem.Allocator, payload: []const u8) !ClientCommand {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidCommand;
    const root = parsed.value.object;

    const action_value = root.get("action") orelse return error.InvalidCommand;
    if (action_value != .string) return error.InvalidCommand;

    if (std.mem.eql(u8, action_value.string, "stop")) {
        return .{ .stop = {} };
    }
    if (std.mem.eql(u8, action_value.string, "confirm")) {
        const confirm_id_value = root.get("confirmId") orelse return error.InvalidCommand;
        const confirm_id: u64 = blk: switch (confirm_id_value) {
            .integer => |value| {
                if (value < 0) return error.InvalidCommand;
                break :blk @intCast(value);
            },
            else => return error.InvalidCommand,
        };
        const approved_value = root.get("approved") orelse return error.InvalidCommand;
        const approved = switch (approved_value) {
            .bool => |value| value,
            else => return error.InvalidCommand,
        };

        return .{ .confirm = .{
            .confirm_id = confirm_id,
            .approved = approved,
        } };
    }
    if (!std.mem.eql(u8, action_value.string, "run")) {
        return error.InvalidCommand;
    }

    const recipe_value = root.get("recipe") orelse return error.InvalidCommand;
    if (recipe_value != .string) return error.InvalidCommand;

    const dry_run = if (root.get("dryRun")) |dry_run_value|
        switch (dry_run_value) {
            .bool => |value| value,
            .null => false,
            else => return error.InvalidCommand,
        }
    else
        false;

    var positional_args: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (positional_args.items) |arg| {
            allocator.free(arg);
        }
        positional_args.deinit(allocator);
    }

    if (root.get("params")) |params_value| {
        switch (params_value) {
            .object => |params_object| {
                var iter = params_object.iterator();
                while (iter.next()) |entry| {
                    const value = switch (entry.value_ptr.*) {
                        .string => |string| string,
                        .null => continue,
                        else => return error.InvalidCommand,
                    };
                    try positional_args.append(allocator, try std.fmt.allocPrint(allocator, "{s}={s}", .{
                        entry.key_ptr.*,
                        value,
                    }));
                }
            },
            .null => {},
            else => return error.InvalidCommand,
        }
    }

    return .{
        .run = .{
            .task_name = try allocator.dupe(u8, recipe_value.string),
            .positional_args = try positional_args.toOwnedSlice(allocator),
            .dry_run = dry_run,
        },
    };
}

pub fn serializeEvent(allocator: std.mem.Allocator, event: event_emitter.Event) ![]u8 {
    var json: std.ArrayListUnmanaged(u8) = .empty;
    errdefer json.deinit(allocator);

    switch (event) {
        .task_start => |e| {
            try json.appendSlice(allocator, "{\"type\":\"task_start\",\"name\":\"");
            try appendJsonEscaped(allocator, &json, e.name);
            try json.appendSlice(allocator, "\",\"deps\":[");
            for (e.deps, 0..) |dep, i| {
                if (i > 0) try json.append(allocator, ',');
                try json.append(allocator, '"');
                try appendJsonEscaped(allocator, &json, dep);
                try json.append(allocator, '"');
            }
            try json.appendSlice(allocator, "]}");
        },
        .command_start => |e| {
            try json.appendSlice(allocator, "{\"type\":\"command\",\"task\":\"");
            try appendJsonEscaped(allocator, &json, e.task);
            try json.appendSlice(allocator, "\",\"cmd\":\"");
            try appendJsonEscaped(allocator, &json, e.command);
            try json.appendSlice(allocator, "\"}");
        },
        .command_output => |e| {
            try json.appendSlice(allocator, "{\"type\":\"output\",\"task\":\"");
            try appendJsonEscaped(allocator, &json, e.task);
            try json.appendSlice(allocator, "\",\"line\":\"");
            try appendJsonEscaped(allocator, &json, e.line);
            try json.appendSlice(allocator, "\",\"stderr\":");
            try json.appendSlice(allocator, if (e.is_stderr) "true}" else "false}");
        },
        .task_complete => |e| {
            try json.appendSlice(allocator, "{\"type\":\"task_complete\",\"name\":\"");
            try appendJsonEscaped(allocator, &json, e.name);
            try json.appendSlice(allocator, "\",\"success\":");
            try json.appendSlice(allocator, if (e.success) "true" else "false");
            try json.appendSlice(allocator, ",\"duration_ms\":");
            var buf: [32]u8 = undefined;
            const duration_str = std.fmt.bufPrint(&buf, "{d}", .{e.duration_ms}) catch "0";
            try json.appendSlice(allocator, duration_str);
            try json.append(allocator, '}');
        },
        .execution_summary => |e| {
            try json.appendSlice(allocator, "{\"type\":\"summary\",\"tasks_run\":");
            var buf: [32]u8 = undefined;
            const tasks_run_str = std.fmt.bufPrint(&buf, "{d}", .{e.tasks_run}) catch "0";
            try json.appendSlice(allocator, tasks_run_str);
            try json.appendSlice(allocator, ",\"tasks_failed\":");
            const tasks_failed_str = std.fmt.bufPrint(&buf, "{d}", .{e.tasks_failed}) catch "0";
            try json.appendSlice(allocator, tasks_failed_str);
            try json.appendSlice(allocator, ",\"total_ms\":");
            const total_ms_str = std.fmt.bufPrint(&buf, "{d}", .{e.total_ms}) catch "0";
            try json.appendSlice(allocator, total_ms_str);
            try json.append(allocator, '}');
        },
    }

    return json.toOwnedSlice(allocator);
}
