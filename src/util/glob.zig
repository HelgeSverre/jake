//! Glob pattern matching (*, **, ?, [abc]).
//!
//! Supports:
// - * matches any characters except /
// - ** matches any characters including / (recursive)
// - ? matches a single character (except /)
// - [abc] matches any character in the set
// - [a-z] matches any character in the range
// - [!abc] or [^abc] matches any character not in the set

const std = @import("std");

/// Glob pattern matcher and file expander
pub const Glob = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,

    pub fn init(allocator: std.mem.Allocator, pattern: []const u8) Glob {
        return .{
            .allocator = allocator,
            .pattern = pattern,
        };
    }

    /// Expand the glob pattern to a list of matching file paths
    pub fn expand(self: *Glob) ![][]const u8 {
        return expandGlob(self.allocator, self.pattern);
    }
};

/// Check if a path matches a glob pattern in O(P * S) time without exponential backtracking.
pub fn match(pattern: []const u8, path: []const u8) bool {
    const row_len = path.len + 1;
    var stack_cur: [4097]bool = undefined;
    var stack_next: [4097]bool = undefined;

    var heap_buf: ?[]bool = null;
    defer if (heap_buf) |buf| std.heap.page_allocator.free(buf);

    var cur: []bool = undefined;
    var next: []bool = undefined;
    if (row_len <= stack_cur.len) {
        cur = stack_cur[0..row_len];
        next = stack_next[0..row_len];
    } else {
        const buf = std.heap.page_allocator.alloc(bool, row_len * 2) catch return false;
        heap_buf = buf;
        cur = buf[0..row_len];
        next = buf[row_len .. row_len * 2];
    }

    @memset(cur, false);
    cur[0] = true;

    var p_idx: usize = 0;
    while (p_idx < pattern.len) {
        @memset(next, false);

        if (pattern[p_idx] == '*') {
            if (p_idx + 1 < pattern.len and pattern[p_idx + 1] == '*') {
                // ** matches zero or more of any character (including '/')
                p_idx += 2;
                if (p_idx < pattern.len and pattern[p_idx] == '/') {
                    p_idx += 1;
                }
                next[0] = cur[0];
                var j: usize = 1;
                while (j < row_len) : (j += 1) {
                    next[j] = cur[j] or next[j - 1];
                }
            } else {
                // * matches zero or more non-'/' characters
                p_idx += 1;
                next[0] = cur[0];
                var j: usize = 1;
                while (j < row_len) : (j += 1) {
                    next[j] = cur[j] or (path[j - 1] != '/' and next[j - 1]);
                }
            }
        } else if (pattern[p_idx] == '?') {
            p_idx += 1;
            var j: usize = 1;
            while (j < row_len) : (j += 1) {
                next[j] = cur[j - 1] and path[j - 1] != '/';
            }
        } else if (pattern[p_idx] == '[') {
            const end_idx = charClassEndIdx(pattern, p_idx);
            var j: usize = 1;
            while (j < row_len) : (j += 1) {
                if (cur[j - 1] and path[j - 1] != '/') {
                    if (matchCharClass(pattern, p_idx, path[j - 1]).matched) {
                        next[j] = true;
                    }
                }
            }
            p_idx = end_idx;
        } else {
            const expected = pattern[p_idx];
            p_idx += 1;
            var j: usize = 1;
            while (j < row_len) : (j += 1) {
                next[j] = cur[j - 1] and path[j - 1] == expected;
            }
        }

        const tmp = cur;
        cur = next;
        next = tmp;
    }

    return cur[path.len];
}

fn charClassEndIdx(pattern: []const u8, start: usize) usize {
    var idx = start + 1;
    if (idx < pattern.len and (pattern[idx] == '!' or pattern[idx] == '^')) idx += 1;
    if (idx < pattern.len and pattern[idx] == ']') idx += 1;
    while (idx < pattern.len and pattern[idx] != ']') : (idx += 1) {}
    if (idx < pattern.len and pattern[idx] == ']') idx += 1;
    return idx;
}

const CharClassResult = struct {
    matched: bool,
    end_idx: usize,
};

fn matchCharClass(pattern: []const u8, start: usize, char: u8) CharClassResult {
    var idx = start + 1; // Skip opening [
    var negated = false;
    var matched = false;

    // Check for negation
    if (idx < pattern.len and (pattern[idx] == '!' or pattern[idx] == '^')) {
        negated = true;
        idx += 1;
    }

    // Handle ] as first character (literal)
    if (idx < pattern.len and pattern[idx] == ']') {
        if (char == ']') matched = true;
        idx += 1;
    }

    while (idx < pattern.len and pattern[idx] != ']') {
        // Check for range
        if (idx + 2 < pattern.len and pattern[idx + 1] == '-' and pattern[idx + 2] != ']') {
            const range_start = pattern[idx];
            const range_end = pattern[idx + 2];
            if (char >= range_start and char <= range_end) {
                matched = true;
            }
            idx += 3;
        } else {
            if (pattern[idx] == char) {
                matched = true;
            }
            idx += 1;
        }
    }

    // Skip closing ]
    if (idx < pattern.len and pattern[idx] == ']') {
        idx += 1;
    }

    return .{
        .matched = if (negated) !matched else matched,
        .end_idx = idx,
    };
}

/// Expand a glob pattern to a list of matching file paths
pub fn expandGlob(allocator: std.mem.Allocator, pattern: []const u8) ![][]const u8 {
    var result: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (result.items) |item| {
            allocator.free(item);
        }
        result.deinit(allocator);
    }

    // Parse the pattern to find the base directory and the glob part
    const parsed = parsePattern(pattern);

    // Open the base directory with iteration enabled. Using std.fs.cwd() directly
    // is not sufficient on Darwin because iterate() requires an iteratable handle.
    const base_path = if (parsed.base.len == 0) "." else parsed.base;
    var base_dir = std.fs.cwd().openDir(base_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir) {
            return result.toOwnedSlice(allocator);
        }
        return err;
    };
    defer base_dir.close();

    // Walk the directory tree
    try walkAndMatch(allocator, base_dir, parsed.base, parsed.glob_part, &result);

    return result.toOwnedSlice(allocator);
}

const ParsedPattern = struct {
    base: []const u8,
    glob_part: []const u8,
};

fn parsePattern(pattern: []const u8) ParsedPattern {
    // Find the first glob character
    var first_glob: ?usize = null;

    for (pattern, 0..) |c, i| {
        if (c == '*' or c == '?' or c == '[') {
            first_glob = i;
            break;
        }
    }

    if (first_glob) |idx| {
        // Find the last / before the first glob character
        var last_slash: ?usize = null;
        var i: usize = 0;
        while (i < idx) : (i += 1) {
            if (pattern[i] == '/') {
                last_slash = i;
            }
        }

        if (last_slash) |slash_idx| {
            return .{
                // Preserve root "/" for root-anchored patterns like "/*.zig"
                .base = if (slash_idx == 0) "/" else pattern[0..slash_idx],
                .glob_part = pattern[slash_idx + 1 ..],
            };
        } else {
            return .{
                .base = "",
                .glob_part = pattern,
            };
        }
    } else {
        // No glob characters, treat as literal path
        return .{
            .base = "",
            .glob_part = pattern,
        };
    }
}

fn walkAndMatch(
    allocator: std.mem.Allocator,
    dir_arg: std.fs.Dir,
    base_path: []const u8,
    glob_pattern: []const u8,
    result: *std.ArrayListUnmanaged([]const u8),
) !void {
    var dir = dir_arg; // Make mutable copy to allow openDir calls
    // Check if pattern starts with **
    const is_recursive = glob_pattern.len >= 2 and
        glob_pattern[0] == '*' and glob_pattern[1] == '*';

    var walker = dir.iterate();
    while (try walker.next()) |entry| {
        // Build the full path for this entry
        const full_path = try buildPath(allocator, base_path, entry.name);
        defer allocator.free(full_path);

        // Build the relative path for matching (from base)
        const rel_path = entry.name;

        if (entry.kind == .directory) {
            if (is_recursive) {
                var sub_dir = dir.openDir(entry.name, .{ .iterate = true }) catch continue;
                defer sub_dir.close();

                // Recurse into subdirectory, tracking relative path from glob root
                try walkAndMatchRecursive(allocator, sub_dir, full_path, rel_path, glob_pattern, result);
            } else {
                // Check if we should recurse based on pattern
                const next_part = getNextPatternPart(glob_pattern);
                if (next_part.rest.len > 0) {
                    if (next_part.is_literal and std.mem.eql(u8, next_part.part, entry.name)) {
                        var sub_dir = dir.openDir(entry.name, .{ .iterate = true }) catch continue;
                        defer sub_dir.close();
                        try walkAndMatch(allocator, sub_dir, full_path, next_part.rest, result);
                    } else if (!next_part.is_literal and matchPart(next_part.part, entry.name)) {
                        var sub_dir = dir.openDir(entry.name, .{ .iterate = true }) catch continue;
                        defer sub_dir.close();
                        try walkAndMatch(allocator, sub_dir, full_path, next_part.rest, result);
                    }
                }
            }
        } else {
            // It's a file, check if it matches the pattern
            if (match(glob_pattern, rel_path)) {
                const path_copy = try allocator.dupe(u8, full_path);
                errdefer allocator.free(path_copy);
                try result.append(allocator, path_copy);
            }
        }
    }
}

fn walkAndMatchRecursive(
    allocator: std.mem.Allocator,
    dir: std.fs.Dir,
    base_path: []const u8,
    rel_prefix: []const u8,
    glob_pattern: []const u8,
    result: *std.ArrayListUnmanaged([]const u8),
) !void {
    var walker = dir.iterate();
    while (try walker.next()) |entry| {
        const full_path = try buildPath(allocator, base_path, entry.name);
        defer allocator.free(full_path);

        const rel_path = try buildPath(allocator, rel_prefix, entry.name);
        defer allocator.free(rel_path);

        if (entry.kind == .directory) {
            // Always recurse for **, without emitting directories as file matches
            var sub_dir = dir.openDir(entry.name, .{ .iterate = true }) catch continue;
            defer sub_dir.close();
            try walkAndMatchRecursive(allocator, sub_dir, full_path, rel_path, glob_pattern, result);
        } else {
            // Match file's full relative path against pattern (e.g. **/sub/*.zig)
            if (match(glob_pattern, rel_path)) {
                const path_copy = try allocator.dupe(u8, full_path);
                errdefer allocator.free(path_copy);
                try result.append(allocator, path_copy);
            }
        }
    }
}

const PatternPart = struct {
    part: []const u8,
    rest: []const u8,
    is_literal: bool,
};

fn getNextPatternPart(pattern: []const u8) PatternPart {
    // Find the first /
    var slash_idx: ?usize = null;
    for (pattern, 0..) |c, i| {
        if (c == '/') {
            slash_idx = i;
            break;
        }
    }

    const part = if (slash_idx) |idx| pattern[0..idx] else pattern;
    const rest = if (slash_idx) |idx| pattern[idx + 1 ..] else "";

    // Check if part contains any glob characters
    var is_literal = true;
    for (part) |c| {
        if (c == '*' or c == '?' or c == '[') {
            is_literal = false;
            break;
        }
    }

    return .{
        .part = part,
        .rest = rest,
        .is_literal = is_literal,
    };
}

fn matchPart(pattern: []const u8, name: []const u8) bool {
    // Match a single path component against a pattern part
    return match(pattern, name);
}

fn buildPath(allocator: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    if (base.len == 0) {
        return allocator.dupe(u8, name);
    }
    if (base[base.len - 1] == '/') {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ base, name });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, name });
}

/// Check if a pattern contains any glob characters
pub fn isGlobPattern(pattern: []const u8) bool {
    for (pattern) |c| {
        if (c == '*' or c == '?' or c == '[') {
            return true;
        }
    }
    return false;
}

// Tests
test "match literal" {
    try std.testing.expect(match("hello.txt", "hello.txt"));
    try std.testing.expect(!match("hello.txt", "hello.md"));
    try std.testing.expect(!match("hello.txt", "hello.txt.bak"));
}

test "match single asterisk" {
    try std.testing.expect(match("*.txt", "hello.txt"));
    try std.testing.expect(match("*.txt", "world.txt"));
    try std.testing.expect(!match("*.txt", "hello.md"));
    try std.testing.expect(!match("*.txt", "dir/hello.txt"));
    try std.testing.expect(match("hello.*", "hello.txt"));
    try std.testing.expect(match("hello.*", "hello.md"));
    try std.testing.expect(match("*", "anything"));
    try std.testing.expect(!match("*", "with/slash"));
}

test "match double asterisk" {
    try std.testing.expect(match("**/*.txt", "hello.txt"));
    try std.testing.expect(match("**/*.txt", "dir/hello.txt"));
    try std.testing.expect(match("**/*.txt", "a/b/c/hello.txt"));
    try std.testing.expect(!match("**/*.txt", "hello.md"));
    try std.testing.expect(match("**/test.txt", "test.txt"));
    try std.testing.expect(match("**/test.txt", "foo/test.txt"));
    try std.testing.expect(match("**/test.txt", "foo/bar/test.txt"));
    try std.testing.expect(match("src/**", "src/main.zig"));
    try std.testing.expect(match("src/**", "src/foo/bar.zig"));
}

test "match question mark" {
    try std.testing.expect(match("hello?.txt", "hello1.txt"));
    try std.testing.expect(match("hello?.txt", "hellox.txt"));
    try std.testing.expect(!match("hello?.txt", "hello.txt"));
    try std.testing.expect(!match("hello?.txt", "hello12.txt"));
    try std.testing.expect(!match("?", "/"));
}

test "match character class" {
    try std.testing.expect(match("[abc].txt", "a.txt"));
    try std.testing.expect(match("[abc].txt", "b.txt"));
    try std.testing.expect(match("[abc].txt", "c.txt"));
    try std.testing.expect(!match("[abc].txt", "d.txt"));
}

test "match character range" {
    try std.testing.expect(match("[a-z].txt", "a.txt"));
    try std.testing.expect(match("[a-z].txt", "m.txt"));
    try std.testing.expect(match("[a-z].txt", "z.txt"));
    try std.testing.expect(!match("[a-z].txt", "A.txt"));
    try std.testing.expect(!match("[a-z].txt", "1.txt"));
    try std.testing.expect(match("[0-9].txt", "5.txt"));
}

test "match negated class" {
    try std.testing.expect(match("[!abc].txt", "d.txt"));
    try std.testing.expect(match("[!abc].txt", "z.txt"));
    try std.testing.expect(!match("[!abc].txt", "a.txt"));
    try std.testing.expect(match("[^abc].txt", "d.txt"));
    try std.testing.expect(!match("[^abc].txt", "b.txt"));
}

test "match complex patterns" {
    try std.testing.expect(match("src/*.zig", "src/main.zig"));
    try std.testing.expect(!match("src/*.zig", "test/main.zig"));
    try std.testing.expect(match("src/**/*.zig", "src/main.zig"));
    try std.testing.expect(match("src/**/*.zig", "src/sub/module.zig"));
    try std.testing.expect(match("test[0-9]?.txt", "test1a.txt"));
    try std.testing.expect(match("test[0-9]?.txt", "test9z.txt"));
    try std.testing.expect(!match("test[0-9]?.txt", "testab.txt"));
}

test "isGlobPattern" {
    try std.testing.expect(isGlobPattern("*.txt"));
    try std.testing.expect(isGlobPattern("hello?.txt"));
    try std.testing.expect(isGlobPattern("[abc].txt"));
    try std.testing.expect(isGlobPattern("**/*.zig"));
    try std.testing.expect(!isGlobPattern("hello.txt"));
    try std.testing.expect(!isGlobPattern("src/main.zig"));
}

test "parsePattern" {
    const p1 = parsePattern("src/*.zig");
    try std.testing.expectEqualStrings("src", p1.base);
    try std.testing.expectEqualStrings("*.zig", p1.glob_part);

    const p2 = parsePattern("*.txt");
    try std.testing.expectEqualStrings("", p2.base);
    try std.testing.expectEqualStrings("*.txt", p2.glob_part);

    const p3 = parsePattern("a/b/c/*.txt");
    try std.testing.expectEqualStrings("a/b/c", p3.base);
    try std.testing.expectEqualStrings("*.txt", p3.glob_part);

    const p4 = parsePattern("/*.zig");
    try std.testing.expectEqualStrings("/", p4.base);
    try std.testing.expectEqualStrings("*.zig", p4.glob_part);
}

test "expandGlob matches multi-segment recursive patterns and omits directories" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    try std.fs.cwd().makePath("pkg/tests");
    try std.fs.cwd().makePath("pkg/other");
    try std.fs.cwd().writeFile(.{ .sub_path = "pkg/tests/a.zig", .data = "a" });
    try std.fs.cwd().writeFile(.{ .sub_path = "pkg/other/b.zig", .data = "b" });

    // Multi-segment pattern after ** must match nested subdirectory
    const test_matches = try expandGlob(std.testing.allocator, "**/tests/*.zig");
    defer {
        for (test_matches) |m| std.testing.allocator.free(m);
        std.testing.allocator.free(test_matches);
    }
    try std.testing.expectEqual(@as(usize, 1), test_matches.len);
    try std.testing.expectEqualStrings("pkg/tests/a.zig", test_matches[0]);

    // ** must not emit directory entries (which would fail openFile/read on Linux)
    const all_matches = try expandGlob(std.testing.allocator, "pkg/**");
    defer {
        for (all_matches) |m| std.testing.allocator.free(m);
        std.testing.allocator.free(all_matches);
    }
    try std.testing.expectEqual(@as(usize, 2), all_matches.len);
}

test "match handles pathological multi-star patterns in polynomial time" {
    try std.testing.expect(!match("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!match("**a**a**a**a**a**a**a**a**a**a**b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "expandGlob works relative to current directory" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    {
        const file = try std.fs.cwd().createFile("a.txt", .{});
        try file.writeAll("a");
        file.close();
    }
    {
        const file = try std.fs.cwd().createFile("b.txt", .{});
        try file.writeAll("b");
        file.close();
    }
    {
        const file = try std.fs.cwd().createFile("c.md", .{});
        try file.writeAll("c");
        file.close();
    }

    const matches = try expandGlob(std.testing.allocator, "*.txt");
    defer {
        for (matches) |match_path| {
            std.testing.allocator.free(match_path);
        }
        std.testing.allocator.free(matches);
    }

    try std.testing.expectEqual(@as(usize, 2), matches.len);
}

// ============================================================================
// Edge case tests from TODO.md test gaps
// ============================================================================

test "character range matches boundaries" {
    // Explicitly test that boundaries are inclusive
    try std.testing.expect(match("[a-z].txt", "a.txt")); // lower bound
    try std.testing.expect(match("[a-z].txt", "z.txt")); // upper bound
    try std.testing.expect(match("[0-9].txt", "0.txt")); // lower bound
    try std.testing.expect(match("[0-9].txt", "9.txt")); // upper bound
}

test "negated character range" {
    // [!a-z] should match uppercase but not lowercase
    try std.testing.expect(match("[!a-z].txt", "A.txt"));
    try std.testing.expect(match("[!a-z].txt", "Z.txt"));
    try std.testing.expect(match("[!a-z].txt", "5.txt"));
    try std.testing.expect(!match("[!a-z].txt", "a.txt"));
    try std.testing.expect(!match("[!a-z].txt", "z.txt"));
    try std.testing.expect(!match("[!a-z].txt", "m.txt"));
}

test "multiple ranges in character class" {
    // [a-zA-Z0-9] should match letters and digits
    try std.testing.expect(match("[a-zA-Z0-9].txt", "a.txt"));
    try std.testing.expect(match("[a-zA-Z0-9].txt", "z.txt"));
    try std.testing.expect(match("[a-zA-Z0-9].txt", "A.txt"));
    try std.testing.expect(match("[a-zA-Z0-9].txt", "Z.txt"));
    try std.testing.expect(match("[a-zA-Z0-9].txt", "0.txt"));
    try std.testing.expect(match("[a-zA-Z0-9].txt", "9.txt"));
    try std.testing.expect(!match("[a-zA-Z0-9].txt", "!.txt"));
    try std.testing.expect(!match("[a-zA-Z0-9].txt", "-.txt"));
}

test "double asterisk at end matches all" {
    try std.testing.expect(match("src/**", "src/main.zig"));
    try std.testing.expect(match("src/**", "src/foo/bar.zig"));
    try std.testing.expect(match("src/**", "src/a/b/c/d.txt"));
    try std.testing.expect(!match("src/**", "test/main.zig"));
}

test "empty pattern behavior" {
    // Empty pattern doesn't match non-empty paths
    try std.testing.expect(!match("", "anything"));
    // Empty pattern matches empty path (both exhausted)
    try std.testing.expect(match("", ""));
}

test "empty path with non-empty pattern" {
    try std.testing.expect(!match("*.txt", ""));
    try std.testing.expect(!match("?", ""));
    try std.testing.expect(!match("[abc]", ""));
}

test "double asterisk only matches everything" {
    try std.testing.expect(match("**", "anything"));
    try std.testing.expect(match("**", "path/to/file.txt"));
    try std.testing.expect(match("**", ""));
}

// --- Fuzz Testing ---

test "fuzz glob pattern matching" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, input: []const u8) !void {
            // Test matching against known paths
            const test_paths = [_][]const u8{
                "src/main.zig",
                "src/parser.zig",
                "build.zig",
                "",
                "a/b/c/d.txt",
            };

            for (test_paths) |path| {
                _ = match(input, path);
            }

            // Test isGlobPattern
            _ = isGlobPattern(input);

            // Test parsePattern
            _ = parsePattern(input);
        }
    }.testOne, .{});
}
