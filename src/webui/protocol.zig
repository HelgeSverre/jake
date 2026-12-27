// protocol.zig - JSON protocol encoding and client command parsing for Jake Web UI.

const std = @import("std");
const event_emitter = @import("../output/event_emitter.zig");
const parser = @import("../frontend/parser.zig");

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

/// Wrapper around raw bytes that always serializes as a valid UTF-8 JSON string,
/// replacing invalid UTF-8 bytes with U+FFFD (instead of `std.json`'s default
/// fallback of encoding non-UTF-8 `[]const u8` slices as integer arrays).
/// This guarantees WebSocket text frames remain valid UTF-8 per RFC 6455.
pub const LossyUtf8 = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: LossyUtf8, jw: *std.json.Stringify) !void {
        if (std.unicode.utf8ValidateSlice(self.bytes)) {
            try jw.write(self.bytes);
            return;
        }
        try jw.beginWriteRaw();
        try jw.writer.writeByte('"');
        try writeSanitizedJsonChars(self.bytes, jw.options, jw.writer);
        try jw.writer.writeByte('"');
        jw.endWriteRaw();
    }
};

pub const LossyUtf8Slice = struct {
    items: []const []const u8,

    pub fn jsonStringify(self: LossyUtf8Slice, jw: *std.json.Stringify) !void {
        try jw.beginArray();
        for (self.items) |item| {
            try jw.write(lossy(item));
        }
        try jw.endArray();
    }
};

fn lossy(bytes: []const u8) LossyUtf8 {
    return .{ .bytes = bytes };
}

fn lossyOpt(bytes: ?[]const u8) ?LossyUtf8 {
    return if (bytes) |b| .{ .bytes = b } else null;
}

fn writeSanitizedJsonChars(bytes: []const u8, options: std.json.Stringify.Options, writer: *std.io.Writer) !void {
    const replacement = "\xef\xbf\xbd"; // U+FFFD
    var valid_start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c < 0x80) {
            i += 1;
            continue;
        }
        if (std.unicode.utf8ByteSequenceLength(c)) |seq_len| {
            if (i + seq_len <= bytes.len) {
                if (std.unicode.utf8Decode(bytes[i .. i + seq_len])) |_| {
                    i += seq_len;
                    continue;
                } else |_| {}
            }
        } else |_| {}

        if (valid_start < i) {
            try std.json.Stringify.encodeJsonStringChars(bytes[valid_start..i], options, writer);
        }
        try std.json.Stringify.encodeJsonStringChars(replacement, options, writer);
        i += 1;
        valid_start = i;
    }
    if (valid_start < bytes.len) {
        try std.json.Stringify.encodeJsonStringChars(bytes[valid_start..], options, writer);
    }
}

const EmptyObject = struct {};

pub fn comptimeJson(comptime v: anytype) []const u8 {
    return comptime blk: {
        var buf: [256]u8 = undefined;
        var out: std.io.Writer = .fixed(&buf);
        std.json.Stringify.value(v, .{}, &out) catch @compileError("comptimeJson buffer too small");
        const result: [out.end]u8 = buf[0..out.end].*;
        break :blk &result;
    };
}

pub const empty_init_json = comptimeJson(.{
    .type = "init",
    .recipes = &[_]EmptyObject{},
    .variables = EmptyObject{},
});

pub const status_ok_json = comptimeJson(.{
    .status = "ok",
});

const ParamJson = struct {
    name: LossyUtf8,
    default: ?LossyUtf8,
};

const ParamsJson = struct {
    items: []const parser.Recipe.Param,

    pub fn jsonStringify(self: ParamsJson, jw: *std.json.Stringify) !void {
        try jw.beginArray();
        for (self.items) |param| {
            try jw.write(ParamJson{
                .name = lossy(param.name),
                .default = lossyOpt(param.default),
            });
        }
        try jw.endArray();
    }
};

const CommandsJson = struct {
    items: []const parser.Recipe.Command,

    pub fn jsonStringify(self: CommandsJson, jw: *std.json.Stringify) !void {
        try jw.beginArray();
        for (self.items) |cmd| {
            try jw.write(lossy(cmd.line));
        }
        try jw.endArray();
    }
};

const RecipesJson = struct {
    items: []const parser.Recipe,

    pub fn jsonStringify(self: RecipesJson, jw: *std.json.Stringify) !void {
        try jw.beginArray();
        for (self.items) |recipe| {
            // Skip private recipes (same as --list behavior)
            if (recipe.isPrivate()) continue;

            const external: ?[]const u8 = if (recipe.origin) |origin|
                if (origin.external_kind) |kind| switch (kind) {
                    .makefile => "Makefile",
                    .justfile => "Justfile",
                } else null
            else
                null;

            try jw.write(.{
                .name = lossy(recipe.name),
                .desc = lossyOpt(recipe.description orelse recipe.doc_comment),
                .group = lossyOpt(recipe.group),
                .default = if (recipe.is_default) @as(?bool, true) else null,
                .deps = if (recipe.dependencies.len > 0) @as(?LossyUtf8Slice, .{ .items = recipe.dependencies }) else null,
                .params = if (recipe.params.len > 0) @as(?ParamsJson, .{ .items = recipe.params }) else null,
                .cmd = if (recipe.commands.len > 0) @as(?CommandsJson, .{ .items = recipe.commands }) else null,
                .external = external,
            });
        }
        try jw.endArray();
    }
};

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

pub fn serializeInit(allocator: std.mem.Allocator, recipes: []const parser.Recipe) ![]u8 {
    // Keep the `variables` key as an empty object for schema compatibility
    // without exposing potentially sensitive Jakefile variables over /ws.
    return std.json.Stringify.valueAlloc(allocator, .{
        .type = "init",
        .recipes = RecipesJson{ .items = recipes },
        .variables = EmptyObject{},
    }, .{ .emit_null_optional_fields = false });
}

pub fn serializeEvent(allocator: std.mem.Allocator, event: event_emitter.Event) ![]u8 {
    return switch (event) {
        .task_start => |e| std.json.Stringify.valueAlloc(allocator, .{
            .type = "task_start",
            .name = lossy(e.name),
            .deps = LossyUtf8Slice{ .items = e.deps },
        }, .{}),
        .command_start => |e| std.json.Stringify.valueAlloc(allocator, .{
            .type = "command",
            .task = lossy(e.task),
            .cmd = lossy(e.command),
        }, .{}),
        .command_output => |e| std.json.Stringify.valueAlloc(allocator, .{
            .type = "output",
            .task = lossy(e.task),
            .line = lossy(e.line),
            .stderr = e.is_stderr,
        }, .{}),
        .task_complete => |e| std.json.Stringify.valueAlloc(allocator, .{
            .type = "task_complete",
            .name = lossy(e.name),
            .success = e.success,
            .duration_ms = e.duration_ms,
        }, .{}),
        .execution_summary => |e| std.json.Stringify.valueAlloc(allocator, .{
            .type = "summary",
            .tasks_run = e.tasks_run,
            .tasks_failed = e.tasks_failed,
            .total_ms = e.total_ms,
        }, .{}),
    };
}

pub fn serializeConfirm(allocator: std.mem.Allocator, confirm_id: u64, task_name: []const u8, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .type = "confirm",
        .confirmId = confirm_id,
        .task = lossy(task_name),
        .message = lossy(message),
    }, .{});
}

pub fn serializeSummary(
    allocator: std.mem.Allocator,
    recipe: ?[]const u8,
    tasks_run: usize,
    tasks_failed: usize,
    total_ms: u64,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .type = "summary",
        .recipe = lossyOpt(recipe),
        .tasks_run = tasks_run,
        .tasks_failed = tasks_failed,
        .total_ms = total_ms,
    }, .{});
}

pub fn serializeRunState(
    allocator: std.mem.Allocator,
    recipe: ?[]const u8,
    started_ms: i64,
    active_tasks: []const []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .type = "run_state",
        .running = recipe != null,
        .recipe = lossyOpt(recipe),
        .started_ms = started_ms,
        .active_tasks = LossyUtf8Slice{ .items = active_tasks },
    }, .{});
}

test "comptimeJson builds static JSON payloads at compile time" {
    try std.testing.expectEqualStrings(
        \\{"type":"init","recipes":[],"variables":{}}
    , empty_init_json);
    try std.testing.expectEqualStrings(
        \\{"status":"ok"}
    , status_ok_json);
    try std.testing.expectEqualStrings(
        \\{"type":"error","message":"No Jakefile loaded"}
    , comptimeJson(.{ .type = "error", .message = "No Jakefile loaded" }));
}

test "LossyUtf8 sanitizes invalid UTF-8 bytes and escapes JSON characters" {
    const allocator = std.testing.allocator;
    const raw = "ok \"hi\"\n\xff\xfe café\x01";
    const json = try std.json.Stringify.valueAlloc(allocator, lossy(raw), .{});
    defer allocator.free(json);

    try std.testing.expect(std.unicode.utf8ValidateSlice(json));
    try std.testing.expectEqualStrings("\"ok \\\"hi\\\"\\n\xef\xbf\xbd\xef\xbf\xbd café\\u0001\"", json);
}

test "serializeConfirm produces valid JSON with escaped fields" {
    const allocator = std.testing.allocator;
    const json = try serializeConfirm(allocator, 42, "deploy", "Push \"prod\"?\nReally?");
    defer allocator.free(json);

    try std.testing.expectEqualStrings(
        "{\"type\":\"confirm\",\"confirmId\":42,\"task\":\"deploy\",\"message\":\"Push \\\"prod\\\"?\\nReally?\"}",
        json,
    );
}

test "serializeEvent sanitizes binary output lines into valid UTF-8 JSON" {
    const allocator = std.testing.allocator;
    const json = try serializeEvent(allocator, .{ .command_output = .{
        .task = "build",
        .line = "bad \xff byte",
        .is_stderr = true,
    } });
    defer allocator.free(json);

    try std.testing.expect(std.unicode.utf8ValidateSlice(json));
    try std.testing.expectEqualStrings(
        "{\"type\":\"output\",\"task\":\"build\",\"line\":\"bad \xef\xbf\xbd byte\",\"stderr\":true}",
        json,
    );
}

test "serializeInit omits null optional fields and skips private recipes" {
    const allocator = std.testing.allocator;
    const params = [_]parser.Recipe.Param{
        .{ .name = "env", .default = "prod" },
        .{ .name = "tag", .default = null },
    };
    const cmds = [_]parser.Recipe.Command{
        .{ .line = "echo \"hello\"", .directive = null },
    };
    const recipes = [_]parser.Recipe{
        .{
            .name = "build",
            .kind = .task,
            .dependencies = &.{"lint"},
            .file_deps = &.{},
            .output = null,
            .params = &params,
            .commands = &cmds,
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = true,
            .aliases = &.{},
            .group = "dev",
            .description = "Build app",
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
        .{
            .name = "_secret",
            .kind = .task,
            .dependencies = &.{},
            .file_deps = &.{},
            .output = null,
            .params = &.{},
            .commands = &.{},
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = false,
            .aliases = &.{},
            .group = null,
            .description = null,
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
    };

    const json = try serializeInit(allocator, &recipes);
    defer allocator.free(json);

    try std.testing.expectEqualStrings(
        "{\"type\":\"init\",\"recipes\":[{\"name\":\"build\",\"desc\":\"Build app\",\"group\":\"dev\",\"default\":true,\"deps\":[\"lint\"],\"params\":[{\"name\":\"env\",\"default\":\"prod\"},{\"name\":\"tag\"}],\"cmd\":[\"echo \\\"hello\\\"\"]}],\"variables\":{}}",
        json,
    );
}
