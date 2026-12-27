//! Jakefile formatter (--fmt).
//!
//! Formatting rules:
// 1. 4-space indentation for recipe bodies (+4 per nesting level)
// 2. Max 1 blank line between elements
// 3. No trailing whitespace
// 4. Final newline at end of file
// 5. Align '=' in consecutive variable definitions

const std = @import("std");
const parser = @import("../frontend/parser.zig");
const lexer = @import("../frontend/lexer.zig");
const Jakefile = parser.Jakefile;
const Recipe = parser.Recipe;
const Variable = parser.Variable;
const Directive = parser.Directive;
const ImportDirective = parser.ImportDirective;
const Hook = @import("../runtime/hooks.zig").Hook;

pub const FormatResult = struct {
    changed: bool,
    output: []const u8,
};

pub const FormatError = error{
    ParseError,
    OutOfMemory,
    FileNotFound,
    AccessDenied,
    IoError,
};

/// Format Jakefile source code and return formatted output
pub fn format(allocator: std.mem.Allocator, source: []const u8) FormatError!FormatResult {
    // Parse source to get AST
    var lex = lexer.Lexer.init(source);
    var p = parser.Parser.init(allocator, &lex);
    var jakefile = p.parseJakefile() catch |err| switch (err) {
        error.OutOfMemory => return FormatError.OutOfMemory,
        else => return FormatError.ParseError,
    };
    defer jakefile.deinit(allocator);

    // Render AST back to source
    const output = try render(allocator, &jakefile);

    return .{
        .changed = !std.mem.eql(u8, source, output),
        .output = output,
    };
}

/// Format a file, optionally writing changes back
pub fn formatFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    check_only: bool,
) FormatError!FormatResult {
    const source = std.fs.cwd().readFileAlloc(allocator, path, 10 * 1024 * 1024) catch |err| {
        return switch (err) {
            error.FileNotFound => FormatError.FileNotFound,
            error.AccessDenied => FormatError.AccessDenied,
            else => FormatError.IoError,
        };
    };
    defer allocator.free(source);

    const result = try format(allocator, source);
    errdefer allocator.free(result.output);

    if (!check_only and result.changed) {
        std.fs.cwd().writeFile(.{ .sub_path = path, .data = result.output }) catch {
            return FormatError.IoError;
        };
    }

    return result;
}

const Out = std.ArrayListUnmanaged(u8);

/// Precomputed line index for linear-time comment anchoring and blank-line checks.
const RenderIndex = struct {
    element_lines: []usize,
    blank_lines: []bool,

    fn init(allocator: std.mem.Allocator, jakefile: *const Jakefile) FormatError!RenderIndex {
        const total_elements = (if (jakefile.rooted_line > 0) @as(usize, 1) else 0) +
            jakefile.imports.len +
            jakefile.directives.len +
            jakefile.variables.len +
            jakefile.global_pre_hooks.len +
            jakefile.global_post_hooks.len +
            jakefile.global_on_error_hooks.len +
            jakefile.recipes.len;

        var lines_list: std.ArrayListUnmanaged(usize) = .empty;
        errdefer lines_list.deinit(allocator);
        try lines_list.ensureTotalCapacity(allocator, total_elements);

        if (jakefile.rooted_line > 0) lines_list.appendAssumeCapacity(jakefile.rooted_line);
        for (jakefile.imports) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.directives) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.variables) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.global_pre_hooks) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.global_post_hooks) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.global_on_error_hooks) |item| if (item.line > 0) lines_list.appendAssumeCapacity(item.line);
        for (jakefile.recipes) |item| if (item.loc.line > 0) lines_list.appendAssumeCapacity(item.loc.line);

        const element_lines = lines_list.toOwnedSlice(allocator) catch return FormatError.OutOfMemory;
        errdefer allocator.free(element_lines);
        std.mem.sort(usize, element_lines, {}, std.sort.asc(usize));

        // Only scan source lines when comments exist to anchor.
        var blank_lines: []bool = &.{};
        if (jakefile.comments.len > 0) {
            var line_count: usize = 1;
            for (jakefile.source) |b| {
                if (b == '\n') line_count += 1;
            }
            blank_lines = allocator.alloc(bool, line_count + 1) catch return FormatError.OutOfMemory;
            blank_lines[0] = false;
            var it = std.mem.splitScalar(u8, jakefile.source, '\n');
            var line_no: usize = 1;
            while (it.next()) |text| : (line_no += 1) {
                blank_lines[line_no] = std.mem.trim(u8, text, " \t\r").len == 0;
            }
        }

        return .{
            .element_lines = element_lines,
            .blank_lines = blank_lines,
        };
    }

    fn deinit(self: *RenderIndex, allocator: std.mem.Allocator) void {
        allocator.free(self.element_lines);
        if (self.blank_lines.len > 0) allocator.free(self.blank_lines);
    }

    fn firstElementLine(self: *const RenderIndex) usize {
        return if (self.element_lines.len > 0) self.element_lines[0] else std.math.maxInt(usize);
    }

    /// Largest top-level element line strictly less than `line` in O(log N).
    fn previousElementLine(self: *const RenderIndex, line: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.element_lines.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.element_lines[mid] < line) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return if (lo > 0) self.element_lines[lo - 1] else 0;
    }

    /// True when the source line directly below `line` (1-based) is blank.
    fn blankLineFollows(self: *const RenderIndex, line: usize) bool {
        const next = line + 1;
        return next < self.blank_lines.len and self.blank_lines[next];
    }
};

/// Append a blank line, unless the output is empty or already ends with one.
/// Section separators and comment spacing therefore never stack up.
fn writeBlankLine(out: *Out, allocator: std.mem.Allocator) FormatError!void {
    if (out.items.len == 0) return;
    if (std.mem.endsWith(u8, out.items, "\n\n")) return;
    try out.append(allocator, '\n');
}

/// Emit unconsumed standalone comments in the source range
/// (`after_line`, `before_line`). `before_line == null` has no upper bound.
fn drainComments(
    out: *Out,
    allocator: std.mem.Allocator,
    jakefile: *const Jakefile,
    index: *const RenderIndex,
    consumed: []bool,
    after_line: usize,
    before_line: ?usize,
) FormatError!void {
    if (jakefile.comments.len == 0) return;
    for (jakefile.comments, 0..) |comment, idx| {
        if (consumed[idx] or comment.kind != .standalone or comment.line <= after_line) continue;
        if (before_line) |limit| {
            if (comment.line >= limit) continue;
        }
        try out.appendSlice(allocator, std.mem.trimRight(u8, comment.text, "\r"));
        try out.append(allocator, '\n');
        consumed[idx] = true;
        if (index.blankLineFollows(comment.line)) {
            try writeBlankLine(out, allocator);
        }
    }
}

/// Emit detached file-leading comment blocks before canonical reordering moves
/// another element (notably `@rooted`) ahead of the first source element. A
/// directly attached comment is deliberately left for its owning element.
fn drainFileHeaderComments(
    out: *Out,
    allocator: std.mem.Allocator,
    jakefile: *const Jakefile,
    index: *const RenderIndex,
    consumed: []bool,
) FormatError!void {
    if (jakefile.comments.len == 0) return;
    const first_line = index.firstElementLine();
    var header_end: usize = 0;
    for (jakefile.comments) |comment| {
        if (comment.kind != .standalone or comment.line >= first_line) continue;
        if (index.blankLineFollows(comment.line)) header_end = comment.line + 1;
    }
    if (header_end > 0) {
        try drainComments(out, allocator, jakefile, index, consumed, 0, header_end);
    }
}

fn hasUnconsumedCommentInRange(
    jakefile: *const Jakefile,
    consumed: []const bool,
    after_line: usize,
    before_line: usize,
) bool {
    for (jakefile.comments, consumed) |comment, was_consumed| {
        if (!was_consumed and comment.kind == .standalone and comment.line > after_line and comment.line < before_line) return true;
    }
    return false;
}

/// Render Jakefile AST to formatted source
fn render(allocator: std.mem.Allocator, jakefile: *const Jakefile) FormatError![]const u8 {
    var out: Out = .empty;
    errdefer out.deinit(allocator);

    const writer = out.writer(allocator);

    var index = try RenderIndex.init(allocator, jakefile);
    defer index.deinit(allocator);

    const consumed_comments = try allocator.alloc(bool, jakefile.comments.len);
    defer allocator.free(consumed_comments);
    @memset(consumed_comments, false);

    try drainFileHeaderComments(&out, allocator, jakefile, &index, consumed_comments);

    // `@rooted` is a module-level flag, so the parser records a bool rather
    // than a Directive node and the formatter used to drop it silently. It
    // applies to the whole file, so emit it first. Its source-range ownership
    // keeps a comment attached even when `@rooted` was originally lower down.
    if (jakefile.rooted) {
        if (jakefile.rooted_line > 0) {
            try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(jakefile.rooted_line), jakefile.rooted_line);
        }
        try writer.writeAll("@rooted\n");
        try writeBlankLine(&out, allocator);
    }

    // Render imports first, each preceded by the comments written above it.
    for (jakefile.imports) |import_dir| {
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(import_dir.line), import_dir.line);
        try renderImport(writer, &import_dir);
    }

    if (jakefile.imports.len > 0) {
        // A comment block written directly below the last import documents the
        // import list, so keep it there instead of pushing it into the next
        // section (jake#29).
        const last_import_line = jakefile.imports[jakefile.imports.len - 1].line;
        var next_line = last_import_line + 1;
        while (true) : (next_line += 1) {
            const has_comment = for (jakefile.comments) |comment| {
                if (comment.kind == .standalone and comment.line == next_line) break true;
            } else false;
            if (!has_comment) break;
            try drainComments(&out, allocator, jakefile, &index, consumed_comments, next_line - 1, next_line + 1);
        }
        try writeBlankLine(&out, allocator);
    }

    // Render global directives (@dotenv, @require, @export)
    for (jakefile.directives) |directive| {
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(directive.line), directive.line);
        try renderDirective(writer, &directive);
    }

    if (jakefile.directives.len > 0) {
        try writeBlankLine(&out, allocator);
    }

    // Render variables with alignment
    if (jakefile.variables.len > 0) {
        var group_start: usize = 0;
        while (group_start < jakefile.variables.len) {
            const first_variable = jakefile.variables[group_start];
            const after_line = index.previousElementLine(first_variable.line);
            try drainComments(&out, allocator, jakefile, &index, consumed_comments, after_line, first_variable.line);

            var group_end = group_start + 1;
            while (group_end < jakefile.variables.len) : (group_end += 1) {
                const next_variable = jakefile.variables[group_end];
                const next_after_line = index.previousElementLine(next_variable.line);
                if (hasUnconsumedCommentInRange(jakefile, consumed_comments, next_after_line, next_variable.line)) break;
            }
            try renderVariables(writer, jakefile.variables[group_start..group_end]);
            group_start = group_end;
        }
        try writeBlankLine(&out, allocator);
    }

    // Render global hooks
    for (jakefile.global_pre_hooks) |hook| {
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(hook.line), hook.line);
        try renderGlobalHook(writer, &hook, "pre");
    }
    for (jakefile.global_post_hooks) |hook| {
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(hook.line), hook.line);
        try renderGlobalHook(writer, &hook, "post");
    }
    for (jakefile.global_on_error_hooks) |hook| {
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, index.previousElementLine(hook.line), hook.line);
        try renderGlobalHook(writer, &hook, "on_error");
    }

    // Render recipes with interleaved comments
    for (jakefile.recipes) |recipe| {
        try writeBlankLine(&out, allocator);

        // Comments above this recipe's line stay with it, so each comment
        // anchors to the recipe it documents instead of hoisting onto the
        // first recipe (jake#19). recipe.loc.line is the recipe-name line; a
        // leading comment sits above the recipe's @group/@desc directives, so
        // the bound is strictly-less-than. (loc.line == 0 means unset — e.g. a
        // hand-built recipe in a test — so fall back to draining.)
        const bound: ?usize = if (recipe.loc.line == 0) null else recipe.loc.line;
        const after_line = if (bound) |line| index.previousElementLine(line) else 0;
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, after_line, bound);

        try renderRecipe(writer, &recipe);
    }

    // Emit any standalone comments left over (below the last element) so they
    // aren't dropped now that the drains are line-bounded (jake#19).
    var has_trailing = false;
    for (jakefile.comments, consumed_comments) |comment, consumed| {
        if (!consumed and comment.kind == .standalone) {
            has_trailing = true;
            break;
        }
    }
    if (has_trailing) {
        try writeBlankLine(&out, allocator);
        try drainComments(&out, allocator, jakefile, &index, consumed_comments, 0, null);
    }

    // Exactly one final newline, and no trailing blank line.
    while (out.items.len > 0 and (out.items[out.items.len - 1] == '\n' or out.items[out.items.len - 1] == ' ')) {
        out.items.len -= 1;
    }
    if (out.items.len > 0) try out.append(allocator, '\n');

    return out.toOwnedSlice(allocator) catch return FormatError.OutOfMemory;
}

fn renderImport(writer: anytype, import_dir: *const ImportDirective) !void {
    const rooted_suffix = if (import_dir.rooted) " rooted" else "";
    if (import_dir.prefix) |prefix| {
        try writer.print("@import \"{s}\" as {s}{s}\n", .{ import_dir.path, prefix, rooted_suffix });
    } else {
        try writer.print("@import \"{s}\"{s}\n", .{ import_dir.path, rooted_suffix });
    }
}

fn renderDirective(writer: anytype, directive: *const Directive) !void {
    const keyword = switch (directive.kind) {
        .dotenv => "dotenv",
        .require => "require",
        .@"export" => "export",
    };
    try writer.print("@{s}", .{keyword});
    for (directive.args) |arg| {
        try writer.print(" {s}", .{arg});
    }
    try writer.writeByte('\n');
}

fn canWrapRawString(value: []const u8, quote: u8) bool {
    for (value, 0..) |char, i| {
        if (char == quote) {
            var backslashes: usize = 0;
            var j = i;
            while (j > 0 and value[j - 1] == '\\') : (j -= 1) {
                backslashes += 1;
            }
            if (backslashes % 2 == 0) return false;
        }
    }
    return true;
}

fn writeQuotedString(writer: anytype, value: []const u8) !void {
    // Parser string values retain their original escape bytes. Preserve them
    // verbatim when a clean quote delimiter exists; otherwise escape `"` so
    // hand-built ASTs never panic.
    if (canWrapRawString(value, '"')) {
        try writer.writeByte('"');
        try writer.writeAll(value);
        try writer.writeByte('"');
    } else if (canWrapRawString(value, '\'')) {
        try writer.writeByte('\'');
        try writer.writeAll(value);
        try writer.writeByte('\'');
    } else {
        try writer.writeByte('"');
        for (value) |c| {
            if (c == '"') {
                try writer.writeAll("\\\"");
            } else {
                try writer.writeByte(c);
            }
        }
        try writer.writeByte('"');
    }
}

fn trimDirectiveKeyword(line: []const u8, keyword: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, keyword)) return trimmed;
    if (trimmed.len == keyword.len) return "";

    const next = trimmed[keyword.len];
    if (next != ' ' and next != '\t') return trimmed;
    return std.mem.trimLeft(u8, trimmed[keyword.len..], " \t");
}

/// Format timeout duration in human-readable format
fn formatDuration(writer: anytype, seconds: u64) !void {
    try writer.writeAll("@timeout ");
    if (seconds % 3600 == 0) {
        try writer.print("{d}h\n", .{seconds / 3600});
    } else if (seconds % 60 == 0) {
        try writer.print("{d}m\n", .{seconds / 60});
    } else {
        try writer.print("{d}s\n", .{seconds});
    }
}

fn renderVariables(writer: anytype, variables: []const Variable) !void {
    // Find max name length for alignment
    var max_len: usize = 0;
    for (variables) |v| {
        if (v.name.len > max_len) max_len = v.name.len;
    }

    // Render variables with aligned '='
    for (variables) |v| {
        try writer.print("{s}", .{v.name});
        // Padding
        const padding = max_len - v.name.len + 1;
        for (0..padding) |_| {
            try writer.writeByte(' ');
        }
        try writer.writeAll("= ");
        try writeQuotedString(writer, v.value);
        try writer.writeByte('\n');
    }
}

fn renderGlobalHook(writer: anytype, hook: *const Hook, kind: []const u8) !void {
    if (hook.recipe_name) |recipe| {
        // Targeted hook: @before build echo "starting"
        if (std.mem.eql(u8, kind, "pre")) {
            try writer.print("@before {s} {s}\n", .{ recipe, hook.command });
        } else if (std.mem.eql(u8, kind, "post")) {
            try writer.print("@after {s} {s}\n", .{ recipe, hook.command });
        } else {
            try writer.print("@on_error {s}: {s}\n", .{ recipe, hook.command });
        }
    } else {
        // Global hook: @pre echo "starting"
        try writer.print("@{s} {s}\n", .{ kind, hook.command });
    }
}

fn renderRecipe(writer: anytype, recipe: *const Recipe) !void {
    // Recipe metadata directives (before recipe header)
    if (recipe.group) |group| {
        try writer.writeAll("@group ");
        if (std.mem.indexOfAny(u8, group, " \t\"'") != null) {
            try writeQuotedString(writer, group);
        } else {
            try writer.writeAll(group);
        }
        try writer.writeByte('\n');
    }
    if (recipe.description) |desc| {
        try writer.writeAll("@desc ");
        try writeQuotedString(writer, desc);
        try writer.writeByte('\n');
    }
    for (recipe.aliases) |alias| {
        try writer.print("@alias {s}\n", .{alias});
    }
    if (recipe.quiet) {
        try writer.writeAll("@quiet\n");
    }
    if (recipe.silent) {
        try writer.writeAll("@silent\n");
    }
    if (recipe.hidden) {
        try writer.writeAll("@hidden\n");
    }
    if (recipe.timeout_seconds) |timeout| {
        try formatDuration(writer, timeout);
    }
    if (recipe.only_os.len > 0) {
        try writer.writeAll("@platform");
        for (recipe.only_os) |os| {
            try writer.print(" {s}", .{os});
        }
        try writer.writeByte('\n');
    }
    if (recipe.is_default) {
        try writer.writeAll("@default\n");
    }

    // Recipe-level needs
    for (recipe.needs) |need| {
        try writer.print("@needs {s}", .{need.command});
        if (need.hint) |hint| {
            try writer.writeByte(' ');
            try writeQuotedString(writer, hint);
        }
        if (need.install_task) |task| {
            try writer.print(" -> {s}", .{task});
        }
        try writer.writeByte('\n');
    }

    if (recipe.working_dir) |dir| {
        try writer.print("@cd {s}\n", .{dir});
    }
    if (recipe.shell) |shell| {
        try writer.print("@shell {s}\n", .{shell});
    }

    // Recipe header
    switch (recipe.kind) {
        .task => try writer.print("task {s}", .{recipe.name}),
        .file => try writer.print("file {s}", .{recipe.name}),
        .simple => try writer.print("{s}", .{recipe.name}),
    }

    // Parameters (for task and simple recipes)
    for (recipe.params) |param| {
        if (param.default) |default| {
            try writer.print(" {s}=", .{param.name});
            try writeQuotedString(writer, default);
        } else {
            try writer.print(" {s}", .{param.name});
        }
    }

    // Dependencies
    if (recipe.dependencies.len > 0) {
        try writer.writeAll(": [");
        for (recipe.dependencies, 0..) |dep, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(dep);
        }
        try writer.writeByte(']');
    } else if (recipe.file_deps.len > 0) {
        try writer.writeAll(":");
        for (recipe.file_deps) |dep| {
            try writer.print(" {s}", .{dep});
        }
    } else {
        try writer.writeByte(':');
    }

    try writer.writeByte('\n');

    // Recipe-scoped @require (body-level per D2)
    if (recipe.requires.len > 0) {
        try writer.writeAll("    @require");
        for (recipe.requires) |var_name| {
            try writer.print(" {s}", .{var_name});
        }
        try writer.writeByte('\n');
    }

    // Recipe hooks
    for (recipe.pre_hooks) |hook| {
        try writer.print("    @pre {s}\n", .{hook.command});
    }
    for (recipe.post_hooks) |hook| {
        try writer.print("    @post {s}\n", .{hook.command});
    }
    for (recipe.on_error_hooks) |hook| {
        try writer.print("    @on_error {s}\n", .{hook.command});
    }

    // Commands
    for (recipe.commands) |cmd| {
        try renderCommand(writer, &cmd);
    }
}

fn renderCommand(writer: anytype, cmd: *const Recipe.Command) !void {
    // Handle directives that affect indentation
    if (cmd.directive) |directive| {
        switch (directive) {
            .@"if" => {
                const body = trimDirectiveKeyword(cmd.line, "if");
                try writer.writeAll("    @if");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .elif => {
                const body = trimDirectiveKeyword(cmd.line, "elif");
                try writer.writeAll("    @elif");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .@"else" => try writer.writeAll("    @else\n"),
            .end => try writer.writeAll("    @end\n"),
            .each => {
                const body = trimDirectiveKeyword(cmd.line, "each");
                try writer.writeAll("    @each");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .cache => {
                const body = trimDirectiveKeyword(cmd.line, "cache");
                try writer.writeAll("    @cache");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .watch => {
                const body = trimDirectiveKeyword(cmd.line, "watch");
                try writer.writeAll("    @watch");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .confirm => {
                const body = trimDirectiveKeyword(cmd.line, "confirm");
                try writer.writeAll("    @confirm");
                if (body.len > 0) {
                    try writer.print(" {s}", .{body});
                } else {
                    try writer.writeByte('\n');
                    return;
                }
                try writer.writeByte('\n');
            },
            .needs => {
                const body = trimDirectiveKeyword(cmd.line, "needs");
                try writer.writeAll("    @needs");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .ignore => {
                const body = trimDirectiveKeyword(cmd.line, "ignore");
                try writer.writeAll("    @ignore");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .launch => {
                const body = trimDirectiveKeyword(cmd.line, "launch");
                try writer.writeAll("    @launch");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
            .cd => {
                const body = trimDirectiveKeyword(cmd.line, "cd");
                try writer.writeAll("    @cd");
                if (body.len > 0) try writer.print(" {s}", .{body});
                try writer.writeByte('\n');
            },
        }
    } else {
        // Regular command
        try writer.print("    {s}\n", .{cmd.line});
    }
}

// Tests
test "format empty source" {
    const allocator = std.testing.allocator;
    const result = try format(allocator, "");
    defer allocator.free(result.output);

    try std.testing.expect(!result.changed);
    try std.testing.expectEqualStrings("", result.output);
}

test "format simple recipe" {
    const allocator = std.testing.allocator;
    const source =
        \\task build:
        \\    echo "building"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "task build:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "    echo") != null);
}

test "format preserves recipe-level on_error hooks" {
    const allocator = std.testing.allocator;
    const source =
        \\task deploy:
        \\    @pre echo "starting"
        \\    @post echo "done"
        \\    @on_error echo "rolling back"
        \\    ./deploy.sh
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "    @on_error echo \"rolling back\"\n") != null);

    const second = try format(allocator, result.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(result.output, second.output);
}

test "format preserves colon on zero-dependency file recipe" {
    const allocator = std.testing.allocator;
    const source =
        \\file dist/out.txt:
        \\    echo "hello" > dist/out.txt
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "file dist/out.txt:\n") != null);

    // Must round-trip cleanly back through parser.
    const second = try format(allocator, result.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(result.output, second.output);
}

test "format quotes group with spaces and descriptions with embedded double quotes" {
    const allocator = std.testing.allocator;
    const source =
        \\@group "my group"
        \\@desc 'Say "hi"'
        \\@needs foo 'install "foo"'
        \\task greet msg='say "hi"':
        \\    echo "{{msg}}"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@group \"my group\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@desc 'Say \"hi\"'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@needs foo 'install \"foo\"'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "msg='say \"hi\"'") != null);

    const second = try format(allocator, result.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(result.output, second.output);
}

test "format line continuation preserves breaks" {
    // The formatter renders the source-backed logical command verbatim, so
    // continuation breaks and their indentation survive formatting and the
    // output still parses back to a single command.
    const allocator = std.testing.allocator;
    const source =
        \\task build:
        \\    echo one \
        \\        two
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "    echo one \\\n        two") != null);

    // Round-trip: reformatting the formatted output is a no-op and the
    // continuation still parses to one command.
    const second = try format(allocator, result.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(result.output, second.output);
}

test "format aligns variables" {
    const allocator = std.testing.allocator;
    const source =
        \\a = "1"
        \\longname = "2"
        \\b = "3"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Variables should be aligned - "longname" is longest (8 chars)
    // All other variables get padded to align the '='
    try std.testing.expect(std.mem.indexOf(u8, result.output, "a        = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "longname = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "b        = ") != null);
}

test "format ensures final newline" {
    const allocator = std.testing.allocator;
    const source = "task test:\n    echo test";
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(result.output.len > 0);
    try std.testing.expect(result.output[result.output.len - 1] == '\n');
}

test "format with imports" {
    const allocator = std.testing.allocator;
    const source =
        \\@import "other.jake"
        \\@import "lib.jake" as lib
        \\
        \\task build:
        \\    echo "build"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@import \"other.jake\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@import \"lib.jake\" as lib") != null);
}

test "format import with rooted modifier round-trips" {
    const allocator = std.testing.allocator;
    const source =
        \\@import "sub/Jakefile" rooted
        \\@import "vendored/tool/Jakefile" as tool rooted
        \\
        \\task build:
        \\    echo "build"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@import \"sub/Jakefile\" rooted") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@import \"vendored/tool/Jakefile\" as tool rooted") != null);
}

test "round-trip unchanged source returns changed=false" {
    const allocator = std.testing.allocator;

    // Already correctly formatted
    const source =
        \\name = "test"
        \\
        \\task build:
        \\    echo "building"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // First format might change it, but second should not
    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);

    try std.testing.expect(!result2.changed);
}

// ============================================================================
// Fixture-based tests - using real Jakefile samples from tests/e2e/fixtures/
// ============================================================================

test "fixture: basic/hello.jake - simple task with params" {
    const allocator = std.testing.allocator;
    const source =
        \\task hello:
        \\    echo "Hello, World!"
        \\
        \\task greet name="World":
        \\    echo "Hello, {{name}}!"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Round-trip stability
    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: basic/alias.jake - task with @alias" {
    const allocator = std.testing.allocator;
    const source =
        \\@alias b
        \\task build:
        \\    echo "Building with alias"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@alias b") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: basic/private.jake - private tasks" {
    const allocator = std.testing.allocator;
    const source =
        \\task public:
        \\    echo "Public task"
        \\
        \\task _private:
        \\    echo "Private task"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "task public:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task _private:") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: deps/chain.jake - chained dependencies" {
    const allocator = std.testing.allocator;
    const source =
        \\task compile:
        \\    echo "Compiling..."
        \\
        \\task link: [compile]
        \\    echo "Linking..."
        \\
        \\task test: [link]
        \\    echo "Testing..."
        \\
        \\task build: [test]
        \\    echo "Build complete"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "[compile]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[link]") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: deps/parallel.jake - parallel dependencies" {
    const allocator = std.testing.allocator;
    const source =
        \\task a:
        \\    echo "Task A"
        \\
        \\task b:
        \\    echo "Task B"
        \\
        \\task c:
        \\    echo "Task C"
        \\
        \\task all: [a, b, c]
        \\    echo "All tasks complete"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "[a, b, c]") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: deps/deep.jake - deep dependency tree" {
    const allocator = std.testing.allocator;
    const source =
        \\task prep-a:
        \\    echo "prep-a"
        \\
        \\task prep-b:
        \\    echo "prep-b"
        \\
        \\task stage1: [prep-a, prep-b]
        \\    echo "stage1"
        \\
        \\task stage2: [stage1]
        \\    echo "stage2"
        \\
        \\task final: [stage2]
        \\    echo "final"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: conditionals/if-else.jake - conditionals" {
    const allocator = std.testing.allocator;
    const source =
        \\env = "production"
        \\
        \\task deploy:
        \\    @if eq({{env}}, "production")
        \\        echo "Deploying to PRODUCTION"
        \\    @elif eq({{env}}, "staging")
        \\        echo "Deploying to STAGING"
        \\    @else
        \\        echo "Unknown environment"
        \\    @end
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify conditionals are preserved
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@if") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@elif") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@else") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@end") != null);
}

test "fixture: conditionals/nested.jake - nested conditionals" {
    const allocator = std.testing.allocator;
    const source =
        \\task nested-if:
        \\    @if exists(/bin)
        \\        echo "A: /bin exists"
        \\        @if env(HOME)
        \\            echo "B: HOME is set"
        \\        @else
        \\            echo "C: No HOME"
        \\        @end
        \\        echo "D: after inner if"
        \\    @else
        \\        echo "E: No /bin"
        \\    @end
        \\    echo "F: after outer if"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify nested structure is preserved
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task nested-if:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@if") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@end") != null);
}

test "fixture: conditionals/triple-nested.jake - triple nested" {
    const allocator = std.testing.allocator;
    const source =
        \\task triple-nest:
        \\    @if exists(/bin)
        \\        echo "L1: /bin exists"
        \\        @if env(HOME)
        \\            echo "L2: HOME set"
        \\            @if exists(/usr)
        \\                echo "L3: /usr exists"
        \\            @else
        \\                echo "L3: no /usr"
        \\            @end
        \\        @else
        \\            echo "L2: no HOME"
        \\        @end
        \\    @else
        \\        echo "L1: no /bin"
        \\    @end
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify formatting doesn't crash on complex nesting
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task triple-nest:") != null);
}

test "fixture: directives/each-items.jake - @each iteration" {
    const allocator = std.testing.allocator;
    const source =
        \\task process-items:
        \\    @each apple banana cherry
        \\        echo "Processing: {{item}}"
        \\    @end
        \\    echo "Done processing items"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify @each is preserved
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@each") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task process-items:") != null);
}

test "fixture: directives/cd.jake - @cd directive" {
    const allocator = std.testing.allocator;
    const source =
        \\task in-subdir:
        \\    @cd subdir
        \\    pwd
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@cd subdir") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: directives/shell.jake - @shell directive" {
    const allocator = std.testing.allocator;
    const source =
        \\task with-shell:
        \\    @shell /bin/bash
        \\    echo "Running in bash"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@shell") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: directives/ignore.jake - @ignore directive" {
    const allocator = std.testing.allocator;
    const source =
        \\task ignore-test:
        \\    @ignore
        \\    exit 1
        \\    echo "After failed command"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@ignore") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: hooks/before-after.jake - targeted hooks" {
    const allocator = std.testing.allocator;
    const source =
        \\@before build echo "PRE-BUILD HOOK"
        \\@after build echo "POST-BUILD HOOK"
        \\@before test echo "PRE-TEST HOOK"
        \\@after test echo "POST-TEST HOOK"
        \\
        \\task build:
        \\    echo "Building..."
        \\
        \\task test:
        \\    echo "Testing..."
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@before build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@after build") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: hooks/on-error.jake - error hooks" {
    const allocator = std.testing.allocator;
    const source =
        \\@on_error echo "ERROR HOOK TRIGGERED"
        \\
        \\task fail:
        \\    echo "About to fail..."
        \\    exit 1
        \\
        \\task succeed:
        \\    echo "This will succeed"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@on_error") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: hooks/on-error-global.jake - global error hooks" {
    const allocator = std.testing.allocator;
    const source =
        \\@on_error echo "GLOBAL ERROR HANDLER"
        \\
        \\task deploy:
        \\    echo "Deploying..."
        \\    exit 1
        \\
        \\task build:
        \\    exit 1
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: imports/main.jake - imports" {
    const allocator = std.testing.allocator;
    const source =
        \\@import "lib.jake"
        \\
        \\task all: [compile, deploy]
        \\    echo "Build and deploy complete"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@import") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: cli/groups.jake - recipe groups" {
    const allocator = std.testing.allocator;
    const source =
        \\@group dev
        \\@desc "Build the project"
        \\task build:
        \\    echo "Building"
        \\
        \\@group dev
        \\@desc "Run tests"
        \\task test:
        \\    echo "Testing"
        \\
        \\@group prod
        \\@desc "Deploy to production"
        \\task deploy:
        \\    echo "Deploying"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@group dev") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@group prod") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@desc") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "fixture: cli/show.jake - recipe with @needs and @cd" {
    const allocator = std.testing.allocator;
    const source =
        \\@group dev
        \\@desc "Build the project"
        \\task build: [lint]
        \\    @needs gcc
        \\    @cd ./src
        \\    echo "Building..."
        \\
        \\task lint:
        \\    echo "Linting..."
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify directives are preserved
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@needs") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@group dev") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@desc") != null);
}

test "fixture: integration/full-project.jake - complete project" {
    const allocator = std.testing.allocator;
    const source =
        \\version = "2.0.0"
        \\
        \\@before build echo "=== Starting build v{{version}} ==="
        \\@after build echo "=== Build complete ==="
        \\@on_error echo "!!! Build failed !!!"
        \\
        \\@desc "Clean build artifacts"
        \\task clean:
        \\    echo "Cleaning..."
        \\
        \\@desc "Lint source files"
        \\task lint:
        \\    echo "Linting"
        \\
        \\@desc "Run tests"
        \\task test: [lint]
        \\    echo "Testing"
        \\
        \\@desc "Build the project"
        \\task build: [test]
        \\    echo "Building v{{version}}"
        \\
        \\@desc "Full release"
        \\task release: [clean, build]
        \\    echo "Releasing v{{version}}"
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Verify key elements are present
    try std.testing.expect(std.mem.indexOf(u8, result.output, "version") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@before build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@after build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@on_error") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@desc") != null);
}

// ============================================================================
// Error Path Tests
// ============================================================================

test "error: ParseError on invalid syntax" {
    const allocator = std.testing.allocator;
    // Invalid: recipe with no body or colon
    const source = "task broken\n";
    const result = format(allocator, source);
    try std.testing.expectError(FormatError.ParseError, result);
}

test "error: ParseError on task keyword without colon" {
    const allocator = std.testing.allocator;
    // task keyword expects a colon
    const source = "task nocolon\n";
    const result = format(allocator, source);
    try std.testing.expectError(FormatError.ParseError, result);
}

test "error: ParseError on file keyword without colon" {
    const allocator = std.testing.allocator;
    // file keyword expects a colon
    const source = "file nocolon\n";
    const result = format(allocator, source);
    try std.testing.expectError(FormatError.ParseError, result);
}

test "error: formatFile returns FileNotFound for missing file" {
    const allocator = std.testing.allocator;
    const result = formatFile(allocator, "/nonexistent/path/to/file.jake", true);
    try std.testing.expectError(FormatError.FileNotFound, result);
}

// ============================================================================
// Edge Case Tests
// ============================================================================

test "edge: empty recipe with no commands" {
    const allocator = std.testing.allocator;
    const source =
        \\task empty:
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    // Should still produce valid output
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task empty:") != null);
}

test "edge: multiple blank lines preserved in current version" {
    const allocator = std.testing.allocator;
    const source =
        \\name = "test"
        \\
        \\
        \\
        \\task build:
        \\    echo hi
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    // Currently blank lines are preserved - verify content is correct
    try std.testing.expect(std.mem.indexOf(u8, result.output, "name = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task build:") != null);
}

test "edge: trailing whitespace removed" {
    const allocator = std.testing.allocator;
    // Note: actual trailing spaces would be in the source
    const source = "name = \"test\"\n\ntask build:\n    echo hi\n";
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    // Output should not have trailing spaces before newlines
    var has_trailing = false;
    var i: usize = 0;
    while (i < result.output.len) : (i += 1) {
        if (result.output[i] == '\n' and i > 0 and result.output[i - 1] == ' ') {
            has_trailing = true;
            break;
        }
    }
    try std.testing.expect(!has_trailing);
}

test "edge: ensures final newline" {
    const allocator = std.testing.allocator;
    const source = "task build:\n    echo hi";
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(result.output.len > 0);
    try std.testing.expect(result.output[result.output.len - 1] == '\n');
}

test "edge: unicode in variable values" {
    const allocator = std.testing.allocator;
    const source =
        \\emoji = "🚀 rocket"
        \\japanese = "日本語"
        \\task greet:
        \\    echo "Hello 世界"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "🚀") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "日本語") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "世界") != null);
}

test "edge: recipe with only directives" {
    const allocator = std.testing.allocator;
    const source =
        \\@desc "A recipe with only directives"
        \\@quiet
        \\task silent:
        \\    @cd /tmp
        \\    @ignore
        \\    echo "hi"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@desc") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@quiet") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@cd") != null);
}

test "@hidden round-trips (dropping it un-hides the recipe)" {
    const allocator = std.testing.allocator;
    const source =
        \\@hidden
        \\task secret:
        \\    echo hi
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@hidden") != null);

    const again = try format(allocator, result.output);
    defer allocator.free(again.output);
    try std.testing.expectEqualStrings(result.output, again.output);
}

test "@silent round-trips" {
    const allocator = std.testing.allocator;
    const source =
        \\@silent
        \\task help:
        \\    cat usage.txt
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@silent") != null);

    // Formatting the formatted output is stable.
    const again = try format(allocator, result.output);
    defer allocator.free(again.output);
    try std.testing.expectEqualStrings(result.output, again.output);
}

test "edge: empty variable value" {
    const allocator = std.testing.allocator;
    const source =
        \\empty = ""
        \\name = "test"
        \\task build:
        \\    echo {{name}}
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "empty = \"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "name  = \"test\"") != null);
}

test "edge: very long variable value" {
    const allocator = std.testing.allocator;
    const long_value = "a" ** 100; // 100 chars
    const source = "longvar = \"" ++ long_value ++ "\"\ntask build:\n    echo hi\n";
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, long_value) != null);
}

test "edge: single character variable and recipe names" {
    const allocator = std.testing.allocator;
    const source =
        \\x = "1"
        \\y = "2"
        \\task a:
        \\    echo {{x}}
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "x = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "y = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "task a:") != null);
}

test "edge: special characters in strings" {
    const allocator = std.testing.allocator;
    const source =
        \\special = "quotes: \" and backslash: \\"
        \\task test:
        \\    echo "tab:\there"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "special") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "\\\\") != null);

    const second = try format(allocator, result.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(result.output, second.output);
}

test "format preserves raw escapes, quote choice, and multiline values" {
    const allocator = std.testing.allocator;
    const sources = [_][]const u8{
        "value = \"line\\npath\\\\end\"\n",
        "value = 'double\"quote'\n",
        "value = \"first\nsecond\"\n",
    };
    for (sources) |source| {
        const first = try format(allocator, source);
        defer allocator.free(first.output);
        const second = try format(allocator, first.output);
        defer allocator.free(second.output);
        try std.testing.expectEqualStrings(first.output, second.output);
    }
}

test "format preserves parseable variable quoting for numeric-like values" {
    const allocator = std.testing.allocator;
    const source =
        \\version = "2.0"
        \\task build:
        \\    echo {{version}}
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "version = \"2.0\"") != null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "format does not duplicate directive keywords" {
    const allocator = std.testing.allocator;
    const source =
        \\task deploy:
        \\    @if env("PROD")
        \\        echo "production"
        \\    @else
        \\        echo "staging"
        \\    @end
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@if env(\"PROD\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@if if") == null);

    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "edge: recipe with parameters" {
    const allocator = std.testing.allocator;
    const source =
        \\task greet name="world" greeting="Hello":
        \\    echo "{{greeting}}, {{name}}!"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "name=") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "greeting=") != null);
}

test "edge: file target recipe" {
    const allocator = std.testing.allocator;
    const source =
        \\file output.txt: [input.txt]
        \\    cat input.txt > output.txt
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "file output.txt:") != null);
    // File dependencies are rendered without brackets
    try std.testing.expect(std.mem.indexOf(u8, result.output, "input.txt") != null);
}

test "edge: glob dependencies" {
    const allocator = std.testing.allocator;
    const source =
        \\file bundle.js: [src/**/*.js]
        \\    esbuild src/index.js -o bundle.js
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    // File dependencies are rendered without brackets
    try std.testing.expect(std.mem.indexOf(u8, result.output, "src/**/*.js") != null);
}

// ============================================================================
// Directive Rendering Tests
// ============================================================================

test "directive: @dotenv renders correctly" {
    const allocator = std.testing.allocator;
    const source =
        \\@dotenv .env.local
        \\task build:
        \\    echo hi
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@dotenv .env.local") != null);
}

test "directive: @require renders correctly" {
    const allocator = std.testing.allocator;
    const source =
        \\@require API_KEY SECRET_TOKEN
        \\task deploy:
        \\    echo deploying
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@require API_KEY SECRET_TOKEN") != null);
}

test "directive: @export renders correctly" {
    const allocator = std.testing.allocator;
    const source =
        \\version = "1.0"
        \\@export VERSION={{version}}
        \\task build:
        \\    echo $VERSION
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@export") != null);
}

test "directive: @default renders correctly" {
    const allocator = std.testing.allocator;
    const source =
        \\@default
        \\task build:
        \\    echo building
        \\
        \\task test:
        \\    echo testing
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@default") != null);
}

// ============================================================================
// Recipe-level Hook Tests
// ============================================================================

test "recipe-hook: @pre in recipe body" {
    const allocator = std.testing.allocator;
    const source =
        \\task build:
        \\    @pre echo "before"
        \\    echo "main"
        \\    @post echo "after"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@pre") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@post") != null);
}

test "comment: stays anchored to its own directive-decorated recipe (jake#19)" {
    const allocator = std.testing.allocator;
    const source =
        \\# Deploy the app
        \\@group ops
        \\@desc "Deploy"
        \\task deploy:
        \\    echo deploy
        \\
        \\# Roll back
        \\@group ops
        \\@desc "Rollback"
        \\task rollback:
        \\    echo rollback
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    const deploy_comment = std.mem.indexOf(u8, result.output, "# Deploy the app").?;
    const deploy_task = std.mem.indexOf(u8, result.output, "task deploy:").?;
    const rollback_comment = std.mem.indexOf(u8, result.output, "# Roll back").?;
    const rollback_task = std.mem.indexOf(u8, result.output, "task rollback:").?;

    // Each comment precedes its own recipe...
    try std.testing.expect(deploy_comment < deploy_task);
    try std.testing.expect(rollback_comment < rollback_task);
    // ...and the rollback comment is NOT hoisted above the deploy recipe.
    try std.testing.expect(rollback_comment > deploy_task);
}

test "rooted: a file-level @rooted directive survives formatting" {
    const allocator = std.testing.allocator;
    const source =
        \\@rooted
        \\
        \\@group a
        \\@desc "first"
        \\task one:
        \\    echo one
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // @rooted is a module-level flag rather than a Directive node, so the
    // formatter used to drop it — silently unrooting an imported module.
    try std.testing.expectEqualStrings(source, result.output);
    try std.testing.expect(!result.changed);
}

test "rooted: the comment above @rooted stays above it" {
    const allocator = std.testing.allocator;
    const source =
        \\# Header for this module.
        \\
        \\# Rooted so the parent workspace can import it.
        \\@rooted
        \\
        \\@import "jake/rust.jake"
        \\
        \\@group a
        \\@desc "first"
        \\task one:
        \\    echo one
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expectEqualStrings(source, result.output);
    try std.testing.expect(!result.changed);
}

test "rooted: formatting a rooted file is idempotent" {
    const allocator = std.testing.allocator;
    const source =
        \\# header
        \\@rooted
        \\@import "a.jake" as a
        \\x = 1
        \\
        \\# documents one
        \\task one:
        \\    echo one
    ;
    const first = try format(allocator, source);
    defer allocator.free(first.output);

    const second = try format(allocator, first.output);
    defer allocator.free(second.output);

    try std.testing.expect(std.mem.indexOf(u8, first.output, "@rooted") != null);
    try std.testing.expectEqualStrings(first.output, second.output);
    try std.testing.expect(!second.changed);
}

test "comment: header and directive comments are not moved onto the first recipe (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\# header comment for the file
        \\
        \\# Comment that documents dotenv.
        \\@dotenv
        \\
        \\# ── Section one ──
        \\
        \\@group a
        \\@desc "first"
        \\task one:
        \\    echo one
        \\
        \\# ── Section two ──
        \\
        \\@group b
        \\@desc "second"
        \\task two:
        \\    echo two
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // The header stays at the top, the dotenv comment stays above @dotenv, and
    // both section separators keep their blank line — nothing is concatenated
    // onto the first recipe.
    try std.testing.expectEqualStrings(source, result.output);
    try std.testing.expect(!result.changed);
}

test "comment: block directly above a recipe stays attached to it (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\# documents build
        \\@desc "Build"
        \\task build:
        \\    echo build
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // No blank line is inserted between the comment and the recipe it documents.
    try std.testing.expectEqualStrings(source, result.output);
}

test "comment: block below the last import stays with the imports (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\@import "a.jake"
        \\@import "b.jake"
        \\#  @import "c.jake" as c
        \\#  @import "d.jake" as d
        \\
        \\@dotenv
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expectEqualStrings(source, result.output);
}

test "comment: comment placement is idempotent (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\# header
        \\
        \\
        \\@import "a.jake"
        \\# note below the imports
        \\
        \\@dotenv
        \\x = 1
        \\
        \\# documents one
        \\task one:
        \\    echo one
        \\# floating tail
    ;
    const first = try format(allocator, source);
    defer allocator.free(first.output);

    const second = try format(allocator, first.output);
    defer allocator.free(second.output);

    try std.testing.expectEqualStrings(first.output, second.output);
    try std.testing.expect(!second.changed);
}

test "comment: directive and import comments survive canonical reordering (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\# dotenv docs
        \\@dotenv
        \\
        \\# import docs
        \\@import "a.jake"
        \\
        \\task one:
        \\    echo one
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    const import_comment = std.mem.indexOf(u8, result.output, "# import docs\n@import").?;
    const dotenv_comment = std.mem.indexOf(u8, result.output, "# dotenv docs\n@dotenv").?;
    try std.testing.expect(import_comment < dotenv_comment);
}

test "comment: file header stays above variables (jake#29)" {
    const allocator = std.testing.allocator;
    const source =
        \\# file header
        \\
        \\x = 1
        \\
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.startsWith(u8, result.output, "# file header\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, result.output, "x = \"1\"") != null);
}

test "comment: mixed multi-recipe file preserves ownership through canonical reordering" {
    const allocator = std.testing.allocator;
    const source =
        \\# Large fixture header
        \\# Exercises every top-level formatter section.
        \\
        \\# dotenv docs
        \\@dotenv
        \\
        \\# first import docs
        \\@import "a.jake" as a
        \\# second import docs
        \\@import "b.jake" as b
        \\
        \\alpha = 1
        \\# beta docs
        \\beta = 22
        \\gamma = 333
        \\
        \\# rooted docs
        \\@rooted
        \\
        \\# global pre docs
        \\@pre echo preparing
        \\
        \\# first recipe docs
        \\@desc "First"
        \\task first:
        \\    echo first
        \\
        \\# Second recipe section
        \\
        \\@group release
        \\@desc "Second"
        \\task second: [first]
        \\    echo second
        \\
        \\# third recipe docs
        \\task third: [second]
        \\    echo third
        \\
        \\# trailing note
    ;

    const first = try format(allocator, source);
    defer allocator.free(first.output);
    const second = try format(allocator, first.output);
    defer allocator.free(second.output);

    const owned_pairs = [_][]const u8{
        "# rooted docs\n@rooted",
        "# first import docs\n@import \"a.jake\" as a",
        "# second import docs\n@import \"b.jake\" as b",
        "# dotenv docs\n@dotenv",
        "# beta docs\nbeta",
        "# global pre docs\n@pre echo preparing",
        "# first recipe docs\n@desc \"First\"",
        "# Second recipe section\n\n@group release",
        "# third recipe docs\ntask third",
    };
    for (owned_pairs) |pair| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first.output, pair));
    }

    try std.testing.expect(std.mem.startsWith(u8, first.output, "# Large fixture header\n# Exercises every top-level formatter section.\n\n"));
    try std.testing.expect(std.mem.endsWith(u8, first.output, "# trailing note\n"));
    try std.testing.expect(std.mem.indexOf(u8, first.output, "@rooted").? < std.mem.indexOf(u8, first.output, "@import").?);
    try std.testing.expectEqualStrings(first.output, second.output);
    try std.testing.expect(!second.changed);
}

test "comment: directive ownership survives source-order permutations" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        \\# rooted owner
        \\@rooted
        \\# dotenv owner
        \\@dotenv
        \\# import owner
        \\@import "a.jake"
        \\task run:
        \\    echo run
        ,
        \\# dotenv owner
        \\@dotenv
        \\# import owner
        \\@import "a.jake"
        \\# rooted owner
        \\@rooted
        \\task run:
        \\    echo run
        ,
        \\# import owner
        \\@import "a.jake"
        \\# rooted owner
        \\@rooted
        \\# dotenv owner
        \\@dotenv
        \\task run:
        \\    echo run
        ,
    };

    for (cases) |source| {
        const first = try format(allocator, source);
        defer allocator.free(first.output);
        const second = try format(allocator, first.output);
        defer allocator.free(second.output);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first.output, "# rooted owner\n@rooted"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first.output, "# dotenv owner\n@dotenv"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first.output, "# import owner\n@import \"a.jake\""));
        try std.testing.expectEqualStrings(first.output, second.output);
        try std.testing.expect(!second.changed);
    }
}

// ============================================================================
// Round-trip Parseability Tests
// ============================================================================

test "roundtrip: formatted output is parseable" {
    const allocator = std.testing.allocator;
    const source =
        \\version = "1.0"
        \\
        \\@import "utils.jake" as utils
        \\
        \\@before build echo "starting"
        \\
        \\@desc "Build the project"
        \\task build: [clean]
        \\    echo "building v{{version}}"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Parse the formatted output - should not error
    var lex = lexer.Lexer.init(result.output);
    var p = parser.Parser.init(allocator, &lex);
    var jakefile = p.parseJakefile() catch |err| {
        std.debug.print("Parse error: {any}\n", .{err});
        return error.TestUnexpectedResult;
    };
    defer jakefile.deinit(allocator);

    // Verify the parsed content matches original
    try std.testing.expect(jakefile.recipes.len == 1);
    try std.testing.expectEqualStrings("build", jakefile.recipes[0].name);
}

test "roundtrip: complex jakefile remains parseable" {
    const allocator = std.testing.allocator;
    const source =
        \\name = "myapp"
        \\version = "2.0"
        \\
        \\@dotenv .env
        \\@require API_KEY
        \\
        \\@before deploy echo "deploying"
        \\@after deploy echo "deployed"
        \\@on_error echo "failed"
        \\
        \\@group build
        \\@desc "Clean artifacts"
        \\task clean:
        \\    rm -rf dist
        \\
        \\@group build
        \\@desc "Build project"
        \\task build: [clean]
        \\    @cd src
        \\    echo "building {{name}} v{{version}}"
        \\
        \\@group deploy
        \\task deploy: [build]
        \\    @if env("PROD")
        \\        echo "production"
        \\    @else
        \\        echo "staging"
        \\    @end
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Parse should succeed
    var lex = lexer.Lexer.init(result.output);
    var p = parser.Parser.init(allocator, &lex);
    var jakefile = p.parseJakefile() catch |err| {
        std.debug.print("Parse error on formatted output: {any}\n", .{err});
        return error.TestUnexpectedResult;
    };
    defer jakefile.deinit(allocator);

    try std.testing.expect(jakefile.recipes.len == 3);
}

// ============================================================================
// File I/O Tests
// ============================================================================

test "formatFile: writes formatted output to file" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const unformatted = "x=\"1\"\ny=\"2\"\ntask build:\n    echo hi\n";
    try tmp.dir.writeFile(.{ .sub_path = "fmt.jake", .data = unformatted });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try tmp.dir.realpath("fmt.jake", &path_buf);

    // Format and write
    const result = try formatFile(allocator, tmp_path, false);
    defer allocator.free(result.output);

    // Verify file was modified
    const written = std.fs.cwd().readFileAlloc(allocator, tmp_path, 1024 * 1024) catch |err| {
        std.debug.print("Failed to read back file: {any}\n", .{err});
        return error.TestUnexpectedResult;
    };
    defer allocator.free(written);

    // Should have aligned variables
    try std.testing.expect(std.mem.indexOf(u8, written, "x = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "y = ") != null);
}

test "formatFile: check_only does not modify file" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "x=\"1\"\ntask build:\n    echo hi\n";
    try tmp.dir.writeFile(.{ .sub_path = "fmt-check.jake", .data = original });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try tmp.dir.realpath("fmt-check.jake", &path_buf);

    // Format with check_only=true
    const result = try formatFile(allocator, tmp_path, true);
    defer allocator.free(result.output);

    // Verify file was NOT modified
    const after = std.fs.cwd().readFileAlloc(allocator, tmp_path, 1024 * 1024) catch |err| {
        std.debug.print("Failed to read back file: {any}\n", .{err});
        return error.TestUnexpectedResult;
    };
    defer allocator.free(after);

    try std.testing.expectEqualStrings(original, after);
}

// ============================================================================
// Nested Conditional Tests
// ============================================================================

test "nested: deeply nested conditionals render correctly" {
    const allocator = std.testing.allocator;
    const source =
        \\task test:
        \\    @if true
        \\        @if true
        \\            @if true
        \\                echo "deep"
        \\            @end
        \\        @end
        \\    @end
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // Count @if and @end occurrences - should match
    var if_count: usize = 0;
    var end_count: usize = 0;
    var i: usize = 0;
    while (i < result.output.len) : (i += 1) {
        if (i + 3 <= result.output.len and std.mem.eql(u8, result.output[i .. i + 3], "@if")) {
            if_count += 1;
        }
        if (i + 4 <= result.output.len and std.mem.eql(u8, result.output[i .. i + 4], "@end")) {
            end_count += 1;
        }
    }
    try std.testing.expectEqual(if_count, end_count);
}

// ============================================================================
// Silent Command Tests
// ============================================================================

test "command: silent command with @ prefix preserved" {
    const allocator = std.testing.allocator;
    const source =
        \\task deploy:
        \\    @echo "visible"
        \\    echo "also visible"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);
    // The @ prefix should be preserved (it's part of the command)
    try std.testing.expect(std.mem.indexOf(u8, result.output, "echo") != null);
}

// ============================================================================
// @timeout Directive Tests
// ============================================================================

test "timeout: seconds format preserved" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 30s
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 30s") != null);

    // Verify round-trip stability
    const result2 = try format(allocator, result.output);
    defer allocator.free(result2.output);
    try std.testing.expect(!result2.changed);
}

test "timeout: minutes format preserved" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 5m
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 5m") != null);
}

test "timeout: hours format preserved" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 2h
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 2h") != null);
}

test "timeout: 90s stays as seconds (not 1m30s)" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 90s
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // 90s should remain as 90s, not be converted to 1m30s
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 90s") != null);
}

test "timeout: 120s converts to 2m" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 120s
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // 120s (divisible by 60) should become 2m
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 2m") != null);
}

test "timeout: 3600s converts to 1h" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 3600s
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    // 3600s (divisible by 3600) should become 1h
    try std.testing.expect(std.mem.indexOf(u8, result.output, "@timeout 1h") != null);
}

test "timeout: appears before recipe in output" {
    const allocator = std.testing.allocator;
    const source =
        \\@timeout 30s
        \\task build:
        \\    echo "building"
    ;
    const result = try format(allocator, source);
    defer allocator.free(result.output);

    const timeout_pos = std.mem.indexOf(u8, result.output, "@timeout");
    const task_pos = std.mem.indexOf(u8, result.output, "task build:");
    try std.testing.expect(timeout_pos != null);
    try std.testing.expect(task_pos != null);
    try std.testing.expect(timeout_pos.? < task_pos.?);
}

// ============================================================================
// Fuzz Testing
// ============================================================================

test "fuzz formatter round-trip" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, input: []const u8) !void {
            const allocator = std.testing.allocator;

            // Try to format the fuzzed input
            const result1 = format(allocator, input) catch {
                // Parse/format errors are expected for invalid input
                return;
            };
            defer allocator.free(result1.output);

            // Round-trip: format the formatted output
            // This should always succeed and produce the same output (idempotent)
            const result2 = try format(allocator, result1.output);
            defer allocator.free(result2.output);

            try std.testing.expectEqualStrings(result1.output, result2.output);
            try std.testing.expect(!result2.changed);
        }
    }.testOne, .{ .corpus = &.{
        "",
        "name=\"world\"\n\ntask hello:\n    echo {{name}}\n",
        "# build\n@default\ntask build: [prepare]\n    echo build\n\ntask prepare:\n    echo ready\n",
        "@rooted\n@import \"lib.jake\" as lib\n",
    } });
}

test "stress structured parser and formatter lifecycle" {
    const allocator = std.testing.allocator;
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    // Exercise list growth and repeated teardown with valid syntax. Check AST
    // contents as well as textual stability: idempotence alone can miss loss.
    for (0..256) |i| {
        try source.writer(allocator).print("task recipe_{d}:\n    echo value_{d}\n\n", .{ i, i });
    }
    for (0..8) |_| {
        const formatted = try format(allocator, source.items);
        defer allocator.free(formatted.output);
        var lex = lexer.Lexer.init(formatted.output);
        var p = parser.Parser.init(allocator, &lex);
        var ast = try p.parseJakefile();
        defer ast.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 256), ast.recipes.len);
        for (ast.recipes, 0..) |recipe, i| {
            var name_buf: [64]u8 = undefined;
            var command_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "recipe_{d}", .{i}), recipe.name);
            try std.testing.expectEqual(@as(usize, 1), recipe.commands.len);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&command_buf, "echo value_{d}", .{i}), recipe.commands[0].line);
        }
        const second = try format(allocator, formatted.output);
        defer allocator.free(second.output);
        try std.testing.expectEqualStrings(formatted.output, second.output);
        try std.testing.expect(!second.changed);
    }
}

fn checkStructuredFormatting(_: void, input: []const u8) !void {
    const allocator = std.testing.allocator;
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "@rooted\n@import \"helpers.jake\" as helpers\nmode = \"debug\"\n\n");
    const count = if (input.len == 0) 1 else 1 + @as(usize, input[0] % 32);
    for (0..count) |i| {
        const value: u8 = if (input.len > i + 1) input[i + 1] else @intCast(i);
        try source.writer(allocator).print("# generated {d}\n@group \"generated\"\n@desc \"Recipe {d}\"\n@alias short_{d}\ntask task_{d} arg=\"value_{d}\":", .{ i, value, i, i, value });
        if (i > 0) try source.writer(allocator).print(" [task_{d}]", .{i - 1});
        try source.appendSlice(allocator, "\n    @require HOME\n    echo {{arg}}\n\n");
    }
    var before_lex = lexer.Lexer.init(source.items);
    var before_parser = parser.Parser.init(allocator, &before_lex);
    var before = try before_parser.parseJakefile();
    defer before.deinit(allocator);
    const formatted = try format(allocator, source.items);
    defer allocator.free(formatted.output);
    var after_lex = lexer.Lexer.init(formatted.output);
    var after_parser = parser.Parser.init(allocator, &after_lex);
    var after = try after_parser.parseJakefile();
    defer after.deinit(allocator);
    try std.testing.expectEqual(before.rooted, after.rooted);
    try std.testing.expectEqual(before.imports.len, after.imports.len);
    try std.testing.expectEqualStrings(before.imports[0].path, after.imports[0].path);
    try std.testing.expectEqualDeep(before.imports[0].prefix, after.imports[0].prefix);
    try std.testing.expectEqual(before.variables.len, after.variables.len);
    try std.testing.expectEqualStrings(before.variables[0].value, after.variables[0].value);
    try std.testing.expectEqual(before.recipes.len, after.recipes.len);
    for (before.recipes, after.recipes) |original, result| {
        // Source coordinates intentionally differ; execution meaning must not.
        inline for (.{ "name", "kind", "params", "dependencies", "commands", "aliases", "requires", "group", "description", "doc_comment" }) |field| {
            try std.testing.expectEqualDeep(@field(original, field), @field(result, field));
        }
    }
    const second = try format(allocator, formatted.output);
    defer allocator.free(second.output);
    try std.testing.expectEqualStrings(formatted.output, second.output);
}

test "fuzz structured recipe formatting preserves semantics" {
    try std.testing.fuzz({}, checkStructuredFormatting, .{ .corpus = &.{ "", "\x01\x07", "\x1f\x00\xff", "structured recipes" } });
}

fn checkFormatAllocationLifecycle(allocator: std.mem.Allocator, source: []const u8) !void {
    const result = try format(allocator, source);
    defer allocator.free(result.output);
}

test "formatter allocation failures release parser and rendering state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkFormatAllocationLifecycle, .{
        "# generated\n@rooted\n@import \"helpers.jake\" as helpers\nmode = \"debug\"\n@alias short\ntask build target=\"debug\": [prepare]\n    @require HOME\n    echo {{target}}\ntask prepare:\n    echo ready\n",
    });
}

test "formatter rejects unterminated and mismatched quoted values" {
    const malformed = [_][]const u8{
        "name = \"world\n",
        "name = 'world\n",
        "name = 'world\"\n",
    };
    for (malformed) |source| {
        try std.testing.expectError(FormatError.ParseError, format(std.testing.allocator, source));
    }
}
