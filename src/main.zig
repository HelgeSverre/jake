const std = @import("std");
const builtin = @import("builtin");
const jake = @import("jake");
const compat = jake.compat;
const build_options = @import("build_options");
const args_mod = jake.args;
const completions = jake.completions;
const upgrade = jake.upgrade;
const init = jake.init;
const color_mod = jake.color;
const webui = jake.webui;
const jakefile_loader = jake.jakefile_loader;
const signals = jake.signals;

const version = build_options.version;

/// Buffered writer wrapper for std.fs.File implementing writeAll/print for args/completions/init/upgrade.
const FileWriter = struct {
    file: std.fs.File,

    pub fn writeAll(self: FileWriter, bytes: []const u8) !void {
        try self.file.writeAll(bytes);
    }

    pub fn print(self: FileWriter, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        var w = self.file.writerStreaming(&buf);
        try w.interface.print(fmt, args);
        try w.interface.flush();
    }
};

fn printErr(comptime fmt: []const u8, args: anytype) void {
    compat.writeFmt(compat.getStdErr(), args_mod.ansi.err_prefix ++ fmt ++ "\n", args);
}

fn failErr(comptime fmt: []const u8, args: anytype) noreturn {
    printErr(fmt, args);
    std.process.exit(1);
}

pub fn main() !void {
    // Take spawned children down with us on Ctrl-C / SIGTERM instead of
    // orphaning them (see runtime/signals.zig).
    signals.install();

    // Use DebugAllocator with leak checking in Debug builds and fast
    // thread-safe smp_allocator in Release builds.
    var debug_allocator: if (builtin.mode == .Debug) std.heap.DebugAllocator(.{}) else void =
        if (builtin.mode == .Debug) .{} else {};
    defer if (builtin.mode == .Debug) {
        _ = debug_allocator.deinit();
    };
    const allocator = if (builtin.mode == .Debug) debug_allocator.allocator() else std.heap.smp_allocator;

    const raw_args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, raw_args);

    // Check for subcommands before parsing (they don't follow flag patterns)
    if (raw_args.len > 1 and std.mem.eql(u8, raw_args[1], "upgrade")) {
        return handleUpgrade(allocator, raw_args[2..]);
    }
    if (raw_args.len > 1 and std.mem.eql(u8, raw_args[1], "init")) {
        return handleInit(allocator, raw_args[2..]);
    }

    // Parse arguments using args module
    var failing_arg: []const u8 = "";
    var args = args_mod.Args.parseTracked(allocator, raw_args, &failing_arg) catch |err| {
        // Constraint errors (MutuallyExclusive, RequiredTogether) print their own messages
        // with full context in parse(). Only print for other errors.
        if (err != error.MutuallyExclusive and err != error.RequiredTogether) {
            // Prefer the exact token that triggered the error; fall back to the
            // first argument if the tracker didn't capture one.
            const err_arg = if (failing_arg.len > 0)
                failing_arg
            else if (raw_args.len > 1) raw_args[1] else "";
            const stderr_writer = FileWriter{ .file = compat.getStdErr() };
            // Recover the flag's choices/expected-type from the failing token so
            // value errors can list valid options instead of a bare message.
            const err_ctx = args_mod.buildErrorContext(err_arg);
            args_mod.printErrorWithContext(stderr_writer, err, err_arg, err_ctx);
        }
        std.process.exit(1);
    };
    defer args.deinit(allocator);

    if (args.version) {
        const color = color_mod.init();
        compat.writeFmt(compat.getStdOut(), "{s}{s}{s} jake {s}{s}{s}\n", .{
            color.jakeRose(),
            color_mod.symbols.logo,
            color.reset(),
            color.muted(),
            version,
            color.reset(),
        });
        return;
    }

    if (args.help) {
        const stdout_writer = FileWriter{ .file = compat.getStdOut() };
        args_mod.printHelp(stdout_writer);
        return;
    }

    // Handle completions (doesn't need Jakefile)
    if (args.completions_enabled or args.install_completions or args.uninstall_completions) {
        const stdout = compat.getStdOut();

        const shell = blk: {
            if (args.completions) |shell_name| {
                break :blk completions.Shell.fromString(shell_name) orelse {
                    failErr("Unknown shell: {s}\nSupported shells: bash, zsh, fish", .{shell_name});
                };
            }
            break :blk completions.detectShell() orelse {
                failErr("Could not detect shell from $SHELL\nSpecify shell explicitly: --completions bash|zsh|fish", .{});
            };
        };

        const stdout_writer = FileWriter{ .file = stdout };

        if (args.uninstall_completions) {
            completions.uninstall(allocator, shell, stdout_writer) catch |err|
                failErr("Failed to uninstall completions: {s}", .{@errorName(err)});
        } else if (args.install_completions) {
            completions.install(allocator, shell, stdout_writer) catch |err|
                failErr("Failed to install completions: {s}", .{@errorName(err)});
        } else {
            // Print completion script to stdout
            var script_buf: [16384]u8 = undefined;
            var script_stream = std.io.fixedBufferStream(&script_buf);
            completions.generate(script_stream.writer(), shell) catch |err|
                failErr("Failed to generate completions: {s}", .{@errorName(err)});
            stdout.writeAll(script_stream.getWritten()) catch {};
        }
        return;
    }

    // Handle formatter (reads Jakefile directly, doesn't need executor)
    if (args.fmt or args.dump) {
        const formatter = jake.formatter;

        const result = formatter.formatFile(allocator, args.jakefile, args.check or args.dump) catch |err|
            failErr("Format failed: {s}", .{@errorName(err)});
        defer allocator.free(result.output);

        const stdout = compat.getStdOut();

        if (args.dump) {
            // Output formatted Jakefile to stdout
            stdout.writeAll(result.output) catch {};
        } else if (args.check) {
            // Check mode: exit 1 if changes needed
            if (result.changed) {
                compat.writeFmt(compat.getStdErr(), "{s} needs formatting\n", .{args.jakefile});
                std.process.exit(1);
            } else {
                compat.writeFmt(stdout, "{s} is correctly formatted\n", .{args.jakefile});
            }
        } else {
            // Format in-place
            if (result.changed) {
                // formatFile owns the in-place write; main only reports it.
                compat.writeFmt(stdout, "Formatted {s}\n", .{args.jakefile});
            }
        }
        return;
    }

    // Handle web UI mode
    if (args.web) {
        var jakefile_data = jakefile_loader.loadJakefile(allocator, args.jakefile) catch |err| {
            const color = color_mod.init();
            if (err == error.FileNotFound) {
                compat.writeFmt(compat.getStdErr(), "{s}{s}{s} " ++ args_mod.ansi.err_prefix ++ "no Jakefile found\n", .{
                    color.jakeRose(),
                    color_mod.symbols.logo,
                    color.reset(),
                });
            } else if (jakefile_loader.isParseError(err)) {
                // Detailed parse diagnostics were already printed by loadJakefile().
            } else {
                printErr("Failed to load Jakefile: {s}", .{@errorName(err)});
            }
            std.process.exit(1);
        };
        defer jakefile_data.deinit();

        const port = args.web_port orelse 8420;
        var server = webui.WebUIServer.init(allocator, port);
        defer server.deinit();

        // Provide Jakefile data to the web server
        server.setJakefileData(jakefile_data.jakefile.recipes, jakefile_data.jakefile.variables);

        // Provide execution context for running recipes from the web UI
        const web_ctx = jake.Context{
            .dry_run = args.dry_run,
            .verbose = args.verbose,
            .silent = args.silent,
            .watch_mode = false,
            .auto_yes = args.yes,
            .jobs = args.jobs orelse 0,
            .positional_args = args.positional,
            .color = color_mod.init(),
        };
        server.setExecutionContext(&jakefile_data.jakefile, &jakefile_data.index, &jakefile_data.runtime, web_ctx);

        server.start() catch |err|
            failErr("Failed to start web server: {s}", .{@errorName(err)});

        // Open browser
        webui.openBrowser(server.getURL()) catch {};

        // Accept connections until interrupted
        while (server.isRunning()) {
            server.acceptOne() catch |err| {
                if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) continue;
                break;
            };
        }
        return;
    }

    // Load Jakefile
    var jakefile_data = jakefile_loader.loadJakefile(allocator, args.jakefile) catch |err| {
        const color = color_mod.init();
        if (err == error.FileNotFound) {
            // v4 format: {j} error: no Jakefile found (logo only for this error type)
            compat.writeFmt(
                compat.getStdErr(),
                "{s}{s}{s} " ++ args_mod.ansi.err_prefix ++ "no Jakefile found\n\n   {s}Searched: Jakefile in current and parent directories{s}\n   {s}hint:{s} run {s}jake init{s} to create one\n",
                .{
                    color.jakeRose(),
                    color_mod.symbols.logo,
                    color.reset(),
                    color.muted(),
                    color.reset(),
                    color.infoBlue(),
                    color.reset(),
                    color.jakeRose(),
                    color.reset(),
                },
            );
        } else if (jakefile_loader.isParseError(err)) {
            // Detailed parse diagnostics were already printed by loadJakefile().
        } else {
            printErr("Failed to load Jakefile: {s}", .{@errorName(err)});
        }
        std.process.exit(1);
    };
    var should_deinit_jakefile = true;
    defer if (should_deinit_jakefile) jakefile_data.deinit();

    // Create CLI context from parsed args
    var ctx = jake.Context{
        .dry_run = args.dry_run,
        .verbose = args.verbose,
        .silent = args.silent,
        .watch_mode = args.watch_enabled,
        .auto_yes = args.yes,
        .jobs = args.jobs orelse 0,
        .positional_args = args.positional,
        .color = color_mod.init(),
    };

    var executor = jake.Executor.initWithIndexAndContext(allocator, &jakefile_data.jakefile, &jakefile_data.index, &ctx, &jakefile_data.runtime) catch |err|
        failErr("Failed to initialize executor: {s}", .{@errorName(err)});
    defer executor.deinit();

    const list_options = jake.ListOptions{
        .show_all = args.all,
        .external_filter = args.external,
        .external_only = args.external_enabled,
        .hide_externals = args.hide_externals,
        .group = args.group,
        .name_filter = args.filter,
        .recipe_type = args.recipe_type,
    };

    // Read-only flows do not mutate cache; suppress teardown save noise if the
    // on-disk cache is currently unwritable.
    if (args.show_enabled) {
        jakefile_data.runtime.save_cache_on_deinit = false;
    }

    // Show detailed recipe information. The target is the explicit --show=RECIPE
    // value if given, otherwise the recipe positional (so `jake pkg.dev --show`
    // and `jake --show pkg.dev` both work).
    if (args.show_enabled) {
        const recipe_name = args.show orelse args.recipe orelse
            failErr("--show requires a recipe name\nUsage: jake --show RECIPE  (or: jake RECIPE --show)", .{});
        if (!executor.showRecipe(recipe_name)) {
            failErr("recipe '{s}' not found", .{recipe_name});
        }
        return;
    }

    // Listing-style outputs
    const listing_requested = args.list or
        args.short or
        args.summary or
        args.groups or
        args.all or
        args.external_enabled or
        args.hide_externals or
        args.group != null or
        args.filter != null or
        args.recipe_type != null or
        (args.recipe == null and (raw_args.len == 1 or args.json));

    if (listing_requested) {
        jakefile_data.runtime.save_cache_on_deinit = false;
        if (args.groups) {
            if (args.json) {
                executor.printGroupsJson(list_options) catch |err|
                    failErr("Failed to render groups as JSON: {s}", .{@errorName(err)});
            } else {
                executor.printGroups(list_options) catch |err|
                    failErr("Failed to list groups: {s}", .{@errorName(err)});
            }
            return;
        }

        if (args.short) {
            if (args.json) {
                executor.printRecipeNamesJson(list_options) catch |err|
                    failErr("Failed to render recipe names as JSON: {s}", .{@errorName(err)});
            } else {
                executor.printShort(list_options) catch |err|
                    failErr("Failed to list recipe names: {s}", .{@errorName(err)});
            }
            return;
        }

        if (args.summary) {
            if (args.json) {
                executor.printRecipeNamesJson(list_options) catch |err|
                    failErr("Failed to render summary as JSON: {s}", .{@errorName(err)});
            } else {
                executor.printSummary(list_options) catch |err|
                    failErr("Failed to print summary: {s}", .{@errorName(err)});
            }
            return;
        }

        if (args.json) {
            executor.printRecipesJson(list_options) catch |err|
                failErr("Failed to render recipe list as JSON: {s}", .{@errorName(err)});
            return;
        }

        executor.listRecipes(list_options) catch |err|
            failErr("Failed to list recipes: {s}", .{@errorName(err)});
        return;
    }

    if (args.json) {
        failErr("Option --json currently supports listing output only", .{});
    }

    // Get recipe to run
    const target = args.recipe orelse blk: {
        if (jakefile_data.index.getDefaultRecipe()) |r| {
            break :blk r.name;
        }
        failErr("No default recipe and no recipe specified", .{});
    };

    // Watch mode
    if (args.watch_enabled) {
        var watcher = jake.Watcher.initWithLoadedJakefile(allocator, args.jakefile, jakefile_data, &ctx) catch |err|
            failErr("Watch failed: {s}", .{@errorName(err)});
        defer watcher.deinit();
        should_deinit_jakefile = false;

        // Add explicit watch pattern from CLI if provided
        if (args.watch) |pattern| {
            watcher.addPattern(pattern) catch {};
        } else {
            watcher.configureAutomaticPatterns(target) catch {};
        }

        watcher.watch(target) catch |err|
            failErr("Watch failed: {s}", .{@errorName(err)});
        return;
    }

    // Validate required environment variables (@require directives) only when
    // we are about to execute — never for read-only listing/show (which return
    // above) so `jake -l` / `jake -s` work without publish secrets set.
    // (Skipped in dry-run inside validateRequiredEnv; watch mode validates in
    // watch.zig before each run.)
    executor.validateRequiredEnv() catch |err| {
        if (err == error.MissingRequiredEnv) {
            std.process.exit(1);
        }
    };

    // Execute
    executor.execute(target) catch |err| {
        switch (err) {
            error.RecipeNotFound => {
                // v4 format: error: recipe 'X' not found
                const color = color_mod.init();
                printErr("recipe '{s}' not found", .{target});

                // Try to find similar recipe names for "did you mean:" suggestion
                const suggestions = jake.suggest.findSimilarRecipes(
                    allocator,
                    target,
                    jakefile_data.jakefile.recipes,
                    3, // max distance threshold
                ) catch &.{};
                defer if (suggestions.len > 0) allocator.free(suggestions);

                if (suggestions.len > 0) {
                    // v4 format: "   did you mean: build" with recipe in Rose
                    compat.writeFmt(compat.getStdErr(), "\n   {s}did you mean:{s} {s}{s}{s}\n", .{
                        color.muted(),
                        color.reset(),
                        color.jakeRose(),
                        suggestions[0],
                        color.reset(),
                    });
                }
            },
            error.CyclicDependency => printErr("Cyclic dependency detected in '{s}'", .{target}),
            error.CommandFailed => printErr("Recipe '{s}' failed", .{target}),
            else => printErr("{s}", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
}

/// Handle the `jake upgrade` subcommand
fn handleUpgrade(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var options = upgrade.Options{};

    // Parse upgrade-specific flags
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            options.check_only = true;
        } else if (std.mem.eql(u8, arg, "--no-verify")) {
            options.skip_verify = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUpgradeHelp();
            return;
        } else if (arg.len > 0 and arg[0] == '-') {
            printErr("Unknown option: {s}", .{arg});
            printUpgradeHelp();
            std.process.exit(1);
        }
    }

    const stdout_writer = FileWriter{ .file = compat.getStdOut() };

    upgrade.run(allocator, version, options, stdout_writer) catch |err| {
        switch (err) {
            error.AlreadyLatest => {
                compat.writeFmt(compat.getStdOut(), "jake {s} is already the latest version.\n", .{version});
                return;
            },
            error.NetworkError => printErr("Network error - check your connection", .{}),
            error.HttpError => printErr("Failed to reach GitHub", .{}),
            error.ChecksumMismatch => printErr("Checksum verification failed\nUse --no-verify to skip (not recommended)", .{}),
            error.ChecksumUnavailable => printErr("Checksum unavailable — refusing to install unverified binary\nUse --no-verify to skip (not recommended)", .{}),
            error.PermissionDenied => printErr("Permission denied - try running with elevated privileges", .{}),
            error.NoReleaseFound => printErr("No release found for your platform", .{}),
            else => printErr("Upgrade failed: {s}", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
}

fn printUpgradeHelp() void {
    const stdout = compat.getStdOut();
    stdout.writeAll(
        \\jake upgrade - Update jake to the latest version
        \\
        \\USAGE:
        \\    jake upgrade [OPTIONS]
        \\
        \\OPTIONS:
        \\    --check       Check for updates without installing
        \\    --no-verify   Skip SHA256 checksum verification
        \\    -v, --verbose Show verbose output
        \\    -h, --help    Show this help message
        \\
        \\EXAMPLES:
        \\    jake upgrade           Download and install latest version
        \\    jake upgrade --check   Check if update is available
        \\
    ) catch {};
}

/// Handle the `jake init` subcommand
fn handleInit(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const options = switch (init.parseArgs(args)) {
        .ok => |opts| opts,
        .err => |parse_err| {
            switch (parse_err) {
                .unknown_template => |value| printErr("Unknown template: {s}\nAvailable templates: starter, blank, node, go, rust, python, zig", .{value}),
                .missing_template_value => printErr("Missing value for --template", .{}),
                .missing_path_value => printErr("Missing value for --path", .{}),
                .unknown_option => |opt| printErr("Unknown option: {s}", .{opt}),
                .unexpected_argument => |arg| printErr("Unexpected argument: {s}", .{arg}),
            }
            printInitHelp();
            std.process.exit(1);
        },
    };

    if (options.help) {
        printInitHelp();
        return;
    }

    const stdout_writer = FileWriter{ .file = compat.getStdOut() };

    init.run(allocator, options, stdout_writer) catch |err| {
        switch (err) {
            error.FileExists => printErr("Jakefile already exists\nUse --force to overwrite.", .{}),
            else => printErr("Init failed: {s}", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
}

fn printInitHelp() void {
    const stdout = compat.getStdOut();
    init.printHelp(stdout) catch {};
}

test "jake module imports correctly" {
    // Verify the jake module exports expected symbols
    _ = jake.parse;
    _ = jake.load;
}
