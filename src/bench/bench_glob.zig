//! Glob benchmarks - measures pattern matching performance

const std = @import("std");
const jake = @import("jake");
const main = @import("main.zig");

const test_paths = [_][]const u8{
    "src/main.zig",
    "src/frontend/lexer.zig",
    "src/frontend/parser.zig",
    "src/bench/main.zig",
    "tests/e2e/Jakefile",
    "build.zig",
    "Jakefile",
};

fn benchMatchSimple(_: std.mem.Allocator) void {
    const pattern = "*.zig";
    var matched: usize = 0;
    for (test_paths) |path| {
        if (jake.glob.match(pattern, path)) matched += 1;
    }
    std.mem.doNotOptimizeAway(matched);
}

fn benchMatchRecursive(_: std.mem.Allocator) void {
    const pattern = "**/*.zig";
    var matched: usize = 0;
    for (test_paths) |path| {
        if (jake.glob.match(pattern, path)) matched += 1;
    }
    std.mem.doNotOptimizeAway(matched);
}

fn benchIsGlobPattern(_: std.mem.Allocator) void {
    const patterns = [_][]const u8{
        "*.zig",
        "src/**/*.zig",
        "plain/path/file.txt",
        "src/[a-z]*.zig",
        "file?.txt",
        "no_glob_here",
    };
    var count: usize = 0;
    for (patterns) |pattern| {
        if (jake.glob.isGlobPattern(pattern)) count += 1;
    }
    std.mem.doNotOptimizeAway(count);
}

pub fn run(allocator: std.mem.Allocator, stdout: std.fs.File) !void {
    try stdout.writeAll("Glob Benchmarks:\n");
    try main.runBenchmark("  glob/match-simple", allocator, benchMatchSimple, stdout);
    try main.runBenchmark("  glob/match-recursive", allocator, benchMatchRecursive, stdout);
    try main.runBenchmark("  glob/is-pattern", allocator, benchIsGlobPattern, stdout);
    try stdout.writeAll("\n");
}
