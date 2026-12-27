//! Executor benchmarks - measures recipe resolution performance (dry-run)

const std = @import("std");
const jake = @import("jake");
const main = @import("main.zig");

const simple_jakefile =
    \\task build:
    \\    echo "building"
    \\
    \\task test: [build]
    \\    echo "testing"
    \\
    \\task deploy: [test]
    \\    echo "deploying"
;

const variable_jakefile =
    \\name = "myapp"
    \\version = "1.0.0"
    \\
    \\task build:
    \\    echo "Building {{name}} v{{version}}"
;

fn benchExecuteSimple(allocator: std.mem.Allocator) void {
    var lex = jake.Lexer.init(simple_jakefile);
    var p = jake.Parser.init(allocator, &lex);
    var jakefile = p.parseJakefile() catch return;
    defer jakefile.deinit(allocator);

    var exec = jake.Executor.init(allocator, &jakefile) catch return;
    defer exec.deinitWithoutSavingCache();
    exec.ctx.dry_run = true;
    exec.ctx.silent = true;

    exec.execute("deploy") catch {};
}

fn benchExecuteVariables(allocator: std.mem.Allocator) void {
    var lex = jake.Lexer.init(variable_jakefile);
    var p = jake.Parser.init(allocator, &lex);
    var jakefile = p.parseJakefile() catch return;
    defer jakefile.deinit(allocator);

    var exec = jake.Executor.init(allocator, &jakefile) catch return;
    defer exec.deinitWithoutSavingCache();
    exec.ctx.dry_run = true;
    exec.ctx.silent = true;

    exec.execute("build") catch {};
}

pub fn run(allocator: std.mem.Allocator, stdout: std.fs.File) !void {
    try stdout.writeAll("Executor Benchmarks:\n");
    try main.runBenchmark("  executor/simple-deps", allocator, benchExecuteSimple, stdout);
    try main.runBenchmark("  executor/variable-expansion", allocator, benchExecuteVariables, stdout);
    try stdout.writeAll("\n");
}
