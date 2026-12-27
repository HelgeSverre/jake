//! @if/@elif/@else conditional evaluation.
//!
//! Supports boolean operators (`!`, `&&`, `||`, parentheses) with standard
//! precedence (`!` > `&&` > `||`), bare `true`/`false`, and built-in condition
//! predicates (`env`, `exists`, `eq`, `neq`, `command`, `is_platform`, `is_*`).

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("../compat.zig");
const system = @import("../util/system.zig");
const env_mod = @import("env.zig");

pub const ConditionError = error{
    InvalidSyntax,
    UnknownFunction,
    MissingArgument,
    OutOfMemory,
};

/// Condition evaluation context passed from the Executor for runtime state conditions.
/// Note: This is separate from context.RuntimeContext which holds execution services.
pub const ConditionContext = struct {
    watch_mode: bool = false,
    dry_run: bool = false,
    verbose: bool = false,
    /// Optional Jake runtime Environment (`@dotenv` + `@export` + OS env).
    env: ?*const env_mod.Environment = null,
};

/// Evaluates a condition expression supporting `!`, `&&`, `||`, parentheses,
/// `true`/`false`, and predicates like `env(VAR)`, `exists(path)`, `eq(a, b)`.
pub fn evaluate(
    condition: []const u8,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,
) ConditionError!bool {
    var parser = ExprParser{
        .input = condition,
        .pos = 0,
        .variables = variables,
        .context = context,
    };
    const result = try parser.parseOr();
    parser.skipWhitespace();
    if (parser.pos != parser.input.len) return ConditionError.InvalidSyntax;
    return result;
}

const ExprParser = struct {
    input: []const u8,
    pos: usize,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,

    fn skipWhitespace(self: *ExprParser) void {
        while (self.pos < self.input.len and (self.input[self.pos] == ' ' or self.input[self.pos] == '\t')) {
            self.pos += 1;
        }
    }

    fn matchStr(self: *ExprParser, needle: []const u8) bool {
        if (self.pos + needle.len <= self.input.len and std.mem.eql(u8, self.input[self.pos .. self.pos + needle.len], needle)) {
            self.pos += needle.len;
            return true;
        }
        return false;
    }

    fn parseOr(self: *ExprParser) ConditionError!bool {
        var left = try self.parseAnd();
        while (true) {
            self.skipWhitespace();
            if (!self.matchStr("||")) break;
            const right = try self.parseAnd();
            left = left or right;
        }
        return left;
    }

    fn parseAnd(self: *ExprParser) ConditionError!bool {
        var left = try self.parseUnary();
        while (true) {
            self.skipWhitespace();
            if (!self.matchStr("&&")) break;
            const right = try self.parseUnary();
            left = left and right;
        }
        return left;
    }

    fn parseUnary(self: *ExprParser) ConditionError!bool {
        self.skipWhitespace();
        if (self.pos < self.input.len and self.input[self.pos] == '!') {
            self.pos += 1;
            return !(try self.parseUnary());
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *ExprParser) ConditionError!bool {
        self.skipWhitespace();
        if (self.pos >= self.input.len) return ConditionError.InvalidSyntax;

        // Parenthesized sub-expression: (expr)
        if (self.input[self.pos] == '(') {
            self.pos += 1;
            const val = try self.parseOr();
            self.skipWhitespace();
            if (self.pos >= self.input.len or self.input[self.pos] != ')') {
                return ConditionError.InvalidSyntax;
            }
            self.pos += 1;
            return val;
        }

        // Read identifier (predicate name or boolean literal)
        const ident_start = self.pos;
        while (self.pos < self.input.len and (std.ascii.isAlphanumeric(self.input[self.pos]) or self.input[self.pos] == '_')) {
            self.pos += 1;
        }
        if (self.pos == ident_start) return ConditionError.InvalidSyntax;
        const ident = self.input[ident_start..self.pos];

        // Bare boolean literal
        if (std.mem.eql(u8, ident, "true")) return true;
        if (std.mem.eql(u8, ident, "false")) return false;

        // Function call: func(args)
        if (self.pos >= self.input.len or self.input[self.pos] != '(') {
            return ConditionError.InvalidSyntax;
        }
        self.pos += 1; // consume '('

        const args_start = self.pos;
        var depth: usize = 1;
        var quote: ?u8 = null;
        while (self.pos < self.input.len and depth > 0) : (self.pos += 1) {
            const c = self.input[self.pos];
            if (quote) |q| {
                if (c == '\\' and self.pos + 1 < self.input.len) {
                    self.pos += 1;
                } else if (c == q) {
                    quote = null;
                }
            } else {
                if (c == '"' or c == '\'') {
                    quote = c;
                } else if (c == '(') {
                    depth += 1;
                } else if (c == ')') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
        }
        if (depth != 0 or quote != null) return ConditionError.InvalidSyntax;
        const args_str = self.input[args_start..self.pos];
        self.pos += 1; // consume matching ')'

        return evaluateCall(ident, args_str, self.variables, self.context);
    }
};

fn evaluateCall(
    func_name: []const u8,
    args_str: []const u8,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,
) ConditionError!bool {
    const trimmed_args = std.mem.trim(u8, args_str, " \t");
    const has_args = trimmed_args.len > 0;

    // 0-argument predicates reject unexpected arguments.
    if (std.mem.eql(u8, func_name, "is_watching")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return context.watch_mode;
    } else if (std.mem.eql(u8, func_name, "is_dry_run")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return context.dry_run;
    } else if (std.mem.eql(u8, func_name, "is_verbose")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return context.verbose;
    } else if (std.mem.eql(u8, func_name, "is_macos")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return builtin.os.tag == .macos;
    } else if (std.mem.eql(u8, func_name, "is_linux")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return builtin.os.tag == .linux;
    } else if (std.mem.eql(u8, func_name, "is_windows")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return builtin.os.tag == .windows;
    } else if (std.mem.eql(u8, func_name, "is_unix")) {
        if (has_args) return ConditionError.InvalidSyntax;
        return switch (builtin.os.tag) {
            .linux, .macos, .freebsd, .openbsd, .netbsd, .dragonfly => true,
            else => false,
        };
    }

    // Conditions that require arguments
    if (!has_args) {
        return ConditionError.MissingArgument;
    }

    if (std.mem.eql(u8, func_name, "env")) {
        return evaluateEnv(trimmed_args, context);
    } else if (std.mem.eql(u8, func_name, "exists")) {
        return evaluateExists(trimmed_args, variables, context);
    } else if (std.mem.eql(u8, func_name, "eq")) {
        return evaluateEq(trimmed_args, variables, context, true);
    } else if (std.mem.eql(u8, func_name, "neq")) {
        return evaluateEq(trimmed_args, variables, context, false);
    } else if (std.mem.eql(u8, func_name, "is_platform")) {
        return evaluatePlatform(trimmed_args);
    } else if (std.mem.eql(u8, func_name, "command")) {
        return evaluateCommand(trimmed_args);
    } else {
        return ConditionError.UnknownFunction;
    }
}

/// Lookup an environment variable via Jake's Environment (if provided) or OS env.
fn lookupEnv(key: []const u8, context: ConditionContext) ?[]const u8 {
    if (context.env) |env| {
        return env.get(key);
    }
    return compat.getenv(key);
}

/// env(VAR) - returns true if environment variable is set and non-empty
fn evaluateEnv(args: []const u8, context: ConditionContext) bool {
    const var_name = stripQuotes(std.mem.trim(u8, args, " \t"));

    if (lookupEnv(var_name, context)) |value| {
        return value.len > 0;
    }
    return false;
}

/// Cross-platform system environment variable lookup (kept for tests)
fn getSystemEnv(key: []const u8) ?[]const u8 {
    return compat.getenv(key);
}

/// exists(path) - returns true if file or directory exists
fn evaluateExists(
    args: []const u8,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,
) bool {
    const path = resolveValue(std.mem.trim(u8, args, " \t"), variables, context);

    // Empty path is never "existing"; some platforms (Windows) treat empty as "current dir"
    // and would return true, which is surprising for `exists("")`.
    if (path.len == 0) return false;

    std.fs.cwd().access(path, .{}) catch {
        return false;
    };
    return true;
}

/// is_platform(name) - returns true if current OS matches the given platform name
fn evaluatePlatform(args: []const u8) bool {
    const platform_name = stripQuotes(std.mem.trim(u8, args, " \t"));
    const current_os = @tagName(builtin.os.tag);
    return std.mem.eql(u8, current_os, platform_name);
}

/// command(name) - returns true if command exists in PATH or as absolute path
fn evaluateCommand(args: []const u8) bool {
    const cmd_name = stripQuotes(std.mem.trim(u8, args, " \t"));
    return system.commandExists(cmd_name);
}

/// Split a 2-argument list on the first unquoted comma.
fn splitTwoArgs(args: []const u8) ?struct { []const u8, []const u8 } {
    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const c = args[i];
        if (quote) |q| {
            if (c == '\\' and i + 1 < args.len) {
                i += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == ',') {
            return .{ args[0..i], args[i + 1 ..] };
        }
    }
    return null;
}

/// eq(a, b) / neq(a, b) - string equality/inequality comparison
fn evaluateEq(
    args: []const u8,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,
    equal: bool,
) ConditionError!bool {
    const split = splitTwoArgs(args) orelse return ConditionError.MissingArgument;

    const arg1 = resolveValue(std.mem.trim(u8, split[0], " \t"), variables, context);
    const arg2 = resolveValue(std.mem.trim(u8, split[1], " \t"), variables, context);

    const are_equal = std.mem.eql(u8, arg1, arg2);
    return if (equal) are_equal else !are_equal;
}

/// Resolve a value:
/// - Quoted strings (`"foo"`, `'foo'`) are strict literals — never looked up as variables.
/// - `$VAR` / `${VAR}` resolve via Jake's Environment (`.env` / `@export` / OS env).
/// - `{{var}}` and unquoted identifiers resolve via Jake variables (falling back to literal text).
fn resolveValue(
    value: []const u8,
    variables: *const std.StringHashMap([]const u8),
    context: ConditionContext,
) []const u8 {
    if (isQuoted(value)) {
        return value[1 .. value.len - 1];
    }

    // Check if it's an environment variable reference: $VAR or ${VAR}
    if (value.len > 0 and value[0] == '$') {
        var var_name: []const u8 = undefined;
        if (value.len > 2 and value[1] == '{') {
            if (std.mem.indexOf(u8, value, "}")) |end| {
                var_name = value[2..end];
            } else {
                return value;
            }
        } else {
            var_name = value[1..];
        }

        if (lookupEnv(var_name, context)) |env_val| {
            return env_val;
        }
        return "";
    }

    // Check if it's a jake variable: {{var}}
    if (value.len > 4 and std.mem.startsWith(u8, value, "{{") and std.mem.endsWith(u8, value, "}}")) {
        const var_name = value[2 .. value.len - 2];
        if (variables.get(var_name)) |val| {
            return val;
        }
        return "";
    }

    // Check jake variable as plain identifier
    if (variables.get(value)) |val| {
        return val;
    }

    return value;
}

fn isQuoted(s: []const u8) bool {
    return s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''));
}

/// Strip quotes from a string
fn stripQuotes(s: []const u8) []const u8 {
    if (isQuoted(s)) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn testHomeEnvVarName() ?[]const u8 {
    if (getSystemEnv("HOME")) |_| return "HOME";
    if (getSystemEnv("USERPROFILE")) |_| return "USERPROFILE";
    return null;
}

// Tests

// Default context for tests (no runtime flags set)
const test_context = ConditionContext{};

// Regression tests for bare boolean literals (fixed in issue with @if true/@if false)
test "bare true literal returns true" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("true", &variables, test_context);
    try std.testing.expect(result == true);
}

test "D8: logical operators !, &&, || and parentheses" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("env", "prod");

    try std.testing.expectEqual(false, try evaluate("!true", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("!false", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("true && !false", &variables, test_context));
    try std.testing.expectEqual(false, try evaluate("true && false", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("false || true", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("false && true || true", &variables, test_context));
    try std.testing.expectEqual(false, try evaluate("false && (true || true)", &variables, test_context));
    // Regression: is_macos() && is_linux() is always false on every OS.
    try std.testing.expectEqual(false, try evaluate("is_macos() && is_linux()", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("eq({{env}}, \"prod\") && !eq({{env}}, \"dev\")", &variables, test_context));
    // Trailing garbage and args on 0-arg predicates must error.
    try std.testing.expectError(ConditionError.InvalidSyntax, evaluate("true garbage", &variables, test_context));
    try std.testing.expectError(ConditionError.InvalidSyntax, evaluate("is_macos(foo)", &variables, test_context));
}

test "D8: quoted literals in eq/neq do not expand as variables and allow commas" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("prod", "something_else");
    try variables.put("mode", "prod");

    // Quoted "prod" stays literal "prod", NOT expanded to "something_else".
    try std.testing.expectEqual(true, try evaluate("eq({{mode}}, \"prod\")", &variables, test_context));
    try std.testing.expectEqual(true, try evaluate("eq(\"a,b\", \"a,b\")", &variables, test_context));
    try std.testing.expectEqual(false, try evaluate("eq(\"a,b\", \"a,c\")", &variables, test_context));
}

test "D8: env() and $VAR in conditions see Jake Environment (@dotenv/@export)" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    var env = env_mod.Environment.init(std.testing.allocator);
    defer env.deinit();
    try env.set("JAKE_COND_DOTENV_ONLY", "from_dotenv");

    const ctx = ConditionContext{ .env = &env };
    try std.testing.expectEqual(true, try evaluate("env(JAKE_COND_DOTENV_ONLY)", &variables, ctx));
    try std.testing.expectEqual(true, try evaluate("eq($JAKE_COND_DOTENV_ONLY, \"from_dotenv\")", &variables, ctx));
    try std.testing.expectEqual(false, try evaluate("!env(JAKE_COND_DOTENV_ONLY)", &variables, ctx));
}

test "bare false literal returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("false", &variables, test_context);
    try std.testing.expect(result == false);
}

test "bare true with whitespace" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("  true  ", &variables, test_context);
    try std.testing.expect(result == true);
}

test "bare false with whitespace" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("  false  ", &variables, test_context);
    try std.testing.expect(result == false);
}

test "env condition - set variable" {
    // PATH should always be set
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const has_path = try evaluate("env(PATH)", &variables, test_context);
    try std.testing.expect(has_path);
}

test "env condition - unset variable" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const has_nonexistent = try evaluate("env(JAKE_TEST_NONEXISTENT_VAR_12345)", &variables, test_context);
    try std.testing.expect(!has_nonexistent);
}

test "exists condition - existing path" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Current directory should exist
    const exists_cwd = try evaluate("exists(.)", &variables, test_context);
    try std.testing.expect(exists_cwd);
}

test "exists condition - non-existing path" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const exists_none = try evaluate("exists(/nonexistent/path/12345)", &variables, test_context);
    try std.testing.expect(!exists_none);
}

test "eq condition - equal strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const are_equal = try evaluate("eq(hello, hello)", &variables, test_context);
    try std.testing.expect(are_equal);
}

test "eq condition - unequal strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const are_equal = try evaluate("eq(hello, world)", &variables, test_context);
    try std.testing.expect(!are_equal);
}

test "neq condition - unequal strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const are_not_equal = try evaluate("neq(hello, world)", &variables, test_context);
    try std.testing.expect(are_not_equal);
}

test "neq condition - equal strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const are_not_equal = try evaluate("neq(hello, hello)", &variables, test_context);
    try std.testing.expect(!are_not_equal);
}

test "eq with jake variable" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("mode", "debug");

    const is_debug = try evaluate("eq(mode, debug)", &variables, test_context);
    try std.testing.expect(is_debug);
}

test "eq with quoted strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const are_equal = try evaluate("eq(\"hello world\", \"hello world\")", &variables, test_context);
    try std.testing.expect(are_equal);
}

test "invalid syntax" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = evaluate("invalid", &variables, test_context);
    try std.testing.expectError(ConditionError.InvalidSyntax, result);
}

test "unknown function" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = evaluate("unknown(arg)", &variables, test_context);
    try std.testing.expectError(ConditionError.UnknownFunction, result);
}

test "exists with variable" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("cwd", ".");

    const exists_var = try evaluate("exists({{cwd}})", &variables, test_context);
    try std.testing.expect(exists_var);
}

test "eq with env variable" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    if (testHomeEnvVarName()) |env_name| {
        const home_val = getSystemEnv(env_name).?;
        try variables.put("home", home_val);

        const condition = try std.fmt.allocPrint(std.testing.allocator, "eq(${s}, home)", .{env_name});
        defer std.testing.allocator.free(condition);

        const matches = try evaluate(condition, &variables, test_context);
        try std.testing.expect(matches);
    }
}

test "neq with different env variables" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    if (testHomeEnvVarName()) |env_name| {
        const condition = try std.fmt.allocPrint(std.testing.allocator, "neq($PATH, ${s})", .{env_name});
        defer std.testing.allocator.free(condition);

        try std.testing.expect(try evaluate(condition, &variables, test_context));
    }
}

test "eq with empty vs non-empty" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("empty", "");
    try variables.put("non_empty", "value");

    const not_equal = try evaluate("neq(empty, non_empty)", &variables, test_context);
    try std.testing.expect(not_equal);
}

test "eq with braced env variable" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    if (testHomeEnvVarName()) |env_name| {
        const condition = try std.fmt.allocPrint(std.testing.allocator, "eq(${{{s}}}, ${s})", .{ env_name, env_name });
        defer std.testing.allocator.free(condition);

        const matches = try evaluate(condition, &variables, test_context);
        try std.testing.expect(matches);
    }
}

test "is_watching condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const ctx_watching = ConditionContext{ .watch_mode = true };
    const ctx_not = ConditionContext{ .watch_mode = false };

    try std.testing.expect(try evaluate("is_watching()", &variables, ctx_watching));
    try std.testing.expect(!try evaluate("is_watching()", &variables, ctx_not));
}

test "is_dry_run condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const ctx_dry = ConditionContext{ .dry_run = true };
    const ctx_not = ConditionContext{ .dry_run = false };

    try std.testing.expect(try evaluate("is_dry_run()", &variables, ctx_dry));
    try std.testing.expect(!try evaluate("is_dry_run()", &variables, ctx_not));
}

test "is_verbose condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const ctx_verbose = ConditionContext{ .verbose = true };
    const ctx_not = ConditionContext{ .verbose = false };

    try std.testing.expect(try evaluate("is_verbose()", &variables, ctx_verbose));
    try std.testing.expect(!try evaluate("is_verbose()", &variables, ctx_not));
}

// ============================================================================
// Edge case tests
// ============================================================================

test "eq with both empty strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    try std.testing.expect(try evaluate("eq(\"\", \"\")", &variables, .{}));
}

test "neq with both empty strings" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    try std.testing.expect(!try evaluate("neq(\"\", \"\")", &variables, .{}));
}

test "eq with whitespace in arguments" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Whitespace around arguments should be trimmed
    try std.testing.expect(try evaluate("eq(  hello  ,  hello  )", &variables, .{}));
}

test "exists with current directory" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    try std.testing.expect(try evaluate("exists(.)", &variables, .{}));
}

test "exists with parent directory" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    try std.testing.expect(try evaluate("exists(..)", &variables, .{}));
}

test "env with undefined variable returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // env() should return false for undefined variables
    try std.testing.expect(!try evaluate("env(JAKE_TEST_UNDEFINED_VAR_12345)", &variables, .{}));
}

test "eq comparing variable to literal" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("mode", "debug");

    try std.testing.expect(try evaluate("eq(mode, debug)", &variables, .{}));
    try std.testing.expect(!try evaluate("eq(mode, release)", &variables, .{}));
}

test "neq comparing variable to literal" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("mode", "debug");

    try std.testing.expect(try evaluate("neq(mode, release)", &variables, .{}));
    try std.testing.expect(!try evaluate("neq(mode, debug)", &variables, .{}));
}

// --- Platform Detection Tests ---

test "is_macos condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_macos()", &variables, .{});
    // Result depends on compile-time OS
    if (builtin.os.tag == .macos) {
        try std.testing.expect(result);
    } else {
        try std.testing.expect(!result);
    }
}

test "is_linux condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_linux()", &variables, .{});
    if (builtin.os.tag == .linux) {
        try std.testing.expect(result);
    } else {
        try std.testing.expect(!result);
    }
}

test "is_windows condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_windows()", &variables, .{});
    if (builtin.os.tag == .windows) {
        try std.testing.expect(result);
    } else {
        try std.testing.expect(!result);
    }
}

test "is_unix condition" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_unix()", &variables, .{});
    const is_unix_os = switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .openbsd, .netbsd, .dragonfly => true,
        else => false,
    };
    try std.testing.expectEqual(is_unix_os, result);
}

test "is_platform with current OS" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const current_os = @tagName(builtin.os.tag);
    var buf: [64]u8 = undefined;
    const condition = std.fmt.bufPrint(&buf, "is_platform({s})", .{current_os}) catch return;

    const result = try evaluate(condition, &variables, .{});
    try std.testing.expect(result);
}

test "is_platform with non-matching OS" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Use an OS that's definitely not the current one
    const fake_os = if (builtin.os.tag == .linux) "windows" else "linux";
    var buf: [64]u8 = undefined;
    const condition = std.fmt.bufPrint(&buf, "is_platform({s})", .{fake_os}) catch return;

    const result = try evaluate(condition, &variables, .{});
    try std.testing.expect(!result);
}

test "is_platform with quoted argument" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const current_os = @tagName(builtin.os.tag);
    var buf: [64]u8 = undefined;
    const condition = std.fmt.bufPrint(&buf, "is_platform(\"{s}\")", .{current_os}) catch return;

    const result = try evaluate(condition, &variables, .{});
    try std.testing.expect(result);
}

test "is_platform with whitespace around argument" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const current_os = @tagName(builtin.os.tag);
    var buf: [64]u8 = undefined;
    const condition = std.fmt.bufPrint(&buf, "is_platform(  {s}  )", .{current_os}) catch return;

    const result = try evaluate(condition, &variables, .{});
    try std.testing.expect(result);
}

test "is_platform with invalid platform returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_platform(nonexistent_os_xyz)", &variables, .{});
    try std.testing.expect(!result);
}

test "is_unix returns true on macOS" {
    if (builtin.os.tag != .macos) return;
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_unix()", &variables, .{});
    try std.testing.expect(result);
}

test "is_unix returns true on Linux" {
    if (builtin.os.tag != .linux) return;
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("is_unix()", &variables, .{});
    try std.testing.expect(result);
}

test "platform conditions work with parentheses variations" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Test with empty parens (should work)
    _ = try evaluate("is_macos()", &variables, .{});
    _ = try evaluate("is_linux()", &variables, .{});
    _ = try evaluate("is_windows()", &variables, .{});
    _ = try evaluate("is_unix()", &variables, .{});
}

// ============================================================================
// Edge case tests from TODO.md test gaps
// ============================================================================

test "env with empty variable name returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // env("") should return false (empty string is never a valid env var)
    const result = try evaluate("env(\"\")", &variables, test_context);
    try std.testing.expect(!result);
}

test "exists with empty path returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("exists(\"\")", &variables, test_context);
    try std.testing.expect(!result);
}

test "exists with path containing spaces" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // A non-existent path with spaces should still return false (not error)
    const result = try evaluate("exists(\"/path with spaces\")", &variables, test_context);
    try std.testing.expect(!result);
}

// --- Fuzz Testing ---

test "fuzz condition evaluation" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, input: []const u8) !void {
            var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
            defer variables.deinit();

            // Add some test variables for the fuzzer to potentially reference
            variables.put("mode", "debug") catch return;
            variables.put("version", "1.0.0") catch return;

            const context = ConditionContext{
                .watch_mode = false,
                .dry_run = false,
                .verbose = false,
            };

            // Evaluate condition - errors are expected for invalid syntax
            _ = evaluate(input, &variables, context) catch {};
        }
    }.testOne, .{});
}

// --- command() condition tests ---

test "command condition - existing command (sh)" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const command_name = if (builtin.os.tag == .windows) "cmd" else "sh";
    var condition_buf: [64]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command({s})", .{command_name});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(result);
}

test "command condition - existing command (ls)" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const command_name = if (builtin.os.tag == .windows) "where" else "ls";
    var condition_buf: [64]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command({s})", .{command_name});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(result);
}

test "command condition - nonexistent command" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const result = try evaluate("command(jake_nonexistent_cmd_xyz123)", &variables, test_context);
    try std.testing.expect(!result);
}

test "command condition - absolute path exists" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const absolute_command = if (builtin.os.tag == .windows)
        (compat.getenv("COMSPEC") orelse return error.SkipZigTest)
    else
        "/bin/sh";
    var condition_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command(\"{s}\")", .{absolute_command});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(result);
}

test "command condition - absolute path nonexistent" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const missing_path = if (builtin.os.tag == .windows) "Z:\\definitely\\missing\\command.exe" else "/nonexistent/path/cmd";
    var condition_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command(\"{s}\")", .{missing_path});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(!result);
}

test "command condition - empty argument returns false" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Empty string should return false, not error
    const result = try evaluate("command(\"\")", &variables, test_context);
    try std.testing.expect(!result);
}

test "command condition - with quotes" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    const command_name = if (builtin.os.tag == .windows) "cmd" else "sh";
    var condition_buf: [64]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command(\"{s}\")", .{command_name});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(result);
}

test "command condition - with whitespace" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();

    // Whitespace should be trimmed
    const command_name = if (builtin.os.tag == .windows) "cmd" else "sh";
    var condition_buf: [64]u8 = undefined;
    const condition = try std.fmt.bufPrint(&condition_buf, "command(  {s}  )", .{command_name});
    const result = try evaluate(condition, &variables, test_context);
    try std.testing.expect(result);
}

test "condition evaluation validates delimiter ordering" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try std.testing.expectError(ConditionError.InvalidSyntax, evaluate(")eq(", &variables, .{}));
}
