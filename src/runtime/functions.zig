//! Built-in functions for variable expansion (uppercase, basename, etc.).

const std = @import("std");
const builtin = @import("builtin");
const system = @import("../util/system.zig");

pub const FunctionError = error{
    UnknownFunction,
    InvalidArguments,
    OutOfMemory,
};

/// Evaluate a function call like "uppercase(value)" or "dirname(/path/to/file)"
pub fn evaluate(allocator: std.mem.Allocator, call: []const u8, variables: *const std.StringHashMap([]const u8)) FunctionError![]const u8 {
    // Parse function name and arguments
    const paren_start = std.mem.indexOfScalar(u8, call, '(') orelse return FunctionError.InvalidArguments;
    const paren_end = std.mem.lastIndexOfScalar(u8, call, ')') orelse return FunctionError.InvalidArguments;
    if (paren_end <= paren_start) return FunctionError.InvalidArguments;

    const func_name = std.mem.trim(u8, call[0..paren_start], " \t");
    const args_str = call[paren_start + 1 .. paren_end];

    // Resolve variable references in args
    const arg = resolveArg(args_str, variables);

    // Dispatch to function implementation
    if (std.mem.eql(u8, func_name, "uppercase")) {
        return uppercase(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "lowercase")) {
        return lowercase(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "trim")) {
        return trim(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "dirname")) {
        return dirname(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "basename")) {
        return basename(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "extension")) {
        return extension(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "without_extension")) {
        return withoutExtension(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "without_extensions")) {
        return withoutExtensions(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "absolute_path")) {
        return absolutePath(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "home")) {
        return home(allocator);
    } else if (std.mem.eql(u8, func_name, "local_bin")) {
        return localBin(allocator, arg);
    } else if (std.mem.eql(u8, func_name, "shell_config")) {
        return shellConfig(allocator);
    } else if (std.mem.eql(u8, func_name, "launch")) {
        return launch(allocator, arg);
    }

    return FunctionError.UnknownFunction;
}

fn resolveArg(arg: []const u8, variables: *const std.StringHashMap([]const u8)) []const u8 {
    const trimmed = std.mem.trim(u8, arg, " \t");
    // Preserve inner whitespace and treat quoted arguments as strict literals.
    if (trimmed.len >= 2 and
        ((trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') or
            (trimmed[0] == '\'' and trimmed[trimmed.len - 1] == '\'')))
    {
        return trimmed[1 .. trimmed.len - 1];
    }
    if (variables.get(trimmed)) |value| {
        return value;
    }
    return trimmed;
}

fn uppercase(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const result = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        result[i] = std.ascii.toUpper(c);
    }
    return result;
}

fn lowercase(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const result = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        result[i] = std.ascii.toLower(c);
    }
    return result;
}

fn trim(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\n\r");
    return try allocator.dupe(u8, trimmed);
}

fn dirname(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.dirname(path)) |dir| {
        return try allocator.dupe(u8, dir);
    }
    // Handle special cases where Zig's dirname returns null
    // but POSIX behavior expects a specific result
    if (path.len > 0 and path[0] == '/') {
        // dirname("/") should return "/" (POSIX behavior)
        return try allocator.dupe(u8, "/");
    }
    return try allocator.dupe(u8, ".");
}

fn basename(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const base = std.fs.path.basename(path);
    return try allocator.dupe(u8, base);
}

fn extension(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const ext = std.fs.path.extension(path);
    return try allocator.dupe(u8, ext);
}

fn withoutExtension(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const stem = std.fs.path.stem(path);
    if (std.fs.path.dirname(path)) |dir| {
        return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, stem });
    }
    return try allocator.dupe(u8, stem);
}

/// Remove ALL extensions from a path (e.g., "file.tar.gz" -> "file")
fn withoutExtensions(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const base = std.fs.path.basename(path);

    // Handle dotfiles: if name starts with '.', preserve it
    // e.g., ".bashrc" -> ".bashrc", ".hidden.txt" -> ".hidden"
    var name_start: usize = 0;
    if (base.len > 0 and base[0] == '.') {
        name_start = 1;
    }

    // Find first dot after potential leading dot (the start of extensions)
    var first_ext_pos: ?usize = null;
    for (base[name_start..], name_start..) |c, i| {
        if (c == '.') {
            first_ext_pos = i;
            break;
        }
    }

    const stem = if (first_ext_pos) |pos| base[0..pos] else base;

    if (std.fs.path.dirname(path)) |dir| {
        return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, stem });
    }
    return try allocator.dupe(u8, stem);
}

fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cwd = std.fs.cwd();
    const abs = cwd.realpathAlloc(allocator, path) catch {
        // If path doesn't exist, join with cwd
        const cwd_path = cwd.realpathAlloc(allocator, ".") catch return FunctionError.OutOfMemory;
        defer allocator.free(cwd_path);
        return try std.fs.path.join(allocator, &[_][]const u8{ cwd_path, path });
    };
    return abs;
}

fn home(allocator: std.mem.Allocator) FunctionError![]const u8 {
    const home_dir = try system.currentHomeDirOwned(allocator) orelse return FunctionError.InvalidArguments;
    return home_dir;
}

fn localBin(allocator: std.mem.Allocator, name: []const u8) FunctionError![]const u8 {
    const home_dir = try system.currentHomeDirOwned(allocator) orelse return FunctionError.InvalidArguments;
    defer allocator.free(home_dir);

    const relative_path = std.fmt.allocPrint(allocator, ".local/bin/{s}", .{name}) catch return FunctionError.OutOfMemory;
    defer allocator.free(relative_path);

    return system.joinHomeRelativeOwned(allocator, home_dir, relative_path) catch return FunctionError.OutOfMemory;
}

fn shellConfig(allocator: std.mem.Allocator) FunctionError![]const u8 {
    const path = try system.currentShellConfigPathOwned(allocator) orelse return FunctionError.InvalidArguments;
    return path;
}

/// launch(target) - Returns the platform-specific command for opening files/URLs.
/// Shell-quotes `target` when it contains whitespace or shell metacharacters so
/// query strings (`&`, `?`) and spaces don't break or inject commands.
fn launch(allocator: std.mem.Allocator, target: []const u8) FunctionError![]const u8 {
    const quoted = shellQuoteTarget(allocator, target, builtin.os.tag) catch return FunctionError.OutOfMemory;
    defer allocator.free(quoted);

    return switch (builtin.os.tag) {
        .macos => std.fmt.allocPrint(allocator, "open {s}", .{quoted}),
        .linux => std.fmt.allocPrint(allocator, "xdg-open {s}", .{quoted}),
        .windows => std.fmt.allocPrint(allocator, "cmd /c start \"\" {s}", .{quoted}),
        else => return FunctionError.InvalidArguments,
    } catch return FunctionError.OutOfMemory;
}

fn isSafeBareLaunchTarget(target: []const u8) bool {
    if (target.len == 0) return false;
    for (target) |c| {
        const safe = std.ascii.isAlphanumeric(c) or
            c == '.' or c == '_' or c == '/' or c == ':' or c == '-' or c == '@' or c == '+';
        if (!safe) return false;
    }
    return true;
}

fn shellQuoteTarget(allocator: std.mem.Allocator, target: []const u8, os_tag: std.Target.Os.Tag) ![]u8 {
    if (isSafeBareLaunchTarget(target)) {
        return allocator.dupe(u8, target);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    if (os_tag == .windows) {
        try out.append(allocator, '"');
        for (target) |c| {
            if (c == '"' or c == '%' or c == '\r' or c == '\n') continue;
            try out.append(allocator, c);
        }
        try out.append(allocator, '"');
    } else {
        try out.append(allocator, '\'');
        for (target) |c| {
            if (c == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, c);
            }
        }
        try out.append(allocator, '\'');
    }
    return out.toOwnedSlice(allocator);
}

// Tests
test "uppercase function" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "uppercase(hello)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("HELLO", result);
}

test "lowercase function" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "lowercase(HELLO)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "dirname function" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "dirname(/path/to/file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/path/to", result);
}

test "basename function" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "basename(/path/to/file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("file.txt", result);
}

test "extension function" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "extension(file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(".txt", result);
}

test "function with variable" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("name", "world");

    const result = try evaluate(allocator, "uppercase(name)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("WORLD", result);
}

test "home function returns non-empty path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "home()", &vars);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
}

test "home function returns absolute path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "home()", &vars);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
    if (builtin.os.tag == .windows) {
        try std.testing.expect((result.len >= 3 and std.ascii.isAlphabetic(result[0]) and result[1] == ':' and (result[2] == '\\' or result[2] == '/')) or
            std.mem.startsWith(u8, result, "\\\\") or
            std.mem.startsWith(u8, result, "//"));
    } else {
        try std.testing.expect(result[0] == '/');
    }
}

test "home function matches HOME env" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "home()", &vars);
    defer allocator.free(result);
    const expected = try system.currentHomeDirOwned(allocator);
    defer if (expected) |value| allocator.free(value);
    try std.testing.expect(expected != null);
    try std.testing.expectEqualStrings(expected.?, result);
}

test "local_bin function with simple name" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "local_bin(jake)", &vars);
    defer allocator.free(result);
    try std.testing.expect(std.mem.endsWith(u8, result, "/.local/bin/jake") or std.mem.endsWith(u8, result, "\\.local\\bin\\jake"));
}

test "local_bin function with quoted name" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "local_bin(\"myapp\")", &vars);
    defer allocator.free(result);
    try std.testing.expect(std.mem.endsWith(u8, result, "/.local/bin/myapp") or std.mem.endsWith(u8, result, "\\.local\\bin\\myapp"));
}

test "local_bin function starts with home" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "local_bin(test)", &vars);
    defer allocator.free(result);
    const home_dir = try system.currentHomeDirOwned(allocator);
    defer if (home_dir) |value| allocator.free(value);
    try std.testing.expect(home_dir != null);
    try std.testing.expect(std.mem.startsWith(u8, result, home_dir.?));
}

test "local_bin function with variable" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("binary", "custom-tool");

    const result = try evaluate(allocator, "local_bin(binary)", &vars);
    defer allocator.free(result);
    try std.testing.expect(std.mem.endsWith(u8, result, "/.local/bin/custom-tool") or std.mem.endsWith(u8, result, "\\.local\\bin\\custom-tool"));
}

test "shell_config function returns non-empty path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "shell_config()", &vars);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
}

test "shell_config function starts with home" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "shell_config()", &vars);
    defer allocator.free(result);
    const home_dir = try system.currentHomeDirOwned(allocator);
    defer if (home_dir) |value| allocator.free(value);
    try std.testing.expect(home_dir != null);
    try std.testing.expect(std.mem.startsWith(u8, result, home_dir.?));
}

test "shell_config function returns valid config file" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "shell_config()", &vars);
    defer allocator.free(result);

    // Should end with one of the known config files
    const valid_endings = [_][]const u8{
        ".bashrc",
        ".zshrc",
        ".profile",
        ".kshrc",
        ".cshrc",
        ".tcshrc",
        "config.fish",
        "Microsoft.PowerShell_profile.ps1",
    };

    var found_match = false;
    for (valid_endings) |ending| {
        if (std.mem.endsWith(u8, result, ending)) {
            found_match = true;
            break;
        }
    }
    try std.testing.expect(found_match);
}

// ============================================================================
// trim() tests
// ============================================================================

test "trim removes leading and trailing whitespace" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "trim(  hello  )", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "trim removes tabs and newlines" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("text", "\t\nhello\r\n");

    const result = try evaluate(allocator, "trim(text)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "trim with already trimmed string" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "trim(hello)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

// ============================================================================
// without_extension() tests
// ============================================================================

test "without_extension removes extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extension(file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("file", result);
}

test "without_extension with path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extension(/path/to/file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/file", result);
}

test "without_extension with double extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extension(archive.tar.gz)", &vars);
    defer allocator.free(result);
    // Should remove only the last extension
    try std.testing.expectEqualStrings("archive.tar", result);
}

test "without_extension no extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extension(Makefile)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Makefile", result);
}

// ============================================================================
// without_extensions() - strips ALL extensions
// ============================================================================

test "without_extensions removes all extensions" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(archive.tar.gz)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("archive", result);
}

test "without_extensions with single extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("file", result);
}

test "without_extensions preserves dotfile name" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(.bashrc)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(".bashrc", result);
}

test "without_extensions dotfile with extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(.hidden.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(".hidden", result);
}

test "without_extensions with path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(/path/to/file.tar.gz)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/path/to/file", result);
}

test "without_extensions no extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(Makefile)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Makefile", result);
}

test "without_extensions with multiple dots in filename" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    // Should strip from first dot (after any leading dot for dotfiles)
    const result = try evaluate(allocator, "without_extensions(jquery.min.js)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("jquery", result);
}

test "without_extensions deeply nested path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(/a/b/c/d/file.backup.sql.gz)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/a/b/c/d/file", result);
}

test "without_extensions just a dotfile in path" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "without_extensions(/home/user/.gitignore)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/home/user/.gitignore", result);
}

// ============================================================================
// extension() edge cases
// ============================================================================

test "extension with no extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "extension(Makefile)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "extension with double extension" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "extension(archive.tar.gz)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(".gz", result);
}

// ============================================================================
// Error handling tests
// ============================================================================

test "launch function returns platform command with target" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "launch(http://example.com)", &vars);
    defer allocator.free(result);

    // Verify it returns the full command for the current platform
    const expected = switch (builtin.os.tag) {
        .macos => "open http://example.com",
        .linux => "xdg-open http://example.com",
        .windows => "cmd /c start \"\" http://example.com",
        else => unreachable,
    };
    try std.testing.expectEqualStrings(expected, result);
}

test "unknown function returns error" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = evaluate(allocator, "nonexistent(arg)", &vars);
    try std.testing.expectError(FunctionError.UnknownFunction, result);
}

test "function with missing parenthesis returns error" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = evaluate(allocator, "uppercase(hello", &vars);
    try std.testing.expectError(FunctionError.InvalidArguments, result);
}

test "function with no opening paren returns error" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = evaluate(allocator, "uppercase hello)", &vars);
    try std.testing.expectError(FunctionError.InvalidArguments, result);
}

// ============================================================================
// Path function edge cases (from TODO.md test gaps)
// ============================================================================

test "dirname of root returns root" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "dirname(/)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/", result);
}

test "dirname of bare filename returns dot" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "dirname(file.txt)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(".", result);
}

test "basename of trailing slash directory" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "basename(dir/)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("dir", result);
}

test "basename of empty string" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "basename()", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "basename of root" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "basename(/)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "extension of dotfile returns empty" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "extension(.bashrc)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "extension of file without extension returns empty" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "extension(README)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

// ============================================================================
// String function edge cases (from TODO.md test gaps)
// ============================================================================

test "uppercase preserves non-ASCII as-is" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    // Non-ASCII characters pass through unchanged (std.ascii.toUpper only affects a-z)
    const result = try evaluate(allocator, "uppercase(café)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("CAFé", result);
}

test "trim of all whitespace returns empty" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("spaces", "   ");

    const result = try evaluate(allocator, "trim(spaces)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "lowercase preserves numbers and symbols" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "lowercase(Hello123!)", &vars);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello123!", result);
}

// --- Fuzz Testing ---

test "fuzz function evaluation" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, input: []const u8) !void {
            const allocator = std.testing.allocator;

            var vars = std.StringHashMap([]const u8).init(allocator);
            defer vars.deinit();

            // Add some test variables for the fuzzer to potentially reference
            vars.put("name", "testvalue") catch return;
            vars.put("path", "/test/path/file.txt") catch return;

            // Evaluate the fuzzed function call - errors are expected for invalid inputs
            if (evaluate(allocator, input, &vars)) |result| {
                allocator.free(result);
            } else |_| {
                // Expected for invalid inputs
            }
        }
    }.testOne, .{});
}

test "function evaluation validates delimiter ordering" {
    var variables = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer variables.deinit();
    try std.testing.expectError(FunctionError.InvalidArguments, evaluate(std.testing.allocator, ")uppercase(", &variables));
}

test "quoted arguments preserve inner whitespace and stay literal" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("name", "expanded");

    const r1 = try evaluate(allocator, "uppercase(\" hi \")", &vars);
    defer allocator.free(r1);
    try std.testing.expectEqualStrings(" HI ", r1);

    const r2 = try evaluate(allocator, "uppercase(\"name\")", &vars);
    defer allocator.free(r2);
    try std.testing.expectEqualStrings("NAME", r2);

    const r3 = try evaluate(allocator, "trim(\"  hello  \")", &vars);
    defer allocator.free(r3);
    try std.testing.expectEqualStrings("hello", r3);
}

test "launch quotes URLs with metacharacters and spaces" {
    const allocator = std.testing.allocator;
    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();

    const result = try evaluate(allocator, "launch(\"https://example.com/?a=1&b=2\")", &vars);
    defer allocator.free(result);
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings("open 'https://example.com/?a=1&b=2'", result);
    } else if (builtin.os.tag == .linux) {
        try std.testing.expectEqualStrings("xdg-open 'https://example.com/?a=1&b=2'", result);
    } else if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("cmd /c start \"\" \"https://example.com/?a=1&b=2\"", result);
    }
}
