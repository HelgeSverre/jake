//! Lexer benchmarks - measures tokenization performance

const std = @import("std");
const jake = @import("jake");
const main = @import("main.zig");

fn generateTokenDenseSource(allocator: std.mem.Allocator, line_count: usize) ![]const u8 {
    var list = std.ArrayListUnmanaged(u8){};
    errdefer list.deinit(allocator);

    try list.ensureTotalCapacity(allocator, line_count * 100);
    const writer = list.writer(allocator);

    for (0..line_count) |i| {
        try writer.print("var_{d} = \"value_{d}\"\n", .{ i, i });
        try writer.print("task t{d}: [dep1, dep2]\n", .{i});
        try writer.writeAll("    @if env(VAR)\n");
        try writer.print("        echo \"line {d}\" # comment\n", .{i});
        try writer.writeAll("    @end\n");
    }

    return list.toOwnedSlice(allocator);
}

var small_source: []const u8 = "";
var medium_source: []const u8 = "";
var large_source: []const u8 = "";

fn benchLexSmall(_: std.mem.Allocator) void {
    var lex = jake.Lexer.init(small_source);
    var count: usize = 0;
    while (lex.next().tag != .eof) : (count += 1) {}
    std.mem.doNotOptimizeAway(count);
}

fn benchLexMedium(_: std.mem.Allocator) void {
    var lex = jake.Lexer.init(medium_source);
    var count: usize = 0;
    while (lex.next().tag != .eof) : (count += 1) {}
    std.mem.doNotOptimizeAway(count);
}

fn benchLexLarge(_: std.mem.Allocator) void {
    var lex = jake.Lexer.init(large_source);
    var count: usize = 0;
    while (lex.next().tag != .eof) : (count += 1) {}
    std.mem.doNotOptimizeAway(count);
}

pub fn run(allocator: std.mem.Allocator, stdout: std.fs.File) !void {
    small_source = try generateTokenDenseSource(allocator, 10);
    defer allocator.free(small_source);
    medium_source = try generateTokenDenseSource(allocator, 100);
    defer allocator.free(medium_source);
    large_source = try generateTokenDenseSource(allocator, 500);
    defer allocator.free(large_source);

    try stdout.writeAll("Lexer Benchmarks:\n");
    try main.runBenchmark("  lexer/tokenize-small", allocator, benchLexSmall, stdout);
    try main.runBenchmark("  lexer/tokenize-medium", allocator, benchLexMedium, stdout);
    try main.runBenchmark("  lexer/tokenize-large", allocator, benchLexLarge, stdout);
    try stdout.writeAll("\n");
}
