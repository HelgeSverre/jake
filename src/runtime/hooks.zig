//! Pre/post hook and on_error hook execution.
//!
//! Hooks provide a way to run commands before and after recipe execution.
// There are two types of hooks:
// 1. Global hooks - run before/after any recipe execution
// 2. Recipe-specific hooks - run only for a specific recipe

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("../compat.zig");
const signals = @import("signals.zig");
const env_mod = @import("env.zig");
const color_mod = @import("../output/color.zig");
const system = @import("../util/system.zig");

/// Represents a single hook (pre, post, or on_error execution)
pub const Hook = struct {
    /// The command to execute
    command: []const u8,
    /// Whether this is a pre, post, or on_error hook
    kind: Kind,
    /// Optional: Only run for specific recipe (null = global)
    recipe_name: ?[]const u8,
    /// 1-based source line for formatter comment anchoring. 0 when synthesized.
    line: usize = 0,

    pub const Kind = enum {
        pre,
        post,
        on_error, // Runs only when a recipe fails
    };
};

/// Context passed to hooks during execution
pub const HookContext = struct {
    /// Name of the recipe being executed
    recipe_name: []const u8,
    /// Whether the recipe succeeded (only valid for post hooks)
    success: bool,
    /// Error message if the recipe failed (only valid for post hooks)
    error_message: ?[]const u8,
    /// Variables available for substitution
    variables: *const std.StringHashMap([]const u8),

    /// Run permission shared with the recipe owner; false means cancelled.
    cancellation_flag: ?*std.atomic.Value(bool) = null,
    /// Optional working directory for hook commands (honors @rooted / @cd).
    cwd: ?[]const u8 = null,
    /// Optional Jake environment so hooks receive @dotenv and @export variables.
    env: ?*const env_mod.Environment = null,
    /// Optional output streaming callback (e.g. Web UI).
    output_callback: ?*const fn (ctx: *anyopaque, line: []const u8, is_stderr: bool) void = null,
    output_callback_ctx: ?*anyopaque = null,

    /// Get a variable value by name
    pub fn getVariable(self: *const HookContext, name: []const u8) ?[]const u8 {
        return self.variables.get(name);
    }
};

/// Runs hooks with proper error handling and context
pub const HookRunner = struct {
    allocator: std.mem.Allocator,
    global_pre_hooks: std.ArrayListUnmanaged(Hook),
    global_post_hooks: std.ArrayListUnmanaged(Hook),
    global_on_error_hooks: std.ArrayListUnmanaged(Hook),
    dry_run: bool,
    verbose: bool,
    color: color_mod.Color,
    theme: color_mod.Theme,

    pub fn init(allocator: std.mem.Allocator) HookRunner {
        return .{
            .allocator = allocator,
            .global_pre_hooks = .empty,
            .global_post_hooks = .empty,
            .global_on_error_hooks = .empty,
            .dry_run = false,
            .verbose = false,
            .color = color_mod.init(),
            .theme = color_mod.Theme.init(),
        };
    }

    pub fn deinit(self: *HookRunner) void {
        self.global_pre_hooks.deinit(self.allocator);
        self.global_post_hooks.deinit(self.allocator);
        self.global_on_error_hooks.deinit(self.allocator);
    }

    /// Add a global hook
    pub fn addGlobalHook(self: *HookRunner, hook: Hook) !void {
        switch (hook.kind) {
            .pre => try self.global_pre_hooks.append(self.allocator, hook),
            .post => try self.global_post_hooks.append(self.allocator, hook),
            .on_error => try self.global_on_error_hooks.append(self.allocator, hook),
        }
    }

    /// Check if a hook should run for the given recipe
    fn shouldRunHook(hook: Hook, recipe_name: []const u8) bool {
        if (hook.recipe_name) |target_recipe| {
            // Targeted hook: only run if recipe name matches
            return std.mem.eql(u8, target_recipe, recipe_name);
        }
        // Global hook: always run
        return true;
    }

    /// Run all pre-hooks for a recipe
    /// Order: 1. Global @pre, 2. Targeted @before, 3. Recipe @pre
    pub fn runPreHooks(
        self: *HookRunner,
        recipe_pre_hooks: []const Hook,
        context: *const HookContext,
    ) HookError!void {
        // 1. Run truly global pre-hooks first (no recipe_name specified)
        for (self.global_pre_hooks.items) |hook| {
            if (hook.recipe_name == null) {
                try self.executeHook(hook, context);
            }
        }

        // 2. Run targeted @before hooks (recipe_name matches current recipe)
        for (self.global_pre_hooks.items) |hook| {
            if (hook.recipe_name) |target| {
                if (std.mem.eql(u8, target, context.recipe_name)) {
                    try self.executeHook(hook, context);
                }
            }
        }

        // 3. Run recipe-specific pre-hooks (inside recipe body)
        for (recipe_pre_hooks) |hook| {
            try self.executeHook(hook, context);
        }
    }

    /// Run all post-hooks for a recipe (runs even on failure for cleanup)
    /// Order: 1. Recipe @post, 2. Targeted @after, 3. Global @post
    pub fn runPostHooks(
        self: *HookRunner,
        recipe_post_hooks: []const Hook,
        context: *const HookContext,
    ) HookError!void {
        var first_error: ?HookError = null;

        // 1. Run recipe-specific post-hooks first (inside recipe body)
        for (recipe_post_hooks) |hook| {
            self.executeHook(hook, context) catch |err| {
                if (first_error == null) first_error = err;
            };
        }

        // 2. Run targeted @after hooks (recipe_name matches current recipe)
        for (self.global_post_hooks.items) |hook| {
            if (hook.recipe_name) |target| {
                if (std.mem.eql(u8, target, context.recipe_name)) {
                    self.executeHook(hook, context) catch |err| {
                        if (first_error == null) first_error = err;
                    };
                }
            }
        }

        // 3. Run truly global post-hooks last (no recipe_name specified)
        for (self.global_post_hooks.items) |hook| {
            if (hook.recipe_name == null) {
                self.executeHook(hook, context) catch |err| {
                    if (first_error == null) first_error = err;
                };
            }
        }

        // Return the first error if any occurred
        if (first_error) |err| return err;
    }

    /// Run on_error hooks for a recipe (only runs when recipe fails).
    /// Combines global @on_error hooks with the recipe's own body-level hooks.
    pub fn runOnErrorHooks(
        self: *HookRunner,
        recipe_hooks: []const Hook,
        context: *const HookContext,
    ) void {
        // Only run if the recipe failed
        if (context.success) return;

        // Global @on_error hooks fire for every recipe.
        for (self.global_on_error_hooks.items) |hook| {
            if (shouldRunHook(hook, context.recipe_name)) {
                self.executeHook(hook, context) catch {};
            }
        }

        // Recipe-local @on_error hooks fire only for this recipe.
        for (recipe_hooks) |hook| {
            self.executeHook(hook, context) catch {};
        }
    }

    /// Execute a single hook command
    fn executeHook(self: *HookRunner, hook: Hook, context: *const HookContext) HookError!void {
        if (context.cancellation_flag) |flag| {
            if (!flag.load(.acquire)) return HookError.Cancelled;
        }
        const expanded_cmd = self.expandHookVariables(hook.command, context) catch hook.command;
        // Track if we allocated memory (expanded_cmd ptr differs from original)
        const needs_free = expanded_cmd.ptr != hook.command.ptr;
        defer if (needs_free) self.allocator.free(expanded_cmd);

        if (self.dry_run) {
            self.printHook("[dry-run @{s}] {s}\n", .{ @tagName(hook.kind), expanded_cmd });
            return;
        }

        if (self.verbose) {
            // v4: verbose hook execution with jake: prefix in muted
            self.printHook("   {s}jake: running @{s} hook: {s}{s}\n", .{ self.color.muted(), @tagName(hook.kind), expanded_cmd, self.color.reset() });
        }

        // Execute via the platform-default shell so @pre/@post/@on_error work on Windows too.
        const inv = system.defaultShellInvocation();
        var child = std.process.Child.init(
            &[_][]const u8{ inv.shell, inv.flag, expanded_cmd },
            self.allocator,
        );
        if (context.cwd) |cwd| {
            child.cwd = cwd;
        }

        var owned_env_map: ?std.process.EnvMap = null;
        defer if (owned_env_map) |*map| map.deinit();
        if (context.env) |env| {
            owned_env_map = env.buildEnvMap(self.allocator) catch return HookError.OutOfMemory;
            child.env_map = &owned_env_map.?;
        }

        const capture_output = context.output_callback != null and context.output_callback_ctx != null;
        if (capture_output) {
            child.stderr_behavior = .Pipe;
            child.stdout_behavior = .Pipe;
        } else {
            child.stderr_behavior = .Inherit;
            child.stdout_behavior = .Inherit;
        }

        if (context.cancellation_flag != null and builtin.os.tag != .windows and builtin.os.tag != .wasi) {
            child.pgid = 0;
        }

        _ = child.spawn() catch |err| {
            self.printHook("{s}hook spawn failed: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            return HookError.SpawnFailed;
        };

        var signal_slot = signals.track(if (builtin.os.tag == .windows) 0 else @intCast(child.id));
        // Released right after the reap below; this only covers the error path.
        defer signals.untrack(&signal_slot);

        var stdout_thread: ?std.Thread = null;
        var stderr_thread: ?std.Thread = null;
        defer {
            if (stdout_thread) |t| t.join();
            if (stderr_thread) |t| t.join();
        }
        if (capture_output) {
            const DrainCtx = struct {
                allocator: std.mem.Allocator,
                reader: std.fs.File,
                is_stderr: bool,
                cb: *const fn (ctx: *anyopaque, line: []const u8, is_stderr: bool) void,
                cb_ctx: *anyopaque,

                fn run(d: @This()) void {
                    var buf: [4096]u8 = undefined;
                    var partial: std.ArrayListUnmanaged(u8) = .empty;
                    defer partial.deinit(d.allocator);

                    while (true) {
                        const n = d.reader.read(&buf) catch break;
                        if (n == 0) break;
                        var start: usize = 0;
                        for (buf[0..n], 0..) |c, idx| {
                            if (c == '\n') {
                                if (partial.items.len > 0) {
                                    partial.appendSlice(d.allocator, buf[start..idx]) catch {};
                                    var line = partial.items;
                                    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                                    d.cb(d.cb_ctx, line, d.is_stderr);
                                    partial.clearRetainingCapacity();
                                } else {
                                    var line = buf[start..idx];
                                    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                                    d.cb(d.cb_ctx, line, d.is_stderr);
                                }
                                start = idx + 1;
                            }
                        }
                        if (start < n) partial.appendSlice(d.allocator, buf[start..n]) catch {};
                    }
                    if (partial.items.len > 0) {
                        var line = partial.items;
                        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                        d.cb(d.cb_ctx, line, d.is_stderr);
                    }
                }
            };
            if (child.stdout) |out| {
                stdout_thread = std.Thread.spawn(.{}, DrainCtx.run, .{DrainCtx{
                    .allocator = self.allocator,
                    .reader = out,
                    .is_stderr = false,
                    .cb = context.output_callback.?,
                    .cb_ctx = context.output_callback_ctx.?,
                }}) catch null;
            }
            if (child.stderr) |err_pipe| {
                stderr_thread = std.Thread.spawn(.{}, DrainCtx.run, .{DrainCtx{
                    .allocator = self.allocator,
                    .reader = err_pipe,
                    .is_stderr = true,
                    .cb = context.output_callback.?,
                    .cb_ctx = context.output_callback_ctx.?,
                }}) catch null;
            }
        }

        const result = signals.waitForChild(&child, &signal_slot, context.cancellation_flag) catch |err| {
            self.printHook("{s}hook wait failed: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            return HookError.WaitFailed;
        };
        // The pid is recycleable the moment it is reaped - stop signalling it.
        signals.untrack(&signal_slot);

        if (context.cancellation_flag) |flag| {
            if (!flag.load(.acquire)) return HookError.Cancelled;
        }

        switch (result) {
            .Exited => |code| {
                if (code != 0) {
                    self.printHook("{s}@{s} hook exited with code {d}\n", .{ self.color.errPrefix(), @tagName(hook.kind), code });
                    return HookError.HookFailed;
                }
            },
            .Signal => |sig| {
                self.printHook("{s}@{s} hook killed by signal {d}\n", .{ self.color.errPrefix(), @tagName(hook.kind), sig });
                return HookError.HookFailed;
            },
            .Stopped => |sig| {
                self.printHook("{s}@{s} hook stopped by signal {d}\n", .{ self.color.errPrefix(), @tagName(hook.kind), sig });
                return HookError.HookFailed;
            },
            .Unknown => |code| {
                self.printHook("{s}@{s} hook terminated with unknown status {d}\n", .{ self.color.errPrefix(), @tagName(hook.kind), code });
                return HookError.HookFailed;
            },
        }
    }

    /// Expand variables in hook command
    /// Supports: {{name}}, {{status}}, {{error}}, and user-defined variables
    fn expandHookVariables(
        self: *HookRunner,
        command: []const u8,
        context: *const HookContext,
    ) ![]const u8 {
        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < command.len) {
            // Escaped literal `\{{` -> `{{`
            if (command[i] == '\\' and i + 2 < command.len and command[i + 1] == '{' and command[i + 2] == '{') {
                try result.appendSlice(self.allocator, "{{");
                i += 3;
                continue;
            }
            // Check for {{var}} pattern
            if (i + 1 < command.len and command[i] == '{' and command[i + 1] == '{') {
                const start = i + 2;
                var end = start;
                while (end + 1 < command.len and !(command[end] == '}' and command[end + 1] == '}')) {
                    end += 1;
                }
                if (end + 1 < command.len) {
                    const var_name = command[start..end];

                    // Check for built-in hook variables
                    const value = if (std.mem.eql(u8, var_name, "name"))
                        context.recipe_name
                    else if (std.mem.eql(u8, var_name, "status"))
                        if (context.success) "success" else "failed"
                    else if (std.mem.eql(u8, var_name, "error"))
                        context.error_message orelse ""
                    else
                        context.getVariable(var_name);

                    if (value) |v| {
                        try result.appendSlice(self.allocator, v);
                    } else {
                        // Keep original if not found
                        try result.appendSlice(self.allocator, command[i .. end + 2]);
                    }
                    i = end + 2;
                    continue;
                }
            }
            try result.append(self.allocator, command[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn printHook(self: *HookRunner, comptime fmt: []const u8, args: anytype) void {
        _ = self;
        var buf: [1024]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        compat.getStdErr().writeAll(msg) catch {};
    }
};

pub const HookError = error{
    Cancelled,
    SpawnFailed,
    WaitFailed,
    HookFailed,
    OutOfMemory,
};

test "hook context basic" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("version", "1.0.0");

    const context = HookContext{
        .recipe_name = "build",
        .success = true,
        .error_message = null,
        .variables = &variables,
    };

    try std.testing.expectEqualStrings("build", context.recipe_name);
    try std.testing.expectEqual(true, context.success);
    try std.testing.expectEqualStrings("1.0.0", context.getVariable("version").?);
}

test "hook runner init" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    try runner.addGlobalHook(.{
        .command = "echo 'pre'",
        .kind = .pre,
        .recipe_name = null,
    });

    try std.testing.expectEqual(@as(usize, 1), runner.global_pre_hooks.items.len);
    try std.testing.expectEqual(@as(usize, 0), runner.global_post_hooks.items.len);
}

test "hook variable expansion" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("version", "2.0");

    const context = HookContext{
        .recipe_name = "deploy",
        .success = true,
        .error_message = null,
        .variables = &variables,
    };

    const expanded = try runner.expandHookVariables("Building {{name}} v{{version}}", &context);
    defer std.testing.allocator.free(expanded);

    try std.testing.expectEqualStrings("Building deploy v2.0", expanded);
}

test "hook runner adds on_error hooks" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    try runner.addGlobalHook(.{
        .command = "echo 'error'",
        .kind = .on_error,
        .recipe_name = null,
    });

    try std.testing.expectEqual(@as(usize, 0), runner.global_pre_hooks.items.len);
    try std.testing.expectEqual(@as(usize, 0), runner.global_post_hooks.items.len);
    try std.testing.expectEqual(@as(usize, 1), runner.global_on_error_hooks.items.len);
}

test "shouldRunHook returns true for global hook" {
    const hook = Hook{
        .command = "echo test",
        .kind = .pre,
        .recipe_name = null, // Global hook
    };

    try std.testing.expect(HookRunner.shouldRunHook(hook, "build"));
    try std.testing.expect(HookRunner.shouldRunHook(hook, "test"));
    try std.testing.expect(HookRunner.shouldRunHook(hook, "deploy"));
}

test "shouldRunHook returns true only for targeted recipe" {
    const hook = Hook{
        .command = "echo test",
        .kind = .pre,
        .recipe_name = "build", // Targeted hook
    };

    try std.testing.expect(HookRunner.shouldRunHook(hook, "build"));
    try std.testing.expect(!HookRunner.shouldRunHook(hook, "test"));
    try std.testing.expect(!HookRunner.shouldRunHook(hook, "deploy"));
}

test "on_error hook kind exists" {
    const hook = Hook{
        .command = "echo error",
        .kind = .on_error,
        .recipe_name = null,
    };

    try std.testing.expectEqual(Hook.Kind.on_error, hook.kind);
}

test "hook context with error message" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const context = HookContext{
        .recipe_name = "build",
        .success = false,
        .error_message = "CommandFailed",
        .variables = &variables,
    };

    try std.testing.expect(!context.success);
    try std.testing.expectEqualStrings("CommandFailed", context.error_message.?);
}

test "hook runner handles empty hook list" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const context = HookContext{
        .recipe_name = "build",
        .success = true,
        .error_message = null,
        .variables = &variables,
    };

    // Running with empty hooks should not crash
    runner.runPreHooks(&.{}, &context) catch {};
}

test "hook runner handles null recipe name in context" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Context with null recipe name
    const context = HookContext{
        .recipe_name = "",
        .success = true,
        .error_message = null,
        .variables = &variables,
    };

    // Should not crash with empty recipe name
    runner.runPreHooks(&.{}, &context) catch {};
}

test "shouldRunHook handles empty recipe name" {
    const global_hook = Hook{
        .command = "echo global",
        .kind = .pre,
        .recipe_name = null, // Global hook
    };

    const targeted_hook = Hook{
        .command = "echo targeted",
        .kind = .pre,
        .recipe_name = "specific",
    };

    // Global hook should run for empty recipe name
    try std.testing.expect(HookRunner.shouldRunHook(global_hook, ""));

    // Targeted hook should not run for empty recipe name
    try std.testing.expect(!HookRunner.shouldRunHook(targeted_hook, ""));
}

test "hook variable expansion with special characters" {
    var runner = HookRunner.init(std.testing.allocator);
    defer runner.deinit();

    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    try variables.put("path", "/some/path with spaces");
    try variables.put("msg", "hello \"world\"");

    const context = HookContext{
        .recipe_name = "test",
        .success = true,
        .error_message = null,
        .variables = &variables,
    };

    const command = "echo {{path}} {{msg}}";
    const expanded = try runner.expandHookVariables(command, &context);
    defer std.testing.allocator.free(expanded);

    try std.testing.expectEqualStrings("echo /some/path with spaces hello \"world\"", expanded);
}

test "cancellation reaps active hooks before publishing recipe completion" {
    try checkCancellationAtHook("pre");
    try checkCancellationAtHook("post");
}

fn checkCancellationAtHook(kind: []const u8) !void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const lexer_mod = @import("../frontend/lexer.zig");
    const parser_mod = @import("../frontend/parser.zig");
    const executor_mod = @import("executor.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    try tmp.dir.writeFile(.{ .sub_path = "input.txt", .data = "input" });
    const source = try std.fmt.allocPrint(
        allocator,
        "task run:\n    @{s} printf ready > '{s}/ready'; while [ ! -e '{s}/release' ]; do sleep 0.01; done; printf leaked > '{s}/leaked'\n    @cache {s}/input.txt\n    printf body >> '{s}/body'\n    @post printf later > '{s}/later'\n",
        .{ kind, root, root, root, root, root, root },
    );
    defer allocator.free(source);
    var lexer = lexer_mod.Lexer.init(source);
    var parser = parser_mod.Parser.init(allocator, &lexer);
    var ast = try parser.parseJakefile();
    defer ast.deinit(allocator);
    var exec = try executor_mod.Executor.init(allocator, &ast);
    defer exec.deinitWithoutSavingCache();
    var running: std.atomic.Value(bool) = .init(true);
    exec.ctx.cancellation_flag = &running;
    const Run = struct {
        exec: *executor_mod.Executor,
        done: std.atomic.Value(bool) = .init(false),
        result: ?executor_mod.ExecuteError = null,

        fn run(self: *@This()) void {
            self.exec.execute("run") catch |err| {
                self.result = err;
            };
            self.done.store(true, .release);
        }
    };
    var run = Run{ .exec = &exec };
    const thread = try std.Thread.spawn(.{}, Run.run, .{&run});
    // A broken cancellation path is released explicitly, so failure is bounded.
    defer {
        tmp.dir.writeFile(.{ .sub_path = "release", .data = "" }) catch {};
        thread.join();
    }
    const ready_deadline = std.time.milliTimestamp() + 3000;
    while (true) {
        if (tmp.dir.access("ready", .{})) |_| break else |_| {}
        if (std.time.milliTimestamp() >= ready_deadline) return error.TestUnexpectedResult;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    // The sentinel establishes that the hook is active before Stop is issued.
    running.store(false, .release);
    const stop_deadline = std.time.milliTimestamp() + 3000;
    while (!run.done.load(.acquire) and std.time.milliTimestamp() < stop_deadline) {
        std.Thread.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(run.done.load(.acquire));
    try std.testing.expectEqual(error.Cancelled, run.result.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("leaked", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("later", .{}));
    if (std.mem.eql(u8, kind, "pre")) {
        try std.testing.expectError(error.FileNotFound, tmp.dir.access("body", .{}));
    } else {
        try tmp.dir.access("body", .{});
    }

    // Retry through the same public executor. A cancelled post-hook must not
    // make the protected command look cached on the next attempt.
    try tmp.dir.writeFile(.{ .sub_path = "release", .data = "" });
    running.store(true, .release);
    try exec.execute("run");
    const body = try tmp.dir.readFileAlloc(allocator, "body", 128);
    defer allocator.free(body);
    try std.testing.expectEqualStrings(if (std.mem.eql(u8, kind, "post")) "bodybody" else "body", body);
}
