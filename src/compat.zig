// Small std shims shared across the codebase.
// The 0.14-era fallback branches are gone — jake requires Zig 0.15.2+.

const std = @import("std");
const builtin = @import("builtin");

var env_init_once = std.once(initEnvMap);
var env_arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var cached_env_map: ?std.process.EnvMap = null;

fn initEnvMap() void {
    const alloc = env_arena.allocator();
    cached_env_map = std.process.getEnvMap(alloc) catch std.process.EnvMap.init(alloc);
}

/// Get standard output file handle
pub fn getStdOut() std.fs.File {
    return std.fs.File.stdout();
}

/// Get standard error file handle
pub fn getStdErr() std.fs.File {
    return std.fs.File.stderr();
}

/// Get standard input file handle
pub fn getStdIn() std.fs.File {
    return std.fs.File.stdin();
}

/// Get environment variable (cross-platform: works on Windows and POSIX).
/// On POSIX, calls std.posix.getenv directly (zero-allocation, sees live env).
/// On Windows, caches EnvMap once in an arena (avoiding per-var mmap).
/// Returns null if the variable is not set.
pub fn getenv(key: []const u8) ?[]const u8 {
    if (!std.unicode.wtf8ValidateSlice(key)) return null;
    if (builtin.os.tag != .windows) {
        return std.posix.getenv(key);
    }
    env_init_once.call();
    return if (cached_env_map) |env_map| env_map.get(key) else null;
}

test "environment lookup rejects invalid text keys" {
    try std.testing.expect(getenv(&.{0xff}) == null);
}
