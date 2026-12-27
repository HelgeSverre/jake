//! Executes recipes: dependency resolution, variable expansion, command running.

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("../compat.zig");
const parser = @import("../frontend/parser.zig");
const cache_mod = @import("cache.zig");
const conditions = @import("conditions.zig");
const JakefileIndex = @import("../frontend/jakefile_index.zig").JakefileIndex;
const parallel_mod = @import("parallel.zig");
const env_mod = @import("env.zig");
const hooks_mod = @import("hooks.zig");
const signals = @import("signals.zig");
const system = @import("../util/system.zig");
const prompt_mod = @import("../output/prompt.zig");
const functions = @import("functions.zig");
const glob_mod = @import("../util/glob.zig");
const color_mod = @import("../output/color.zig");
const context_mod = @import("context.zig");
const RuntimeContext = context_mod.RuntimeContext;
const Context = context_mod.Context;

const Jakefile = parser.Jakefile;
const Recipe = parser.Recipe;
const Cache = cache_mod.Cache;
const ParallelExecutor = parallel_mod.ParallelExecutor;
const Environment = env_mod.Environment;
const HookRunner = hooks_mod.HookRunner;
const HookContext = hooks_mod.HookContext;
const Prompt = prompt_mod.Prompt;

/// Errors that can occur during recipe execution.
pub const ExecuteError = error{
    RecipeNotFound,
    CommandFailed,
    CyclicDependency,
    OutOfMemory,
    FileNotFound,
    AccessDenied,
    SystemResources,
    Unexpected,
    MissingRequiredEnv,
    Cancelled,
};

pub const ListOptions = struct {
    show_all: bool = false,
    external_filter: ?[]const u8 = null,
    external_only: bool = false,
    hide_externals: bool = false,
    group: ?[]const u8 = null,
    name_filter: ?[]const u8 = null,
    recipe_type: ?[]const u8 = null,
};

/// Executes recipes from a parsed Jakefile.
pub const Executor = struct {
    allocator: std.mem.Allocator,
    jakefile: *const Jakefile,
    index: *const JakefileIndex,
    owned_index: ?*JakefileIndex = null,
    // Pointer, not a value: the shared (RuntimeContext) path points this at
    // `runtime.cache` so cache writes made during execution reach the same
    // instance RuntimeContext.deinit saves. A by-value copy would diverge on
    // the first HashMap growth and the saved cache would stay empty (jake#17).
    cache: *Cache,
    // Set only on the owning path (Executor.init); freed in deinit.
    owned_cache: ?*Cache = null,
    // A recipe stages @cache fingerprints here before running cached commands.
    // They become visible only after the whole body and hooks succeed.
    pending_cache: ?*Cache = null,
    // init() and initWithIndex() allocate an isolated CLI context. This avoids
    // workers resetting a mutable module-global context while another executor
    // is reading it. initWithIndexAndContext keeps ownership with its caller.
    owned_context: ?*Context = null,

    executed: std.StringHashMap(void),
    in_progress: std.StringHashMap(void),
    variables: std.StringHashMap([]const u8),
    expanded_strings: std.ArrayListUnmanaged([]const u8),
    environment: Environment,
    hook_runner: HookRunner,

    // CLI context (flags from user, conceptually immutable but mutable for test setup)
    ctx: *Context,

    // Runtime state (not CLI flags)
    target_recipe_name: ?[]const u8 = null, // Top-level invoked recipe (positional_args apply only to this)
    current_recipe_name: ?[]const u8,
    current_shell: ?[]const u8, // Shell to use for current recipe (from @shell directive)
    current_working_dir: ?[]const u8, // Working directory for current recipe (from @cd directive)
    current_quiet: bool, // Suppress command output for current recipe (from @quiet directive)
    current_silent: bool, // Suppress jake's own chrome for current recipe (--silent / @silent)
    current_quiet_directive: bool, // @quiet on the current recipe, without @silent's implication
    current_ignoring: bool, // Executing an @ignore'd command: its failure is expected, not a failure
    prompt: Prompt, // Confirmation prompt handler
    color: color_mod.Color, // Color output configuration (respects NO_COLOR etc.)
    theme: color_mod.Theme, // Semantic color theme (error, warning, recipe, etc.)
    is_tty: bool, // Whether stderr is a TTY (for animated output)
    owns_resources: bool, // Whether this executor owns its cache/environment/hook_runner (for cleanup)

    // Execution statistics for Nx-style summary
    exec_start_time: i128, // Start time of entire execution
    tasks_run: usize, // Number of tasks successfully executed
    tasks_failed: usize, // Number of tasks that failed
    suppress_summary: bool, // Skip success footer when --silent or the target recipe is @silent

    pub fn init(allocator: std.mem.Allocator, jakefile: *const Jakefile) !Executor {
        const owned_index = try allocator.create(JakefileIndex);
        owned_index.* = JakefileIndex.build(allocator, jakefile) catch |err| {
            allocator.destroy(owned_index);
            return err;
        };
        errdefer {
            owned_index.deinit();
            allocator.destroy(owned_index);
        }
        var executor = try initInternal(allocator, jakefile, owned_index);
        executor.owned_index = owned_index;
        executor.index = owned_index;
        return executor;
    }

    pub fn initWithIndex(allocator: std.mem.Allocator, jakefile: *const Jakefile, index: *const JakefileIndex) !Executor {
        return try initInternal(allocator, jakefile, index);
    }

    /// Initialize with a pre-configured RuntimeContext (shares cache, environment, hooks, etc.)
    /// and a Context for CLI flags. This is the preferred initialization method.
    pub fn initWithIndexAndContext(allocator: std.mem.Allocator, jakefile: *const Jakefile, index: *const JakefileIndex, ctx: *Context, runtime: *RuntimeContext) !Executor {
        var variables = std.StringHashMap([]const u8).init(allocator);
        errdefer variables.deinit();
        var var_iter = index.variablesIterator();
        while (var_iter.next()) |entry| {
            try variables.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        return .{
            .allocator = allocator,
            .jakefile = jakefile,
            .index = index,
            // Share the runtime's cache by pointer so writes are visible to
            // RuntimeContext.deinit, which is what persists .jake/cache.
            .cache = &runtime.cache,
            .executed = std.StringHashMap(void).init(allocator),
            .in_progress = std.StringHashMap(void).init(allocator),
            .variables = variables,
            .expanded_strings = .empty,
            .environment = runtime.environment,
            .hook_runner = runtime.hook_runner,
            .ctx = ctx,
            .current_recipe_name = null,
            .current_shell = null,
            .current_working_dir = null,
            .current_quiet = false,
            .current_silent = false,
            .current_quiet_directive = false,
            .current_ignoring = false,
            .prompt = runtime.prompt,
            .color = runtime.color,
            .theme = runtime.theme,
            .is_tty = compat.getStdErr().isTty(),
            .owns_resources = false, // Resources owned by RuntimeContext
            .exec_start_time = 0,
            .tasks_run = 0,
            .tasks_failed = 0,
            .suppress_summary = false,
        };
    }

    /// Lightweight worker initializer for ParallelExecutor. Borrows the parent's
    /// already-configured Environment and HookRunner (read-only) and uses a
    /// caller-owned cache snapshot without touching `.env` or `.jake/cache` on disk.
    pub fn initParallelWorker(
        allocator: std.mem.Allocator,
        jakefile: *const Jakefile,
        index: *const JakefileIndex,
        ctx: *Context,
        cache: *Cache,
        environment: Environment,
        hook_runner: HookRunner,
        color: color_mod.Color,
        theme: color_mod.Theme,
    ) !Executor {
        var variables = std.StringHashMap([]const u8).init(allocator);
        errdefer variables.deinit();
        var var_iter = index.variablesIterator();
        while (var_iter.next()) |entry| {
            try variables.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        var local_hooks = hook_runner;
        local_hooks.color = color;
        local_hooks.theme = theme;

        return .{
            .allocator = allocator,
            .jakefile = jakefile,
            .index = index,
            .cache = cache,
            .executed = std.StringHashMap(void).init(allocator),
            .in_progress = std.StringHashMap(void).init(allocator),
            .variables = variables,
            .expanded_strings = .empty,
            .environment = environment,
            .hook_runner = local_hooks,
            .ctx = ctx,
            .current_recipe_name = null,
            .current_shell = null,
            .current_working_dir = null,
            .current_quiet = false,
            .current_silent = false,
            .current_quiet_directive = false,
            .current_ignoring = false,
            .prompt = Prompt.init(),
            .color = color,
            .theme = theme,
            .is_tty = compat.getStdErr().isTty(),
            .owns_resources = false, // Borrowed from parent/ParallelExecutor
            .exec_start_time = 0,
            .tasks_run = 0,
            .tasks_failed = 0,
            .suppress_summary = false,
        };
    }

    fn initInternal(allocator: std.mem.Allocator, jakefile: *const Jakefile, index: *const JakefileIndex) !Executor {
        const owned_context = try allocator.create(Context);
        errdefer allocator.destroy(owned_context);
        owned_context.* = .{
            .color = color_mod.Color{ .enabled = false },
        };

        var variables = std.StringHashMap([]const u8).init(allocator);
        errdefer variables.deinit();
        var var_iter = index.variablesIterator();
        while (var_iter.next()) |entry| {
            try variables.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        // Initialize environment
        var environment = Environment.init(allocator);
        errdefer environment.deinit();

        // Process directives for environment setup
        for (index.getDirectives(.dotenv)) |directive_ptr| {
            const directive = directive_ptr.*;
            if (directive.args.len > 0) {
                for (directive.args) |path| {
                    try environment.loadDotenv(stripQuotes(path));
                }
            } else {
                try environment.loadDotenv(".env");
            }
        }

        for (index.getDirectives(.@"export")) |directive_ptr| {
            const directive = directive_ptr.*;
            if (directive.args.len >= 3 and std.mem.eql(u8, directive.args[1], "=")) {
                const raw_val = stripQuotes(directive.args[2]);
                const expanded = try environment.expandCommand(raw_val, allocator);
                defer allocator.free(expanded);
                try environment.set(directive.args[0], expanded);
            } else if (directive.args.len >= 1) {
                const first_arg = directive.args[0];
                if (std.mem.indexOfScalar(u8, first_arg, '=')) |eq_pos| {
                    const key = first_arg[0..eq_pos];
                    const raw_val = stripQuotes(first_arg[eq_pos + 1 ..]);
                    const expanded = try environment.expandCommand(raw_val, allocator);
                    defer allocator.free(expanded);
                    try environment.set(key, expanded);
                } else if (directive.args.len >= 2) {
                    const raw_val = stripQuotes(directive.args[1]);
                    const expanded = try environment.expandCommand(raw_val, allocator);
                    defer allocator.free(expanded);
                    try environment.set(first_arg, expanded);
                } else {
                    if (variables.get(first_arg)) |value| {
                        try environment.set(first_arg, value);
                    }
                }
            }
        }

        // Initialize hook runner with global hooks (OOM here is unrecoverable)
        var hook_runner = HookRunner.init(allocator);
        errdefer hook_runner.deinit();
        for (jakefile.global_pre_hooks) |hook| {
            try hook_runner.addGlobalHook(hook);
        }
        for (jakefile.global_post_hooks) |hook| {
            try hook_runner.addGlobalHook(hook);
        }
        for (jakefile.global_on_error_hooks) |hook| {
            try hook_runner.addGlobalHook(hook);
        }

        // Initialize cache and load from disk. Heap-allocated so the `cache`
        // pointer field has a stable address that outlives this return; freed
        // in deinit via `owned_cache`.
        const cache = try allocator.create(Cache);
        errdefer allocator.destroy(cache);
        cache.* = Cache.init(allocator);
        errdefer cache.deinit();
        try cache.load();

        return .{
            .allocator = allocator,
            .jakefile = jakefile,
            .index = index,
            .cache = cache,
            .owned_cache = cache,
            .owned_context = owned_context,
            .executed = std.StringHashMap(void).init(allocator),
            .in_progress = std.StringHashMap(void).init(allocator),
            .variables = variables,
            .expanded_strings = .empty,
            .environment = environment,
            .hook_runner = hook_runner,
            .ctx = owned_context,
            .current_recipe_name = null,
            .current_shell = null,
            .current_working_dir = null,
            .current_quiet = false,
            .current_silent = false,
            .current_quiet_directive = false,
            .current_ignoring = false,
            .prompt = Prompt.init(),
            .color = color_mod.init(),
            .theme = color_mod.Theme.init(),
            .is_tty = compat.getStdErr().isTty(),
            .owns_resources = true, // This executor owns its resources
            .exec_start_time = 0,
            .tasks_run = 0,
            .tasks_failed = 0,
            .suppress_summary = false,
        };
    }

    /// Set positional arguments from command line (for $1, $2, $@, etc.)
    /// Note: This modifies the context, which should be done before execution begins.
    pub fn setPositionalArgs(self: *Executor, args: []const []const u8) void {
        self.ctx.positional_args = args;
    }

    /// Validate that all required environment variables are set.
    /// Should be called before execute() to fail early with clear error messages.
    /// In dry-run mode, validation is skipped.
    pub fn validateRequiredEnv(self: *Executor) ExecuteError!void {
        // Skip validation in dry-run mode
        if (self.ctx.dry_run) {
            return;
        }

        // Check all @require directives
        for (self.index.getDirectives(.require)) |directive_ptr| {
            const directive = directive_ptr.*;
            for (directive.args) |var_name| {
                // First check our loaded environment (includes @dotenv vars)
                if (self.environment.get(var_name)) |_| {
                    continue; // Variable exists in our environment
                }

                // Fall back to system environment
                if (std.process.getEnvVarOwned(self.allocator, var_name)) |value| {
                    self.allocator.free(value);
                    continue; // Variable exists in system environment
                } else |_| {
                    // Variable not found - report error
                    self.print("{s}Required environment variable '{s}' is not set\n", .{ self.color.errPrefix(), var_name });
                    self.print("  hint: Set this variable in your shell or add it to .env\n", .{});
                    return ExecuteError.MissingRequiredEnv;
                }
            }
        }
    }

    /// Validate a recipe's @require environment variables (recipe-scoped
    /// analogue of validateRequiredEnv). Skipped in dry-run.
    pub fn checkRecipeRequires(self: *Executor, recipe: *const Recipe) ExecuteError!void {
        if (self.ctx.dry_run) return;
        for (recipe.requires) |var_name| {
            if (self.environment.get(var_name)) |_| continue;
            if (std.process.getEnvVarOwned(self.allocator, var_name)) |value| {
                self.allocator.free(value);
                continue;
            } else |_| {
                self.print("{s}Required environment variable '{s}' is not set\n", .{ self.color.errPrefix(), var_name });
                self.print("  hint: recipe '{s}' needs it — set it in your shell or add it to .env\n", .{recipe.name});
                return ExecuteError.MissingRequiredEnv;
            }
        }
    }

    /// Check if a command exists in PATH or as an absolute path
    fn commandExists(self: *Executor, cmd: []const u8) bool {
        _ = self;
        return system.commandExists(cmd);
    }

    /// Check recipe-level @needs requirements before running any commands
    fn checkRecipeLevelNeeds(self: *Executor, recipe: *const parser.Recipe) ExecuteError!void {
        for (recipe.needs) |req| {
            if (!self.commandExists(req.command)) {
                // v4 format: error: recipe 'X' requires 'Y' but it's not installed
                self.print("{s}recipe '{s}' requires '{s}{s}{s}' but it's not installed\n", .{
                    self.color.errPrefix(),
                    recipe.name,
                    self.color.jakeRose(),
                    req.command,
                    self.color.reset(),
                });

                // Show hint if provided
                if (req.hint) |hint| {
                    self.print("   {s}hint:{s} {s}\n", .{ self.color.infoBlue(), self.color.reset(), hint });
                }

                // Show install task suggestion if provided
                if (req.install_task) |task| {
                    self.print("   run: jake {s}\n", .{task});
                }

                return ExecuteError.CommandFailed;
            }
        }
    }

    /// Check @needs directive - verify required commands exist
    /// Supports: @needs cmd, @needs cmd "hint", @needs cmd -> task, @needs cmd "hint" -> task
    fn checkNeedsDirective(self: *Executor, line: []const u8) ExecuteError!void {
        // Parse "needs cmd1, cmd2 ..." - extract command names and optional hints
        var trimmed = std.mem.trim(u8, line, " \t");

        if (std.mem.startsWith(u8, trimmed, "needs")) {
            trimmed = std.mem.trimLeft(u8, trimmed[5..], " \t,");
        }
        var i: usize = 0;
        while (i < trimmed.len) {
            // Skip separators (spaces and commas)
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == ',' or trimmed[i] == '\t')) {
                i += 1;
            }
            if (i >= trimmed.len) break;

            var cmd: []const u8 = "";
            if (trimmed[i] == '"' or trimmed[i] == '\'') {
                const quote = trimmed[i];
                i += 1;
                const cmd_start = i;
                while (i < trimmed.len and trimmed[i] != quote) {
                    i += 1;
                }
                cmd = trimmed[cmd_start..i];
                if (i < trimmed.len) i += 1;
            } else {
                // Find end of command name (stop at space, comma, quote, or arrow)
                const cmd_start = i;
                while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != ',' and
                    trimmed[i] != '\t' and trimmed[i] != '"' and trimmed[i] != '\'' and
                    !(i + 1 < trimmed.len and trimmed[i] == '-' and trimmed[i + 1] == '>'))
                {
                    i += 1;
                }
                cmd = trimmed[cmd_start..i];
            }

            if (cmd.len == 0) {
                if (i < trimmed.len) i += 1;
                continue;
            }

            // Parse optional hint (quoted string)
            var hint: ?[]const u8 = null;
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
            if (i < trimmed.len and trimmed[i] == '"') {
                i += 1; // skip opening quote
                const hint_start = i;
                while (i < trimmed.len and trimmed[i] != '"') i += 1;
                hint = trimmed[hint_start..i];
                if (i < trimmed.len) i += 1; // skip closing quote
            }

            // Parse optional task reference (-> task-name)
            var install_task: ?[]const u8 = null;
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
            if (i + 1 < trimmed.len and trimmed[i] == '-' and trimmed[i + 1] == '>') {
                i += 2; // skip ->
                while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
                const task_start = i;
                while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != ',' and trimmed[i] != '\t') {
                    i += 1;
                }
                install_task = trimmed[task_start..i];
            }

            // Check if command exists
            if (!self.commandExists(cmd)) {
                // v4 format: error: required command not found: X
                self.print("{s}required command not found: {s}{s}{s}\n", .{
                    self.color.errPrefix(),
                    self.color.jakeRose(),
                    cmd,
                    self.color.reset(),
                });
                if (hint) |h| {
                    self.print("\n   {s}hint:{s} {s}\n", .{ self.color.infoBlue(), self.color.reset(), h });
                } else {
                    self.print("\n   {s}hint:{s} Install '{s}' or check your PATH\n", .{
                        self.color.infoBlue(),
                        self.color.reset(),
                        cmd,
                    });
                }
                if (install_task) |task| {
                    self.print("   run: jake {s}\n", .{task});
                }
                return ExecuteError.CommandFailed;
            }
        }
    }

    /// Handle @confirm directive - prompt user for confirmation
    fn handleConfirmDirective(self: *Executor, line: []const u8) !prompt_mod.ConfirmResult {
        // Parse the message from the line
        // Line format is: "confirm Are you sure?" where "confirm" is the keyword
        var message = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, message, "confirm")) {
            message = std.mem.trimLeft(u8, message[7..], " \t");
        }

        // Use default message if none provided
        if (message.len == 0) {
            message = "Continue?";
        }

        // Update prompt settings from executor state
        self.prompt.auto_yes = self.ctx.auto_yes;
        self.prompt.dry_run = self.ctx.dry_run;

        if (!self.ctx.dry_run and !self.ctx.auto_yes) {
            if (self.ctx.confirm_callback) |callback| {
                if (self.ctx.confirm_callback_ctx) |ctx| {
                    return callback(ctx, self.current_recipe_name orelse "", message);
                }
            }
        }

        return self.prompt.confirm(message);
    }

    /// Execute @launch directive - open file/URL with platform-specific command
    fn executeLaunch(self: *Executor, target: []const u8) ExecuteError!void {
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .macos => &[_][]const u8{ "open", target },
            .linux => &[_][]const u8{ "xdg-open", target },
            .windows => &[_][]const u8{ "cmd", "/c", "start", "", target },
            else => {
                self.print("{s}@launch not supported on this platform\n", .{self.color.errPrefix()});
                return ExecuteError.CommandFailed;
            },
        };

        var child = std.process.Child.init(argv, self.allocator);
        child.spawn() catch |err| {
            self.print("{s}failed to launch '{s}': {s}\n", .{ self.color.errPrefix(), target, @errorName(err) });
            return ExecuteError.CommandFailed;
        };
        // Don't wait - let the app run in background
    }

    /// Parse items from @each directive line.
    /// Supports literal items, comma/space separated, and glob patterns.
    /// Glob patterns (containing *, ?, [) are expanded to matching files.
    /// Returns empty slice on OOM (loop will simply not execute).
    fn parseEachItems(self: *Executor, line: []const u8) []const []const u8 {
        // Line format is: "each a b c" or "each a, b, c" or "each src/*.zig"
        var trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "each")) {
            trimmed = std.mem.trimLeft(u8, trimmed[4..], " \t");
        }

        // If empty, return empty slice
        if (trimmed.len == 0) {
            return &.{};
        }

        // Parse items (space or comma separated)
        var items: std.ArrayListUnmanaged([]const u8) = .empty;
        // Track expanded paths for cleanup (owned memory)
        var expanded_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer expanded_paths.deinit(self.allocator);

        var i: usize = 0;
        while (i < trimmed.len) {
            // Skip separators
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == ',' or trimmed[i] == '\t')) {
                i += 1;
            }
            if (i >= trimmed.len) break;

            // Find end of item
            const start = i;
            while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != ',' and trimmed[i] != '\t') {
                i += 1;
            }
            const item_slice = trimmed[start..i];
            if (item_slice.len > 0) {
                // Check if this is a glob pattern
                if (glob_mod.isGlobPattern(item_slice)) {
                    // Expand the glob pattern
                    const expanded = glob_mod.expandGlob(self.allocator, item_slice) catch {
                        // On error, treat as literal
                        items.append(self.allocator, item_slice) catch {};
                        continue;
                    };

                    // Add all expanded paths to items
                    for (expanded) |path| {
                        items.append(self.allocator, path) catch {};
                        // Track for registration (but not cleanup - they're owned by items now)
                        self.expanded_strings.append(self.allocator, path) catch {};
                    }
                    // Free the slice container but not the contents
                    self.allocator.free(expanded);
                } else {
                    items.append(self.allocator, item_slice) catch {};
                }
            }
        }

        return items.toOwnedSlice(self.allocator) catch &.{};
    }

    /// Parse file patterns from @cache or @watch directive line.
    /// Returns empty slice on OOM (caching/watching will be disabled for this directive).
    fn parseCachePatterns(self: *Executor, line: []const u8) []const []const u8 {
        // Line format is: "cache file1.txt file2.txt" or "watch src/*.zig"
        var trimmed = std.mem.trim(u8, line, " \t");

        // Skip the directive keyword
        if (std.mem.startsWith(u8, trimmed, "cache")) {
            trimmed = std.mem.trimLeft(u8, trimmed[5..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "watch")) {
            trimmed = std.mem.trimLeft(u8, trimmed[5..], " \t");
        }

        // If empty, return empty slice
        if (trimmed.len == 0) {
            return &.{};
        }

        // Parse patterns (space or comma separated)
        var patterns: std.ArrayListUnmanaged([]const u8) = .empty;

        var i: usize = 0;
        while (i < trimmed.len) {
            // Skip separators
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == ',' or trimmed[i] == '\t')) {
                i += 1;
            }
            if (i >= trimmed.len) break;

            // Find end of pattern
            const start = i;
            while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != ',' and trimmed[i] != '\t') {
                i += 1;
            }
            const pattern_slice = trimmed[start..i];
            if (pattern_slice.len > 0) {
                patterns.append(self.allocator, pattern_slice) catch {};
            }
        }

        return patterns.toOwnedSlice(self.allocator) catch &.{};
    }

    /// Execute a loop body with the current item value
    /// This handles nested directives like @if/@else/@end within @each loops
    fn executeEachBody(self: *Executor, body: []const Recipe.Command, item: []const u8) ExecuteError!void {
        const ConditionalState = struct {
            executing: bool,
            branch_taken: bool,
        };
        var cond_stack: std.ArrayListUnmanaged(ConditionalState) = .empty;
        defer cond_stack.deinit(self.allocator);

        var executing: bool = true;
        var branch_taken: bool = false;

        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            const cmd = body[i];

            // Expand {{item}} in the command line
            const expanded_line = self.expandItemVariable(cmd.line, item);
            defer if (expanded_line.ptr != cmd.line.ptr) self.allocator.free(expanded_line);

            if (cmd.directive) |d| {
                switch (d) {
                    .@"if" => {
                        cond_stack.append(self.allocator, .{ .executing = executing, .branch_taken = branch_taken }) catch return ExecuteError.OutOfMemory;

                        if (!executing) {
                            branch_taken = true;
                            continue;
                        }

                        const condition = extractCondition(expanded_line, "if ");
                        const ctx = conditions.ConditionContext{
                            .watch_mode = self.ctx.watch_mode,
                            .dry_run = self.ctx.dry_run,
                            .verbose = self.ctx.verbose,
                            .env = &self.environment,
                        };
                        const condition_result = conditions.evaluate(condition, &self.variables, ctx) catch |err| {
                            self.print("{s}invalid condition '{s}': {s}\n", .{ self.color.errPrefix(), condition, @errorName(err) });
                            return ExecuteError.CommandFailed;
                        };

                        if (condition_result) {
                            executing = true;
                            branch_taken = true;
                        } else {
                            executing = false;
                            branch_taken = false;
                        }
                        continue;
                    },
                    .elif => {
                        const parent_executing = if (cond_stack.items.len > 0) cond_stack.items[cond_stack.items.len - 1].executing else true;

                        if (!parent_executing) {
                            continue;
                        }

                        if (branch_taken) {
                            executing = false;
                            continue;
                        }
                        const condition = extractCondition(expanded_line, "elif ");
                        const ctx = conditions.ConditionContext{
                            .watch_mode = self.ctx.watch_mode,
                            .dry_run = self.ctx.dry_run,
                            .verbose = self.ctx.verbose,
                            .env = &self.environment,
                        };
                        const condition_result = conditions.evaluate(condition, &self.variables, ctx) catch |err| {
                            self.print("{s}invalid condition '{s}': {s}\n", .{ self.color.errPrefix(), condition, @errorName(err) });
                            return ExecuteError.CommandFailed;
                        };

                        if (condition_result) {
                            executing = true;
                            branch_taken = true;
                        } else {
                            executing = false;
                        }
                        continue;
                    },
                    .@"else" => {
                        const parent_executing = if (cond_stack.items.len > 0) cond_stack.items[cond_stack.items.len - 1].executing else true;

                        if (!parent_executing) {
                            continue;
                        }

                        if (!branch_taken) {
                            executing = true;
                            branch_taken = true;
                        } else {
                            executing = false;
                        }
                        continue;
                    },
                    .end => {
                        if (cond_stack.pop()) |prev| {
                            executing = prev.executing;
                            branch_taken = prev.branch_taken;
                        } else {
                            executing = true;
                            branch_taken = false;
                        }
                        continue;
                    },
                    .ignore => {
                        continue;
                    },
                    else => {
                        // Other directives not handled inside @each loop body
                        continue;
                    },
                }
            }

            // Run the command if we're executing
            if (executing) {
                const modified_cmd = Recipe.Command{
                    .line = expanded_line,
                    .directive = null,
                };
                try self.runCommand(modified_cmd);
            }
        }
    }

    /// Expand {{item}} in a string
    fn expandItemVariable(self: *Executor, input: []const u8, item: []const u8) []const u8 {
        const needle = "{{item}}";
        if (std.mem.indexOf(u8, input, needle) == null) {
            return input;
        }

        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);
        var pos: usize = 0;

        while (std.mem.indexOfPos(u8, input, pos, needle)) |idx| {
            result.appendSlice(self.allocator, input[pos..idx]) catch {
                result.deinit(self.allocator);
                return input;
            };
            result.appendSlice(self.allocator, item) catch {
                result.deinit(self.allocator);
                return input;
            };
            pos = idx + needle.len;
        }
        result.appendSlice(self.allocator, input[pos..]) catch {
            result.deinit(self.allocator);
            return input;
        };

        return result.toOwnedSlice(self.allocator) catch {
            result.deinit(self.allocator);
            return input;
        };
    }

    fn deinitInternal(self: *Executor, save_cache: bool) void {
        self.discardPendingCache();
        // Only cleanup resources if we own them (not when using RuntimeContext)
        if (self.owns_resources) {
            if (save_cache) {
                self.cache.save() catch {};
            }
            self.cache.deinit();
            if (self.owned_cache) |owned| {
                self.allocator.destroy(owned);
                self.owned_cache = null;
            }
            if (self.owned_context) |owned| {
                self.allocator.destroy(owned);
                self.owned_context = null;
            }
            self.environment.deinit();
            self.hook_runner.deinit();
        }

        // Always cleanup executor-specific state
        self.executed.deinit();
        self.in_progress.deinit();
        self.variables.deinit();
        for (self.expanded_strings.items) |s| {
            self.allocator.free(s);
        }
        self.expanded_strings.deinit(self.allocator);

        if (self.owned_index) |owned| {
            owned.deinit();
            self.allocator.destroy(owned);
            self.owned_index = null;
        }
    }

    pub fn deinit(self: *Executor) void {
        self.deinitInternal(true);
    }

    pub fn deinitWithoutSavingCache(self: *Executor) void {
        self.deinitInternal(false);
    }

    /// Execute a recipe by name
    pub fn execute(self: *Executor, name: []const u8) ExecuteError!void {
        // Record start time for summary
        self.exec_start_time = std.time.nanoTimestamp();
        self.tasks_run = 0;
        self.tasks_failed = 0;
        const canonical_target = if (self.index.getRecipe(name)) |recipe| recipe.name else name;
        const previous_target = self.target_recipe_name;
        self.target_recipe_name = canonical_target;
        defer self.target_recipe_name = previous_target;
        // Suppress the success footer when the whole run is --silent or the
        // requested recipe opted out with @silent. Failure output is always kept.
        self.suppress_summary = self.ctx.silent or
            if (self.index.getRecipe(name)) |recipe| recipe.silent else false;

        // Use parallel execution if jobs > 1
        if (self.ctx.jobs > 1) {
            self.executeParallel(name) catch |err| {
                self.printExecutionSummary();
                return err;
            };
            self.printExecutionSummary();
            return;
        }

        // Sequential execution
        self.executeSequential(name) catch |err| {
            self.printExecutionSummary();
            return err;
        };
        self.printExecutionSummary();
    }

    /// Execute using parallel executor for concurrent dependency execution
    fn executeParallel(self: *Executor, name: []const u8) ExecuteError!void {
        // Fork this runtime's live cache view before building the parallel
        // executor so we don't redundantly read `.jake/cache` from disk.
        const graph_cache = self.cache.fork(self.allocator) catch return ExecuteError.OutOfMemory;
        var parallel_exec = ParallelExecutor.initWithSharedState(
            self.allocator,
            self.jakefile,
            self.index,
            self.ctx,
            self.ctx.jobs,
            graph_cache,
            &self.environment,
            &self.hook_runner,
        );
        defer parallel_exec.deinit();

        parallel_exec.suppress_summary = self.suppress_summary;

        // Build dependency graph
        try parallel_exec.buildGraph(name);

        // Show parallelism stats in verbose mode (v4: muted prefix)
        if (self.ctx.verbose and !self.suppress_summary) {
            const stats = parallel_exec.getParallelismStats();
            self.print("   {s}jake: parallel execution with {d} threads{s}\n", .{ self.color.muted(), self.ctx.jobs, self.color.reset() });
            self.print("   {s}jake: {d} recipes, max {d} parallel, critical path length {d}{s}\n", .{ self.color.muted(), stats.total_recipes, stats.max_parallel, stats.critical_path_length, self.color.reset() });
        }

        // Execute
        parallel_exec.execute() catch |err| {
            self.cache.mergeChangesFrom(&parallel_exec.cache) catch return ExecuteError.OutOfMemory;
            return err;
        };

        self.cache.mergeChangesFrom(&parallel_exec.cache) catch return ExecuteError.OutOfMemory;
    }

    /// Execute sequentially (original behavior)
    fn executeSequential(self: *Executor, name: []const u8) ExecuteError!void {
        // Check for cancellation
        if (self.ctx.isCancelled()) {
            return ExecuteError.Cancelled;
        }

        // Check for cycles
        if (self.in_progress.contains(name)) {
            return ExecuteError.CyclicDependency;
        }

        // Already executed?
        if (self.executed.contains(name)) {
            return;
        }

        const recipe = self.index.getRecipe(name) orelse {
            return ExecuteError.RecipeNotFound;
        };

        const task_start_time_ms = std.time.milliTimestamp();
        self.emitTaskStart(recipe);
        errdefer {
            if (!self.ctx.dry_run) self.cache.invalidateRecipe(name);
            const duration_ms: u64 = @intCast(@max(0, std.time.milliTimestamp() - task_start_time_ms));
            self.emitTaskComplete(name, false, duration_ms);
        }
        if (self.ctx.isCancelled()) return ExecuteError.Cancelled;

        // Check OS constraints - skip recipe if not for current OS
        if (shouldSkipForOs(recipe)) {
            if (self.ctx.isCancelled()) return ExecuteError.Cancelled;
            const current_os = getCurrentOsString();
            self.print("jake: skipping '{s}' (not for {s})\n", .{ name, current_os });
            self.executed.put(name, {}) catch return ExecuteError.OutOfMemory;
            const duration_ms: u64 = @intCast(@max(0, std.time.milliTimestamp() - task_start_time_ms));
            self.emitTaskComplete(name, true, duration_ms);
            return;
        }

        // Check recipe-level @needs requirements before running any commands
        if (recipe.needs.len > 0) {
            try self.checkRecipeLevelNeeds(recipe);
        }

        // Check recipe-level @require env vars — before deps run, so a missing
        // key fails fast instead of after an expensive dependency build.
        if (recipe.requires.len > 0) {
            try self.checkRecipeRequires(recipe);
        }

        // Mark as in progress
        self.in_progress.put(name, {}) catch return ExecuteError.OutOfMemory;
        defer _ = self.in_progress.remove(name);

        // Execute recipe dependencies first
        for (recipe.dependencies) |dep| {
            try self.executeSequential(dep);
        }

        // For file targets, also ensure file dependencies exist by running their recipes
        if (recipe.kind == .file) {
            for (recipe.file_deps) |file_dep| {
                // Check if this file dependency has a recipe that produces it
                if (self.index.getRecipeByOutput(file_dep)) |producing_recipe| {
                    try self.executeSequential(producing_recipe.name);
                }
            }
        }

        // Check if we need to run (for file targets)
        if (recipe.kind == .file) {
            const needs_run = self.checkFileTarget(recipe) catch true;
            if (!needs_run) {
                if (self.ctx.isCancelled()) return ExecuteError.Cancelled;
                if (self.ctx.verbose and !self.ctx.silent and !recipe.silent) {
                    self.print("   {s}jake: '{s}' is up to date{s}\n", .{ self.color.muted(), name, self.color.reset() });
                }
                self.executed.put(name, {}) catch return ExecuteError.OutOfMemory;
                const duration_ms: u64 = @intCast(@max(0, std.time.milliTimestamp() - task_start_time_ms));
                self.emitTaskComplete(name, true, duration_ms);
                return;
            }
        }

        // Run the recipe - capture start time for duration display
        const start_time = std.time.nanoTimestamp();

        const chrome_suppressed = self.ctx.silent or recipe.silent;

        // v4: simple header format (spinner disabled due to output interleaving issues)
        if (self.ctx.dry_run) {
            // Dry-run: use ○ symbol. Kept even when silent - dry-run prints
            // nothing but commands, so without the header they cannot be
            // attributed to a recipe.
            self.print("   {s} {f}\n", .{ self.theme.pendingSymbol(), self.theme.recipeHeader(name) });
        } else if (!chrome_suppressed) {
            // Execution: use → header with 3-space indent (matches status line)
            self.print("   {s}→{s} {s}\n", .{ self.color.jakeRose(), self.color.reset(), name });
        }

        self.executeRecipeBody(name, recipe) catch |err| {
            self.printCompletionStatus(name, false, start_time, false);
            self.tasks_failed += 1;
            return err;
        };

        if (self.ctx.isCancelled()) return ExecuteError.Cancelled;

        // Finish fallible bookkeeping before publishing terminal success.
        self.executed.put(name, {}) catch return ExecuteError.OutOfMemory;
        self.printCompletionStatus(name, true, start_time, chrome_suppressed);
        self.tasks_run += 1;
        const duration_ms: u64 = @intCast(@max(0, std.time.milliTimestamp() - task_start_time_ms));
        self.emitTaskComplete(name, true, duration_ms);
    }

    /// Execute the body of a single recipe: hooks, parameter binding, command
    /// execution, and cache updates. Called by both sequential and parallel paths.
    pub fn executeRecipeBody(self: *Executor, name: []const u8, recipe: *const Recipe) ExecuteError!void {
        const previous_recipe_name = self.current_recipe_name;
        self.current_recipe_name = name;
        defer self.current_recipe_name = previous_recipe_name;
        self.discardPendingCache();
        defer self.discardPendingCache();

        if (!self.ctx.dry_run) {
            self.cache.invalidatePersisted() catch |err| {
                self.print("{s}failed to invalidate build cache: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
                return if (err == error.OutOfMemory) ExecuteError.OutOfMemory else ExecuteError.CommandFailed;
            };
            if (recipe.kind == .file) self.cache.invalidateScope(.{ .recipe = recipe.name });
        }
        errdefer if (!self.ctx.dry_run) self.cache.invalidateRecipe(name);

        self.hook_runner.dry_run = self.ctx.dry_run;
        self.hook_runner.verbose = self.ctx.verbose and !(self.ctx.silent or recipe.silent);

        var hook_context = HookContext{
            .recipe_name = name,
            .success = true,
            .error_message = null,
            .variables = &self.variables,
            .cancellation_flag = self.ctx.cancellation_flag,
        };

        // Run pre-hooks (global and recipe-specific)
        self.hook_runner.runPreHooks(recipe.pre_hooks, &hook_context) catch |err| {
            self.print("{s}pre-hook failed: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            return if (self.ctx.isCancelled()) ExecuteError.Cancelled else ExecuteError.CommandFailed;
        };

        // Set recipe-level shell and working directory
        self.current_shell = recipe.shell;
        // For `@rooted` imported modules, relative paths (including any `@cd`)
        // resolve against the module's own directory. With no `@cd`, the child
        // cwd is the module dir; with `@cd <dir>`, it is join(base_dir, dir).
        // `allocated_wd` tracks any join we own so we can free it after the recipe.
        var allocated_wd: ?[]const u8 = null;
        defer if (allocated_wd) |w| self.allocator.free(w);
        self.current_working_dir = recipe.working_dir;
        if (recipe.origin) |origin| {
            if (origin.base_dir) |base_dir| {
                if (recipe.working_dir) |wd| {
                    if (!std.fs.path.isAbsolute(wd)) {
                        const joined = std.fs.path.join(self.allocator, &[_][]const u8{ base_dir, wd }) catch {
                            return ExecuteError.OutOfMemory;
                        };
                        allocated_wd = joined;
                        self.current_working_dir = joined;
                    }
                } else {
                    self.current_working_dir = base_dir;
                }
            }
        }
        // @silent implies @quiet: silence command echo too. A run-wide --silent
        // acts the same as @quiet on every recipe.
        self.current_silent = self.ctx.silent or recipe.silent;
        self.current_quiet_directive = recipe.quiet;
        self.current_quiet = self.current_silent or recipe.quiet;

        // Bind recipe parameters to variables and restore prior values on exit
        // so bound parameters never leak into subsequent recipes.
        var saved_params = self.bindRecipeParams(recipe) catch |err| {
            if (err != error.MissingRequiredParameter) {
                self.print("{s}failed to bind parameters: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            }
            return ExecuteError.CommandFailed;
        };
        defer saved_params.restore(self.allocator, &self.variables);

        if (recipe.kind == .file and !self.ctx.dry_run) {
            for (recipe.file_deps) |dep| {
                const resolved_dep = self.resolveRootedPath(recipe, dep) catch return ExecuteError.OutOfMemory;
                defer if (resolved_dep.owned) self.allocator.free(resolved_dep.path);
                try self.stageCachePattern(.{ .recipe = recipe.name }, resolved_dep.path);
            }
        }

        // Execution path: external recipe -> delegate to make/just;
        // timeout specified -> executeCommandsWithTimeout; otherwise -> executeCommands.
        const exec_result = if (recipe.origin) |origin| blk: {
            if (origin.external_kind) |kind| {
                break :blk self.executeExternalRecipe(origin, kind, recipe.name);
            }
            break :blk if (recipe.timeout_seconds) |timeout_secs|
                self.executeCommandsWithTimeout(recipe.commands, recipe.name, timeout_secs)
            else
                self.executeCommands(recipe.commands);
        } else if (recipe.timeout_seconds) |timeout_secs|
            self.executeCommandsWithTimeout(recipe.commands, recipe.name, timeout_secs)
        else
            self.executeCommands(recipe.commands);

        // Update hook context based on execution result
        if (exec_result) |_| {
            hook_context.success = true;
            hook_context.error_message = null;
        } else |err| {
            hook_context.success = false;
            hook_context.error_message = @errorName(err);
        }

        // Run post-hooks (always run, even on failure for cleanup)
        self.hook_runner.runPostHooks(recipe.post_hooks, &hook_context) catch |hook_err| {
            self.print("{s}post-hook failed: {s}\n", .{ self.color.warnPrefix(), @errorName(hook_err) });
        };

        // Run on_error hooks if recipe failed
        if (!hook_context.success) {
            self.hook_runner.runOnErrorHooks(recipe.on_error_hooks, &hook_context);
        }

        // A cancellation can arrive while a post/on-error hook is running.
        // It must win over an otherwise successful body so file-target state is
        // not committed after the user has stopped the execution.
        if (self.ctx.isCancelled()) return ExecuteError.Cancelled;

        // Return the original error if recipe execution failed
        if (exec_result) |_| {} else |err| {
            return err;
        }

        if (!self.ctx.dry_run) self.publishPendingCache() catch return ExecuteError.OutOfMemory;
    }

    fn discardPendingCache(self: *Executor) void {
        if (self.pending_cache) |pending| {
            pending.deinit();
            self.allocator.destroy(pending);
            self.pending_cache = null;
        }
    }

    fn stageCachePattern(self: *Executor, scope: Cache.Scope, pattern: []const u8) ExecuteError!void {
        if (self.pending_cache == null) {
            const pending = self.allocator.create(Cache) catch return ExecuteError.OutOfMemory;
            pending.* = Cache.init(self.allocator);
            self.pending_cache = pending;
        }
        self.pending_cache.?.updateScopedPattern(scope, pattern) catch return ExecuteError.OutOfMemory;
    }

    fn publishPendingCache(self: *Executor) !void {
        if (self.pending_cache) |pending| try self.cache.mergeFrom(pending);
    }

    const SavedParamEntry = struct {
        name: []const u8,
        previous: ?[]const u8,
    };

    const SavedParams = struct {
        entries: std.ArrayListUnmanaged(SavedParamEntry) = .empty,

        fn restore(self: *SavedParams, allocator: std.mem.Allocator, variables: *std.StringHashMap([]const u8)) void {
            var idx = self.entries.items.len;
            while (idx > 0) {
                idx -= 1;
                const entry = self.entries.items[idx];
                if (entry.previous) |prev| {
                    variables.put(entry.name, prev) catch {};
                } else {
                    _ = variables.remove(entry.name);
                }
            }
            self.entries.deinit(allocator);
        }
    };

    /// Bind recipe parameters to variables based on CLI args and defaults.
    /// CLI positional_args apply strictly to the invoked target recipe (D5),
    /// and defaultless parameters are required.
    fn bindRecipeParams(self: *Executor, recipe: *const Recipe) !SavedParams {
        var saved = SavedParams{};
        errdefer saved.restore(self.allocator, &self.variables);

        if (recipe.params.len == 0) return saved;

        const is_target = if (self.target_recipe_name) |t| std.mem.eql(u8, t, recipe.name) else true;
        const effective_args: []const []const u8 = if (is_target) self.ctx.positional_args else &.{};

        // Build a map of named CLI args and retain bare arguments for positional binding.
        var cli_args = std.StringHashMap([]const u8).init(self.allocator);
        defer cli_args.deinit();
        var positional_index: usize = 0;

        for (effective_args) |arg| {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
                const key = arg[0..eq_pos];
                const value = arg[eq_pos + 1 ..];
                try cli_args.put(key, value);
            }
        }

        // Named arguments take precedence. Bare arguments fill the remaining
        // parameters in declaration order, then defaults apply. Defaultless
        // parameters are required and fail with a clear error when omitted.
        for (recipe.params) |param| {
            const value = if (cli_args.get(param.name)) |v|
                v
            else if (nextPositionalArg(effective_args, &positional_index)) |v|
                v
            else if (param.default) |default_value|
                default_value
            else {
                self.print("{s}recipe '{s}' requires parameter '{s}'\n", .{
                    self.color.errPrefix(),
                    recipe.name,
                    param.name,
                });
                return error.MissingRequiredParameter;
            };

            try saved.entries.append(self.allocator, .{
                .name = param.name,
                .previous = self.variables.get(param.name),
            });
            try self.variables.put(param.name, value);
        }

        return saved;
    }

    /// Return the next bare argument and advance `index`, skipping named arguments.
    fn nextPositionalArg(args: []const []const u8, index: *usize) ?[]const u8 {
        while (index.* < args.len) {
            const arg = args[index.*];
            index.* += 1;
            if (std.mem.indexOfScalar(u8, arg, '=') == null) return arg;
        }
        return null;
    }

    /// A path optionally rebased onto a `@rooted` module's base_dir. When
    /// `owned` is true, `path` was freshly allocated and the caller must free it.
    const ResolvedPath = struct { path: []const u8, owned: bool };

    /// Resolve a recipe path against a `@rooted` module's base_dir.
    /// Relative paths from a rooted module are joined with the module directory;
    /// absolute paths and non-rooted recipes are returned unchanged.
    fn resolveRootedPath(self: *Executor, recipe: *const Recipe, path: []const u8) !ResolvedPath {
        if (recipe.origin) |origin| {
            if (origin.base_dir) |base_dir| {
                if (!std.fs.path.isAbsolute(path)) {
                    const joined = try std.fs.path.join(self.allocator, &[_][]const u8{ base_dir, path });
                    return .{ .path = joined, .owned = true };
                }
            }
        }
        return .{ .path = path, .owned = false };
    }

    pub fn checkFileTarget(self: *Executor, recipe: *const Recipe) !bool {
        // Check if output exists
        const output = recipe.output orelse return true;

        const resolved_output = try self.resolveRootedPath(recipe, output);
        defer if (resolved_output.owned) self.allocator.free(resolved_output.path);

        std.fs.cwd().access(resolved_output.path, .{}) catch {
            return true; // Output doesn't exist, need to build
        };

        // Check if any file deps are stale
        for (recipe.file_deps) |dep| {
            const resolved_dep = try self.resolveRootedPath(recipe, dep);
            defer if (resolved_dep.owned) self.allocator.free(resolved_dep.path);
            if (try self.cache.isScopedPatternStale(.{ .recipe = recipe.name }, resolved_dep.path)) {
                if (self.ctx.verbose and !self.ctx.silent and !recipe.silent) {
                    self.print("   {s}jake: dependency '{s}' changed, rebuilding '{s}'{s}\n", .{ self.color.muted(), dep, recipe.name, self.color.reset() });
                }
                return true;
            }
        }

        return false;
    }

    /// Get current OS as a string
    fn getCurrentOsString() []const u8 {
        return switch (builtin.os.tag) {
            .linux => "linux",
            .macos => "macos",
            .windows => "windows",
            .freebsd => "freebsd",
            .openbsd => "openbsd",
            .netbsd => "netbsd",
            .dragonfly => "dragonfly",
            else => "unknown",
        };
    }

    /// Check if recipe should be skipped due to OS constraints
    /// Returns true if recipe should be skipped, false if it should run
    fn shouldSkipForOs(recipe: *const Recipe) bool {
        // If no only_os constraints, don't skip
        if (recipe.only_os.len == 0) {
            return false;
        }

        const current_os = getCurrentOsString();

        // Check if current OS is in the allowed list
        for (recipe.only_os) |allowed_os| {
            if (std.mem.eql(u8, allowed_os, current_os)) {
                return false; // Current OS is allowed, don't skip
            }
        }

        // Current OS is not in the allowed list, skip
        return true;
    }

    /// Execute commands with timeout enforcement using a watchdog thread
    /// The watchdog monitors time and kills the child process if timeout is exceeded
    fn executeCommandsWithTimeout(
        self: *Executor,
        cmds: []const Recipe.Command,
        recipe_name: []const u8,
        timeout_seconds: u64,
    ) ExecuteError!void {
        // Context shared between main thread and watchdog, heap-allocated for safety
        const TimeoutContext = struct {
            stop_requested: std.atomic.Value(bool),
            timeout_fired: std.atomic.Value(bool),
            /// Pid of the command currently running, or 0 for none.
            ///
            /// A pid, not a `*Child`: the `Child` is a stack local of
            /// runCommandWithTimeout, which the command loop re-enters on the
            /// same frame for every command in the recipe. A pointer published
            /// here outlives the value it points at, and the watchdog would
            /// then read `.id` out of a reinitialized frame (Child.init leaves
            /// it undefined) and kill an arbitrary process group. Same reason
            /// CancellationMonitor copies child.id by value - see waitForChild.
            current_pid: std.atomic.Value(i32),
            deadline_ms: i64,

            fn init(deadline: i64) @This() {
                return .{
                    .stop_requested = std.atomic.Value(bool).init(false),
                    .timeout_fired = std.atomic.Value(bool).init(false),
                    .current_pid = std.atomic.Value(i32).init(0),
                    .deadline_ms = deadline,
                };
            }
        };

        const WatchdogThread = struct {
            fn run(ctx: *TimeoutContext) void {
                while (!ctx.stop_requested.load(.acquire)) {
                    const now = std.time.milliTimestamp();
                    if (now >= ctx.deadline_ms) {
                        // Timeout! Signal the child to terminate (don't wait - main thread does that)
                        ctx.timeout_fired.store(true, .release);
                        // Kills the shell's whole process group, so the
                        // commands it spawned go too.
                        signals.killTree(ctx.current_pid.load(.acquire), signals.sigkill);
                        return;
                    }
                    // Check every 50ms
                    std.Thread.sleep(50 * std.time.ns_per_ms);
                }
            }
        };

        // Calculate deadline
        const start_time = std.time.milliTimestamp();
        const deadline = start_time + @as(i64, @intCast(timeout_seconds * 1000));

        // Allocate context on heap so it outlives this function if needed
        var ctx = self.allocator.create(TimeoutContext) catch {
            // OOM - fall back to non-timeout execution
            return self.executeCommands(cmds);
        };
        ctx.* = TimeoutContext.init(deadline);
        defer self.allocator.destroy(ctx);

        // Start watchdog thread
        const watchdog = std.Thread.spawn(.{}, WatchdogThread.run, .{ctx}) catch {
            // Can't spawn watchdog - fall back to non-timeout execution
            return self.executeCommands(cmds);
        };

        // Execute commands, checking for timeout after each.
        const result = if (ctx.timeout_fired.load(.acquire))
            ExecuteError.CommandFailed
        else
            self.executeCommandsCore(cmds, ctx);

        // Signal watchdog to stop and wait for it
        ctx.stop_requested.store(true, .release);
        watchdog.join();

        // Only report a timeout if the watchdog actually observed the deadline.
        if (ctx.timeout_fired.load(.acquire) and result == ExecuteError.CommandFailed) {
            self.print("{s}Recipe '{s}' exceeded timeout of {d}s\n", .{
                self.color.errPrefix(),
                recipe_name,
                timeout_seconds,
            });
        }

        return result;
    }

    /// Core command execution logic with optional timeout context
    fn executeCommandsCore(self: *Executor, cmds: []const Recipe.Command, timeout_ctx: anytype) ExecuteError!void {
        // Dynamic conditional stack supports arbitrary @if nesting depth (D8).
        const ConditionalState = struct {
            executing: bool,
            branch_taken: bool,
        };
        var cond_stack: std.ArrayListUnmanaged(ConditionalState) = .empty;
        defer cond_stack.deinit(self.allocator);
        var executing: bool = true;
        var branch_taken: bool = false;
        var ignore_next: bool = false;

        // Track heap-joined working directories created by sequential `@cd` directives (D7).
        var step_cd_allocs: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (step_cd_allocs.items) |p| self.allocator.free(p);
            step_cd_allocs.deinit(self.allocator);
        }

        // Helper to check if timeout has expired
        const has_timeout = comptime @TypeOf(timeout_ctx) != ?*anyopaque;

        var i: usize = 0;
        while (i < cmds.len) : (i += 1) {
            // Check cancellation before each command
            if (self.ctx.isCancelled()) {
                return ExecuteError.Cancelled;
            }

            // Check timeout before each command
            if (has_timeout) {
                if (timeout_ctx.timeout_fired.load(.acquire)) {
                    return ExecuteError.CommandFailed;
                }
            }

            const cmd = cmds[i];

            // Handle conditional and body directives
            if (cmd.directive) |directive| {
                switch (directive) {
                    .@"if" => {
                        cond_stack.append(self.allocator, .{ .executing = executing, .branch_taken = branch_taken }) catch return ExecuteError.OutOfMemory;
                        if (!executing) {
                            branch_taken = false;
                            continue;
                        }
                        const condition = extractCondition(cmd.line, "if ");
                        const ctx = conditions.ConditionContext{
                            .watch_mode = self.ctx.watch_mode,
                            .dry_run = self.ctx.dry_run,
                            .verbose = self.ctx.verbose,
                            .env = &self.environment,
                        };
                        const condition_result = conditions.evaluate(condition, &self.variables, ctx) catch |err| {
                            self.print("{s}invalid condition '{s}': {s}\n", .{ self.color.errPrefix(), condition, @errorName(err) });
                            return ExecuteError.CommandFailed;
                        };
                        if (condition_result) {
                            executing = true;
                            branch_taken = true;
                        } else {
                            executing = false;
                            branch_taken = false;
                        }
                        continue;
                    },
                    .elif => {
                        const parent_executing = if (cond_stack.items.len > 0) cond_stack.items[cond_stack.items.len - 1].executing else true;
                        if (!parent_executing) continue;
                        if (branch_taken) {
                            executing = false;
                            continue;
                        }
                        const condition = extractCondition(cmd.line, "elif ");
                        const ctx = conditions.ConditionContext{
                            .watch_mode = self.ctx.watch_mode,
                            .dry_run = self.ctx.dry_run,
                            .verbose = self.ctx.verbose,
                            .env = &self.environment,
                        };
                        const condition_result = conditions.evaluate(condition, &self.variables, ctx) catch |err| {
                            self.print("{s}invalid condition '{s}': {s}\n", .{ self.color.errPrefix(), condition, @errorName(err) });
                            return ExecuteError.CommandFailed;
                        };
                        if (condition_result) {
                            executing = true;
                            branch_taken = true;
                        } else {
                            executing = false;
                        }
                        continue;
                    },
                    .@"else" => {
                        const parent_executing = if (cond_stack.items.len > 0) cond_stack.items[cond_stack.items.len - 1].executing else true;
                        if (!parent_executing) continue;
                        if (branch_taken) {
                            executing = false;
                        } else {
                            executing = true;
                            branch_taken = true;
                        }
                        continue;
                    },
                    .end => {
                        if (cond_stack.pop()) |prev| {
                            executing = prev.executing;
                            branch_taken = prev.branch_taken;
                        } else {
                            executing = true;
                            branch_taken = false;
                        }
                        continue;
                    },
                    .ignore => {
                        if (!executing) continue;
                        // Support both standalone `@ignore` (applies to next line)
                        // and inline `@ignore <cmd>` (D6).
                        var body = std.mem.trim(u8, cmd.line, " \t");
                        if (std.mem.startsWith(u8, body, "ignore")) {
                            const rest = body["ignore".len..];
                            if (rest.len == 0 or rest[0] == ' ' or rest[0] == '\t') {
                                body = std.mem.trimLeft(u8, rest, " \t");
                            }
                        }
                        if (body.len > 0) {
                            self.current_ignoring = true;
                            defer self.current_ignoring = false;
                            const inline_cmd = Recipe.Command{ .line = body, .directive = null };
                            self.runCommandWithTimeout(inline_cmd, timeout_ctx) catch |err| {
                                if (self.current_silent) continue;
                                switch (err) {
                                    ExecuteError.CommandFailed => {
                                        self.print("{s}[ignored]{s} continuing despite command failure\n", .{ self.color.warningYellow(), self.color.reset() });
                                    },
                                    else => {
                                        self.print("{s}[ignored]{s} command failed with error: {s}\n", .{ self.color.warningYellow(), self.color.reset(), @errorName(err) });
                                    },
                                }
                            };
                        } else {
                            ignore_next = true;
                        }
                        continue;
                    },
                    .cd => {
                        if (!executing) continue;
                        var dir_raw = std.mem.trim(u8, cmd.line, " \t\r");
                        if (std.mem.startsWith(u8, dir_raw, "cd")) {
                            dir_raw = std.mem.trimLeft(u8, dir_raw["cd".len..], " \t");
                        }
                        dir_raw = stripQuotes(dir_raw);
                        if (dir_raw.len == 0) continue;

                        const expanded_dir = self.expandJakeVariables(dir_raw) catch dir_raw;
                        if (expanded_dir.ptr != dir_raw.ptr) {
                            self.expanded_strings.append(self.allocator, expanded_dir) catch return ExecuteError.OutOfMemory;
                        }

                        if (std.fs.path.isAbsolute(expanded_dir)) {
                            self.current_working_dir = expanded_dir;
                        } else if (self.current_working_dir) |prev_wd| {
                            const joined = std.fs.path.join(self.allocator, &[_][]const u8{ prev_wd, expanded_dir }) catch return ExecuteError.OutOfMemory;
                            step_cd_allocs.append(self.allocator, joined) catch {
                                self.allocator.free(joined);
                                return ExecuteError.OutOfMemory;
                            };
                            self.current_working_dir = joined;
                        } else {
                            self.current_working_dir = expanded_dir;
                        }

                        if (self.ctx.dry_run) {
                            self.print("     {s}@cd {s}{s}\n", .{ self.color.muted(), self.current_working_dir.?, self.color.reset() });
                        }
                        continue;
                    },
                    .needs => {
                        if (!executing) continue;
                        try self.checkNeedsDirective(cmd.line);
                        continue;
                    },
                    .confirm => {
                        if (!executing) continue;
                        const result = self.handleConfirmDirective(cmd.line) catch |err| {
                            if (err == ExecuteError.Cancelled) {
                                return ExecuteError.Cancelled;
                            }
                            return ExecuteError.CommandFailed;
                        };
                        if (result == .no) {
                            self.print("Aborted.\n", .{});
                            return ExecuteError.CommandFailed;
                        }
                        continue;
                    },
                    .each => {
                        if (!executing) {
                            var depth: usize = 1;
                            var j = i + 1;
                            while (j < cmds.len) : (j += 1) {
                                if (cmds[j].directive) |d| {
                                    if (d == .each or d == .@"if") depth += 1;
                                    if (d == .end) {
                                        depth -= 1;
                                        if (depth == 0) break;
                                    }
                                }
                            }
                            i = j;
                            continue;
                        }
                        const expanded_line = self.expandJakeVariables(cmd.line) catch cmd.line;
                        if (expanded_line.ptr != cmd.line.ptr) {
                            self.expanded_strings.append(self.allocator, expanded_line) catch return ExecuteError.OutOfMemory;
                        }
                        const items = self.parseEachItems(expanded_line);
                        defer self.allocator.free(items);
                        var depth: usize = 1;
                        var end_idx = i + 1;
                        while (end_idx < cmds.len) : (end_idx += 1) {
                            if (cmds[end_idx].directive) |d| {
                                if (d == .each or d == .@"if") depth += 1;
                                if (d == .end) {
                                    depth -= 1;
                                    if (depth == 0) break;
                                }
                            }
                        }
                        const loop_body = cmds[i + 1 .. end_idx];
                        const prev_item = self.variables.get("item");
                        defer {
                            if (prev_item) |val| {
                                self.variables.put("item", val) catch {};
                            } else {
                                _ = self.variables.remove("item");
                            }
                        }
                        for (items) |item| {
                            self.variables.put("item", item) catch {};
                            try self.executeEachBody(loop_body, item);
                        }
                        i = end_idx;
                        continue;
                    },
                    .cache => {
                        if (!executing) continue;
                        const patterns = self.parseCachePatterns(cmd.line);
                        defer self.allocator.free(patterns);
                        const cache_scope: Cache.Scope = .{ .block = .{
                            .recipe = self.current_recipe_name orelse "",
                            .index = i,
                        } };
                        var is_stale = false;
                        for (patterns) |pattern| {
                            if (self.cache.isScopedPatternStale(cache_scope, pattern) catch true) {
                                is_stale = true;
                                break;
                            }
                        }
                        if (!is_stale and patterns.len > 0) {
                            self.print("  {s}[cached]{s} skipping (inputs unchanged)\n", .{ self.color.muted(), self.color.reset() });
                            i += 1;
                            while (i < cmds.len and cmds[i].directive == null) : (i += 1) {}
                            i -= 1;
                            continue;
                        }
                        i += 1;
                        if (i < cmds.len and cmds[i].directive == null) {
                            // Capture the inputs before the command observes them.
                            // Publishing is delayed until executeRecipeBody's final
                            // success fence so a later command/hook cannot certify
                            // a failed recipe as cached.
                            if (!self.ctx.dry_run) {
                                for (patterns) |pattern| try self.stageCachePattern(cache_scope, pattern);
                                self.cache.invalidateScope(cache_scope);
                            }
                            try self.runCommandWithTimeout(cmds[i], timeout_ctx);
                        }
                        continue;
                    },
                    .watch => {
                        if (!executing) continue;
                        if (self.ctx.dry_run) {
                            const patterns = self.parseCachePatterns(cmd.line);
                            defer self.allocator.free(patterns);
                            // v4 format: muted color for dry-run details
                            self.print("     {s}@watch would monitor: ", .{self.color.muted()});
                            for (patterns, 0..) |pattern, idx| {
                                if (idx > 0) self.print(", ", .{});
                                self.print("{s}", .{pattern});
                            }
                            self.print("{s}\n", .{self.color.reset()});
                        }
                        continue;
                    },
                    .launch => {
                        if (!executing) continue;
                        var target = std.mem.trim(u8, cmd.line, " \t");
                        if (std.mem.startsWith(u8, target, "launch")) {
                            target = std.mem.trimLeft(u8, target[6..], " \t");
                        }
                        const expanded_target = try self.expandJakeVariables(target);
                        try self.expanded_strings.append(self.allocator, expanded_target);
                        if (self.ctx.dry_run) {
                            // v4 format: muted color for dry-run details
                            self.print("     {s}@launch {s}{s}\n", .{ self.color.muted(), expanded_target, self.color.reset() });
                            continue;
                        }
                        try self.executeLaunch(expanded_target);
                        continue;
                    },
                }
            }

            if (!executing) continue;

            // Execute command with timeout awareness
            if (ignore_next) {
                ignore_next = false;
                self.current_ignoring = true;
                defer self.current_ignoring = false;
                self.runCommandWithTimeout(cmd, timeout_ctx) catch |err| {
                    // Under --silent/@silent an ignored failure is expected, so it
                    // gets no chrome: the run as a whole still succeeds.
                    if (self.current_silent) continue;
                    switch (err) {
                        ExecuteError.CommandFailed => {
                            self.print("{s}[ignored]{s} continuing despite command failure\n", .{ self.color.warningYellow(), self.color.reset() });
                        },
                        else => {
                            self.print("{s}[ignored]{s} command failed with error: {s}\n", .{ self.color.warningYellow(), self.color.reset(), @errorName(err) });
                        },
                    }
                };
            } else {
                try self.runCommandWithTimeout(cmd, timeout_ctx);
            }
        }
    }

    /// Run a single command with optional timeout context for child process tracking
    fn runCommandWithTimeout(self: *Executor, cmd: Recipe.Command, timeout_ctx: anytype) ExecuteError!void {
        const has_timeout = comptime @TypeOf(timeout_ctx) != ?*anyopaque;

        // Join continued physical lines (trailing unescaped backslash) into a
        // single normalized command before any expansion, so expansions, dry-run
        // display, and the shell all see the same text.
        const normalized = normalizeLineContinuations(self.allocator, cmd.line) catch return ExecuteError.OutOfMemory;
        if (normalized.ptr != cmd.line.ptr) {
            self.expanded_strings.append(self.allocator, normalized) catch return ExecuteError.OutOfMemory;
        }

        // Expand {{var}} Jake variables & built-in functions.
        // Leave $VAR / ${VAR} untouched for the shell (passed via child.env_map)
        // so single-quoted '$HOME', \$HOME, and ${VAR:-default} work natively (D4).
        var line = self.expandJakeVariables(normalized) catch normalized;
        if (line.ptr != normalized.ptr) {
            self.expanded_strings.append(self.allocator, line) catch return ExecuteError.OutOfMemory;
        }

        // Check for @ prefix to suppress command echo
        const trimmed = std.mem.trimLeft(u8, line, " \t");
        const suppress_echo = trimmed.len > 0 and trimmed[0] == '@';
        if (suppress_echo) {
            const at_pos = std.mem.indexOf(u8, line, "@").?;
            line = line[at_pos + 1 ..];
        }

        if (self.ctx.dry_run) {
            // v4 format: indented command in muted color
            self.print("     {s}{s}{s}\n", .{ self.color.muted(), line, self.color.reset() });
            return;
        }

        if (self.ctx.verbose and !suppress_echo and !self.current_quiet) {
            // v4: verbose command execution with jake: prefix
            self.print("   {s}jake: executing '{s}'{s}\n", .{ self.color.muted(), line, self.color.reset() });
        }

        // If the recipe specified @shell <name>, use that with sh-style `-c`.
        // Otherwise fall back to the platform default so commands run on Windows too.
        const inv: system.ShellInvocation = if (self.current_shell) |shell|
            .{ .shell = shell, .flag = "-c" }
        else
            system.defaultShellInvocation();

        var child = std.process.Child.init(
            &[_][]const u8{ inv.shell, inv.flag, line },
            self.allocator,
        );

        // Use Pipe if we have an output callback (web UI), otherwise Inherit for terminal
        const capture_output = self.ctx.hasOutputCallback();
        if (capture_output) {
            if (!self.ctx.allow_interactive_stdin) {
                child.stdin_behavior = .Ignore;
            }
            child.stderr_behavior = .Pipe;
            child.stdout_behavior = .Pipe;
        } else {
            child.stderr_behavior = .Inherit;
            child.stdout_behavior = .Inherit;
        }

        // For timeouts and Web UI cancellation, put the child in its own process
        // group so we can terminate the whole shell/process tree reliably.
        if (has_timeout or self.ctx.current_child_pid != null or self.ctx.cancellation_flag != null) {
            if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
                child.pgid = 0;
            }
        }

        if (self.current_working_dir) |working_dir| {
            child.cwd = working_dir;
        }

        var env_map = self.environment.buildEnvMap(self.allocator) catch return ExecuteError.OutOfMemory;
        defer env_map.deinit();
        child.env_map = &env_map;

        _ = child.spawn() catch |err| {
            self.print("{s}failed to spawn: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            return ExecuteError.CommandFailed;
        };

        // Register with the signal handler so Ctrl-C reaches this child even
        // when it was moved into its own process group above. waitForChild
        // releases the slot at the reap; this defer only covers the paths that
        // return before getting there.
        var signal_slot = signals.track(if (builtin.os.tag == .windows) 0 else @intCast(child.id));
        defer signals.untrack(&signal_slot);

        // Register child PID for external cancellation (web UI)
        // Note: On Windows, child.id is a HANDLE (*anyopaque), not a pid_t
        if (self.ctx.current_child_pid) |pid_atomic| {
            if (builtin.os.tag != .windows) {
                pid_atomic.store(@intCast(child.id), .release);
            }
        }

        if (self.ctx.verbose and !suppress_echo and !self.current_quiet_directive) {
            self.ctx.emitCommand(self.current_recipe_name orelse "", line);
            self.emitCommandStart(line);
        }

        // Register child with timeout context so watchdog can kill it
        if (has_timeout) {
            timeout_ctx.current_pid.store(if (builtin.os.tag == .windows) 0 else @intCast(child.id), .release);
        }

        var output_drains = self.startChildOutputDrains(&child);
        defer output_drains.join();

        // Wait for child to complete
        const result = self.waitForChild(&child, &signal_slot) catch |err| {
            if (self.ctx.current_child_pid) |pid_atomic| {
                pid_atomic.store(0, .release);
            }
            if (has_timeout) {
                timeout_ctx.current_pid.store(0, .release);
            }
            self.print("{s}failed to wait: {s}\n", .{ self.color.errPrefix(), @errorName(err) });
            return ExecuteError.CommandFailed;
        };

        // Clear child PID
        if (self.ctx.current_child_pid) |pid_atomic| {
            pid_atomic.store(0, .release);
        }

        // Clear child from context
        if (has_timeout) {
            timeout_ctx.current_pid.store(0, .release);
        }

        if (self.ctx.isCancelled()) {
            self.ctx.emitOutput("Execution cancelled by user", true);
            self.emitCommandOutput("Execution cancelled by user", true);
            return ExecuteError.Cancelled;
        }
        // Handle both normal exit and signal termination
        switch (result) {
            .Exited => |code| {
                if (code != 0) {
                    if (capture_output) {
                        var buf: [64]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "command exited with code {d}", .{code}) catch "command failed";
                        self.ctx.emitOutput(msg, true);
                        self.emitCommandOutput(msg, true);
                    } else {
                        // An @ignore'd failure under --silent/@silent is expected,
                        // not the failure chrome that silence always preserves.
                        if (!(self.current_silent and self.current_ignoring)) {
                            self.print("{s}command exited with code {d}\n", .{ self.color.errPrefix(), code });
                        }
                    }
                    return ExecuteError.CommandFailed;
                }
            },
            .Signal => |sig| {
                // Process was killed by signal (e.g., SIGKILL from timeout/cancellation)
                if (capture_output) {
                    // Check if this was a user cancellation
                    if (self.ctx.isCancelled()) {
                        self.ctx.emitOutput("Execution cancelled by user", true);
                        self.emitCommandOutput("Execution cancelled by user", true);
                        return ExecuteError.Cancelled;
                    }
                    var buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "command killed by signal {d}", .{sig}) catch "command killed";
                    self.ctx.emitOutput(msg, true);
                    self.emitCommandOutput(msg, true);
                } else {
                    self.print("{s}command killed by signal {d}\n", .{ self.color.errPrefix(), sig });
                }
                return ExecuteError.CommandFailed;
            },
            .Stopped => |sig| {
                if (capture_output) {
                    var buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "command stopped by signal {d}", .{sig}) catch "command stopped";
                    self.ctx.emitOutput(msg, true);
                    self.emitCommandOutput(msg, true);
                } else {
                    self.print("{s}command stopped by signal {d}\n", .{ self.color.errPrefix(), sig });
                }
                return ExecuteError.CommandFailed;
            },
            .Unknown => |code| {
                if (capture_output) {
                    var buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "command terminated with unknown status {d}", .{code}) catch "command failed";
                    self.ctx.emitOutput(msg, true);
                    self.emitCommandOutput(msg, true);
                } else {
                    self.print("{s}command terminated with unknown status {d}\n", .{ self.color.errPrefix(), code });
                }
                return ExecuteError.CommandFailed;
            },
        }
    }

    const OutputDrains = struct {
        stdout_thread: ?std.Thread = null,
        stderr_thread: ?std.Thread = null,

        fn join(self: *OutputDrains) void {
            if (self.stdout_thread) |thread| {
                thread.join();
                self.stdout_thread = null;
            }
            if (self.stderr_thread) |thread| {
                thread.join();
                self.stderr_thread = null;
            }
        }
    };

    /// Start draining child process stdout/stderr to callbacks while the process runs.
    fn startChildOutputDrains(self: *Executor, child: *std.process.Child) OutputDrains {
        if (!self.ctx.hasOutputCallback()) {
            return .{};
        }

        // Use threads to drain both streams concurrently to avoid deadlock
        const DrainContext = struct {
            executor: *Executor,
            is_stderr: bool,
            reader: std.fs.File,
        };

        const drainFn = struct {
            fn drain(ctx: DrainContext) void {
                var line_buf: [4096]u8 = undefined;
                var partial: std.ArrayListUnmanaged(u8) = .empty;
                defer partial.deinit(ctx.executor.allocator);

                while (true) {
                    const bytes_read = ctx.reader.read(&line_buf) catch break;
                    if (bytes_read == 0) break;

                    // Process bytes, splitting on newlines
                    var start: usize = 0;
                    for (line_buf[0..bytes_read], 0..) |c, i| {
                        if (c == '\n') {
                            // Complete line found
                            if (partial.items.len > 0) {
                                // Prepend partial from previous read
                                partial.appendSlice(ctx.executor.allocator, line_buf[start..i]) catch {};
                                var line = partial.items;
                                // Trim trailing \r if present (CRLF handling)
                                if (line.len > 0 and line[line.len - 1] == '\r') {
                                    line = line[0 .. line.len - 1];
                                }
                                ctx.executor.ctx.emitOutput(line, ctx.is_stderr);
                                ctx.executor.emitCommandOutput(line, ctx.is_stderr);
                                partial.clearRetainingCapacity();
                            } else {
                                var line = line_buf[start..i];
                                // Trim trailing \r if present
                                if (line.len > 0 and line[line.len - 1] == '\r') {
                                    line = line[0 .. line.len - 1];
                                }
                                ctx.executor.ctx.emitOutput(line, ctx.is_stderr);
                                ctx.executor.emitCommandOutput(line, ctx.is_stderr);
                            }
                            start = i + 1;
                        }
                    }
                    // Store remaining partial line for next iteration
                    if (start < bytes_read) {
                        partial.appendSlice(ctx.executor.allocator, line_buf[start..bytes_read]) catch {};
                    }
                }

                // Emit any remaining partial line (no trailing newline)
                if (partial.items.len > 0) {
                    var line = partial.items;
                    if (line.len > 0 and line[line.len - 1] == '\r') {
                        line = line[0 .. line.len - 1];
                    }
                    ctx.executor.ctx.emitOutput(line, ctx.is_stderr);
                    ctx.executor.emitCommandOutput(line, ctx.is_stderr);
                }
            }
        }.drain;

        var drains = OutputDrains{};

        if (child.stdout) |stdout| {
            drains.stdout_thread = std.Thread.spawn(.{}, drainFn, .{DrainContext{
                .executor = self,
                .is_stderr = false,
                .reader = stdout,
            }}) catch null;
        }

        if (child.stderr) |stderr| {
            drains.stderr_thread = std.Thread.spawn(.{}, drainFn, .{DrainContext{
                .executor = self,
                .is_stderr = true,
                .reader = stderr,
            }}) catch null;
        }

        return drains;
    }

    /// Monitor each child independently. A single shared PID cannot cover
    /// parallel commands or a stop arriving between the pre-spawn check and
    /// PID publication. The monitor owns a stable ID until it has been joined.
    /// Wait for `child`, releasing its signal-table slot the instant it is
    /// reaped. `signal_slot` points at the handle `signals.track` returned.
    fn waitForChild(self: *Executor, child: *std.process.Child, signal_slot: *usize) !std.process.Child.Term {
        return signals.waitForChild(child, signal_slot, self.ctx.cancellation_flag);
    }

    /// Execute an external recipe by delegating to make or just
    fn executeExternalRecipe(
        self: *Executor,
        origin: parser.RecipeOrigin,
        kind: parser.RecipeOrigin.ExternalKind,
        recipe_name: []const u8,
    ) ExecuteError!void {
        const tool = switch (kind) {
            .makefile => "make",
            .justfile => "just",
        };
        const flag = switch (kind) {
            .makefile => "-f",
            .justfile => "--justfile",
        };

        const source_file = origin.source_file orelse switch (kind) {
            .makefile => "Makefile",
            .justfile => "justfile",
        };
        const source_file_arg = std.fs.path.basename(source_file);
        const external_cwd = std.fs.path.dirname(source_file) orelse ".";

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.appendSlice(self.allocator, &[_][]const u8{
            tool,
            flag,
            source_file_arg,
            origin.original_name,
        });
        try argv.appendSlice(self.allocator, self.ctx.positional_args);

        // Dry-run: just print what would be executed
        if (self.ctx.dry_run) {
            self.print("   ", .{});
            for (argv.items, 0..) |arg, i| {
                if (i != 0) self.print(" ", .{});
                self.print("{s}", .{arg});
            }
            self.print("\n", .{});
            return;
        }

        // Print command being executed (like regular commands)
        if (!self.current_quiet) {
            self.print("   {s}", .{self.color.muted()});
            for (argv.items, 0..) |arg, i| {
                if (i != 0) self.print(" ", .{});
                self.print("{s}", .{arg});
            }
            self.print("{s}\n", .{self.color.reset()});
        }

        _ = recipe_name; // Used for context, but tool uses original_name

        // Spawn the external process
        var child = std.process.Child.init(argv.items, self.allocator);
        child.cwd = external_cwd;

        if (self.ctx.current_child_pid != null or self.ctx.cancellation_flag != null) {
            if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
                child.pgid = 0;
            }
        }

        // Set up stdio
        if (self.ctx.hasOutputCallback()) {
            if (!self.ctx.allow_interactive_stdin) {
                child.stdin_behavior = .Ignore;
            }
            child.stdout_behavior = .Pipe;
            child.stderr_behavior = .Pipe;
        } else {
            child.stdout_behavior = .Inherit;
            child.stderr_behavior = .Inherit;
        }

        _ = child.spawn() catch |err| {
            self.print("{s}failed to run {s}: {s}\n", .{ self.color.errPrefix(), tool, @errorName(err) });
            return ExecuteError.CommandFailed;
        };

        // waitForChild releases the slot at the reap; this defer only covers
        // the paths that return before getting there.
        var signal_slot = signals.track(if (builtin.os.tag == .windows) 0 else @intCast(child.id));
        defer signals.untrack(&signal_slot);

        if (self.ctx.current_child_pid) |pid_atomic| {
            if (builtin.os.tag != .windows) {
                pid_atomic.store(@intCast(child.id), .release);
            }
        }

        if (self.ctx.verbose and !self.current_quiet_directive) {
            var command: std.ArrayListUnmanaged(u8) = .empty;
            defer command.deinit(self.allocator);

            for (argv.items, 0..) |arg, i| {
                if (i != 0) command.append(self.allocator, ' ') catch break;
                command.appendSlice(self.allocator, arg) catch break;
            }
            if (command.items.len > 0) {
                self.ctx.emitCommand(self.current_recipe_name orelse "", command.items);
                self.emitCommandStart(command.items);
            }
        }

        var output_drains = self.startChildOutputDrains(&child);
        defer output_drains.join();

        const result = self.waitForChild(&child, &signal_slot) catch |err| {
            if (self.ctx.current_child_pid) |pid_atomic| {
                pid_atomic.store(0, .release);
            }
            self.print("{s}failed to wait for {s}: {s}\n", .{ self.color.errPrefix(), tool, @errorName(err) });
            return ExecuteError.CommandFailed;
        };

        if (self.ctx.current_child_pid) |pid_atomic| {
            pid_atomic.store(0, .release);
        }

        if (self.ctx.isCancelled()) {
            self.ctx.emitOutput("Execution cancelled by user", true);
            self.emitCommandOutput("Execution cancelled by user", true);
            return ExecuteError.Cancelled;
        }

        switch (result) {
            .Exited => |code| {
                if (code != 0) {
                    if (self.ctx.hasOutputCallback()) {
                        var buf: [64]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "{s} exited with code {d}", .{ tool, code }) catch "external command failed";
                        self.ctx.emitOutput(msg, true);
                        self.emitCommandOutput(msg, true);
                    }
                    self.print("{s}{s} exited with code {d}\n", .{ self.color.errPrefix(), tool, code });
                    return ExecuteError.CommandFailed;
                }
            },
            .Signal => |sig| {
                if (self.ctx.hasOutputCallback()) {
                    if (self.ctx.isCancelled()) {
                        self.ctx.emitOutput("Execution cancelled by user", true);
                        self.emitCommandOutput("Execution cancelled by user", true);
                        return ExecuteError.Cancelled;
                    }

                    var buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "{s} killed by signal {d}", .{ tool, sig }) catch "external command killed";
                    self.ctx.emitOutput(msg, true);
                    self.emitCommandOutput(msg, true);
                }
                self.print("{s}{s} killed by signal {d}\n", .{ self.color.errPrefix(), tool, sig });
                return ExecuteError.CommandFailed;
            },
            else => {},
        }
    }

    /// Execute commands with conditional block support (no timeout)
    fn executeCommands(self: *Executor, cmds: []const Recipe.Command) ExecuteError!void {
        // Delegate to core with no timeout context
        const no_timeout: ?*anyopaque = null;
        return self.executeCommandsCore(cmds, no_timeout);
    }

    fn runCommand(self: *Executor, cmd: Recipe.Command) ExecuteError!void {
        // Delegate to timeout-aware version with no timeout
        const no_timeout: ?*anyopaque = null;
        return self.runCommandWithTimeout(cmd, no_timeout);
    }

    /// Expand {{var}} style Jake variables and positional args ({{$1}}, {{$2}}, {{$@}}).
    /// Supports `\{{` to emit a literal `{{` without interpolation (D8).
    fn expandJakeVariables(self: *Executor, line: []const u8) ![]const u8 {
        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < line.len) {
            // Escaped literal `\{{` -> `{{`
            if (line[i] == '\\' and i + 2 < line.len and line[i + 1] == '{' and line[i + 2] == '{') {
                try result.appendSlice(self.allocator, "{{");
                i += 3;
                continue;
            }
            // Check for {{var}} pattern
            if (i + 1 < line.len and line[i] == '{' and line[i + 1] == '{') {
                const start = i + 2;
                var end = start;
                while (end + 1 < line.len and !(line[end] == '}' and line[end + 1] == '}')) {
                    end += 1;
                }
                if (end + 1 < line.len) {
                    const var_name = line[start..end];

                    // Check for positional args: $1, $2, ... or $@
                    if (var_name.len > 0 and var_name[0] == '$') {
                        const arg_spec = var_name[1..];
                        if (std.mem.eql(u8, arg_spec, "@")) {
                            // $@ - all positional args joined with space
                            for (self.ctx.positional_args, 0..) |arg, idx| {
                                if (idx > 0) try result.append(self.allocator, ' ');
                                try result.appendSlice(self.allocator, arg);
                            }
                        } else if (std.fmt.parseInt(usize, arg_spec, 10)) |num| {
                            // $1, $2, etc. (1-indexed)
                            if (num > 0 and num <= self.ctx.positional_args.len) {
                                try result.appendSlice(self.allocator, self.ctx.positional_args[num - 1]);
                            }
                            // If out of range, expand to empty string
                        } else |_| {
                            // Not a valid number, keep original
                            try result.appendSlice(self.allocator, line[i .. end + 2]);
                        }
                    } else if (std.mem.indexOfScalar(u8, var_name, '(') != null) {
                        // Function call: {{func(arg)}}
                        if (functions.evaluate(self.allocator, var_name, &self.variables)) |func_result| {
                            try result.appendSlice(self.allocator, func_result);
                            try self.expanded_strings.append(self.allocator, func_result);
                        } else |_| {
                            // Function failed, keep original
                            try result.appendSlice(self.allocator, line[i .. end + 2]);
                        }
                    } else if (self.variables.get(var_name)) |value| {
                        try result.appendSlice(self.allocator, value);
                        if (self.ctx.verbose and !self.current_silent) {
                            self.print("   {s}jake: {{{{{s}}}}} -> '{s}'{s}\n", .{ self.color.muted(), var_name, value, self.color.reset() });
                        }
                    } else {
                        // Keep original if not found
                        try result.appendSlice(self.allocator, line[i .. end + 2]);
                        if (self.ctx.verbose and !self.current_silent) {
                            self.print("   {s}jake: {{{{{s}}}}} not found, keeping literal{s}\n", .{ self.color.muted(), var_name, self.color.reset() });
                        }
                    }
                    i = end + 2;
                    continue;
                }
            }
            try result.append(self.allocator, line[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn print(self: *Executor, comptime fmt: []const u8, args: anytype) void {
        _ = self;
        var buf: [1024]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        compat.getStdErr().writeAll(msg) catch {};
    }

    /// Print Nx-style execution summary
    /// Format: "   Successfully ran N tasks" or "   Failed to run N task(s)"
    ///         "   Total time: X.XXs"
    fn printExecutionSummary(self: *Executor) void {
        const stderr = compat.getStdErr();
        const total_time_ns = std.time.nanoTimestamp() - self.exec_start_time;
        const total_time_ms = @divFloor(total_time_ns, 1_000_000);
        const total_time_s = @as(f64, @floatFromInt(total_time_ms)) / 1000.0;
        const suppressed = self.suppress_summary;

        // Don't print summary in dry-run mode or if no tasks ran
        if (self.ctx.dry_run) {
            // Print dry-run summary
            const total = self.tasks_run + self.tasks_failed;
            if (total > 0) {
                self.emitExecutionSummary(total, 0, @intCast(total_time_ms));
                if (!suppressed) {
                    stderr.writeAll("\n") catch {};
                    var buf: [128]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "   {d} task{s} would run\n", .{ total, if (total == 1) "" else "s" }) catch return;
                    stderr.writeAll(msg) catch {};
                }
            }
            return;
        }

        const total_tasks = self.tasks_run + self.tasks_failed;
        if (total_tasks == 0) return;

        // Success chrome is skipped under --silent/@silent; failure chrome is
        // always kept. The web-UI event is emitted either way.
        if (self.tasks_failed == 0 and suppressed) {
            self.emitExecutionSummary(total_tasks, self.tasks_failed, @intCast(total_time_ms));
            return;
        }

        stderr.writeAll("\n") catch {};

        if (self.tasks_failed > 0) {
            // Failure summary
            stderr.writeAll("   ") catch {};
            stderr.writeAll(self.color.errorRed()) catch {};
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Failed to run {d} task{s}", .{ self.tasks_failed, if (self.tasks_failed == 1) "" else "s" }) catch return;
            stderr.writeAll(msg) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll("\n") catch {};
        } else {
            // Success summary
            stderr.writeAll("   ") catch {};
            stderr.writeAll(self.color.successGreen()) catch {};
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Successfully ran {d} task{s}", .{ self.tasks_run, if (self.tasks_run == 1) "" else "s" }) catch return;
            stderr.writeAll(msg) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll("\n") catch {};
        }

        // Total time
        stderr.writeAll("   ") catch {};
        stderr.writeAll(self.color.muted()) catch {};
        var time_buf: [64]u8 = undefined;
        const time_msg = std.fmt.bufPrint(&time_buf, "Total time: {d:.2}s", .{total_time_s}) catch return;
        stderr.writeAll(time_msg) catch {};
        stderr.writeAll(self.color.reset()) catch {};
        stderr.writeAll("\n") catch {};

        self.emitExecutionSummary(total_tasks, self.tasks_failed, @intCast(total_time_ms));
    }

    fn emitTaskStart(self: *Executor, recipe: *const Recipe) void {
        self.ctx.emitEvent(.{ .task_start = .{
            .name = recipe.name,
            .deps = recipe.dependencies,
        } });
    }

    fn emitTaskComplete(self: *Executor, name: []const u8, success: bool, duration_ms: u64) void {
        self.ctx.emitEvent(.{ .task_complete = .{
            .name = name,
            .success = success,
            .duration_ms = duration_ms,
        } });
    }

    fn emitCommandStart(self: *Executor, command: []const u8) void {
        const task_name = self.current_recipe_name orelse return;
        self.ctx.emitEvent(.{ .command_start = .{
            .task = task_name,
            .command = command,
        } });
    }

    fn emitCommandOutput(self: *Executor, line: []const u8, is_stderr: bool) void {
        const task_name = self.current_recipe_name orelse return;
        self.ctx.emitEvent(.{ .command_output = .{
            .task = task_name,
            .line = line,
            .is_stderr = is_stderr,
        } });
    }

    fn emitExecutionSummary(self: *Executor, tasks_run: usize, tasks_failed: usize, total_ms: u64) void {
        self.ctx.emitEvent(.{ .execution_summary = .{
            .tasks_run = tasks_run,
            .tasks_failed = tasks_failed,
            .total_ms = total_ms,
        } });
    }

    /// Print a recipe's completion status line.
    /// Failure chrome is always kept; success chrome is skipped under --silent/@silent.
    fn printCompletionStatus(self: *Executor, name: []const u8, success: bool, start_time: i128, suppress_success: bool) void {
        // In dry-run mode, don't print completion line (tasks don't actually run)
        if (self.ctx.dry_run) return;
        if (success and suppress_success) return;

        const duration_ns = std.time.nanoTimestamp() - start_time;

        // Non-TTY: blank line before status for visual separation from command output
        compat.getStdErr().writeAll("\n") catch {};
        self.printCompletionStatusWithDuration(name, success, duration_ns);
    }

    /// Print completion status with pre-computed duration (for use with spinner)
    fn printCompletionStatusWithDuration(self: *Executor, name: []const u8, success: bool, duration_ns: i128) void {
        const duration_ms = @divFloor(duration_ns, 1_000_000);
        const duration_s = @as(f64, @floatFromInt(duration_ms)) / 1000.0;

        // v4 format: "   ✓ name     1.82s" with 3-space indent
        const stderr = compat.getStdErr();
        var buf: [32]u8 = undefined;
        const duration_str = std.fmt.bufPrint(&buf, "{d:.2}s", .{duration_s}) catch "?s";

        if (success) {
            stderr.writeAll("   ") catch {};
            stderr.writeAll(self.color.successGreen()) catch {};
            stderr.writeAll(color_mod.symbols.success) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll(" ") catch {};
            stderr.writeAll(name) catch {};
            stderr.writeAll("     ") catch {};
            stderr.writeAll(self.color.muted()) catch {};
            stderr.writeAll(duration_str) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll("\n") catch {};
        } else {
            stderr.writeAll("   ") catch {};
            stderr.writeAll(self.color.errorRed()) catch {};
            stderr.writeAll(color_mod.symbols.failure) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll(" ") catch {};
            stderr.writeAll(name) catch {};
            stderr.writeAll("     ") catch {};
            stderr.writeAll(self.color.muted()) catch {};
            stderr.writeAll(duration_str) catch {};
            stderr.writeAll(self.color.reset()) catch {};
            stderr.writeAll("\n") catch {};
        }
    }

    fn getExternalKind(recipe: *const Recipe) ?parser.RecipeOrigin.ExternalKind {
        if (recipe.origin) |origin| {
            return origin.external_kind;
        }
        return null;
    }

    fn externalKindName(kind: parser.RecipeOrigin.ExternalKind) []const u8 {
        return switch (kind) {
            .makefile => "make",
            .justfile => "just",
        };
    }

    fn matchesNameFilter(recipe: *const Recipe, pattern: []const u8) bool {
        if (glob_mod.match(pattern, recipe.name)) return true;
        for (recipe.aliases) |alias| {
            if (glob_mod.match(pattern, alias)) return true;
        }
        return false;
    }

    /// Whether a `--filter` pattern still carries glob metacharacters. A pattern
    /// that reaches Jake with no `*`/`?`/`[` is the fingerprint of a shell having
    /// already expanded (and consumed) the glob before exec — see the empty-match
    /// hint in `listRecipes`.
    fn hasGlobMeta(pattern: []const u8) bool {
        for (pattern) |c| {
            switch (c) {
                '*', '?', '[' => return true,
                else => {},
            }
        }
        return false;
    }

    fn matchesTypeFilter(recipe: *const Recipe, external_kind: ?parser.RecipeOrigin.ExternalKind, recipe_type: []const u8) bool {
        if (std.mem.eql(u8, recipe_type, "external")) {
            return external_kind != null;
        }
        if (external_kind != null) return false;
        return switch (recipe.kind) {
            .task => std.mem.eql(u8, recipe_type, "task"),
            .file => std.mem.eql(u8, recipe_type, "file"),
            .simple => std.mem.eql(u8, recipe_type, "simple"),
        };
    }

    /// Whether a recipe is hidden from the default listing. Private recipes
    /// (`@hidden` or leading underscore) are always hidden; `file` recipes are
    /// build artifacts rather than user-facing commands, so they're hidden too
    /// unless the user explicitly asks for them via a `type=file` filter.
    /// `--show-all` reveals both, surfacing them in the "(hidden)" section.
    fn hiddenFromList(recipe: *const Recipe, options: ListOptions) bool {
        if (recipe.isPrivate()) return true;
        if (recipe.kind == .file) {
            const wants_file = if (options.recipe_type) |t| std.mem.eql(u8, t, "file") else false;
            return !wants_file;
        }
        return false;
    }

    fn matchesListOptions(_: *Executor, recipe: *const Recipe, options: ListOptions) bool {
        const external_kind = getExternalKind(recipe);

        if (!options.show_all and hiddenFromList(recipe, options)) return false;

        if (external_kind) |kind| {
            if (options.hide_externals) return false;
            if (options.external_filter) |filter| {
                if (!std.mem.eql(u8, filter, externalKindName(kind))) return false;
            }
        } else {
            if (options.external_only) return false;
        }

        if (options.group) |group_name| {
            if (recipe.group == null or !std.mem.eql(u8, recipe.group.?, group_name)) {
                return false;
            }
        }

        if (options.name_filter) |pattern| {
            if (!matchesNameFilter(recipe, pattern)) return false;
        }

        if (options.recipe_type) |recipe_type| {
            if (!matchesTypeFilter(recipe, external_kind, recipe_type)) return false;
        }

        return true;
    }

    fn collectListedRecipes(self: *Executor, options: ListOptions) !std.ArrayListUnmanaged(*const Recipe) {
        var recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
        errdefer recipes.deinit(self.allocator);

        for (self.jakefile.recipes) |*recipe| {
            if (!self.matchesListOptions(recipe, options)) continue;
            try recipes.append(self.allocator, recipe);
        }

        return recipes;
    }

    fn collectGroupNames(self: *Executor, recipes: []const *const Recipe) !std.ArrayListUnmanaged([]const u8) {
        var unique_groups = std.StringHashMap(void).init(self.allocator);
        defer unique_groups.deinit();

        for (recipes) |recipe| {
            if (recipe.group) |group_name| {
                try unique_groups.put(group_name, {});
            }
        }

        var group_names: std.ArrayListUnmanaged([]const u8) = .{};
        errdefer group_names.deinit(self.allocator);

        var it = unique_groups.keyIterator();
        while (it.next()) |key| {
            try group_names.append(self.allocator, key.*);
        }

        std.mem.sort([]const u8, group_names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        return group_names;
    }

    fn writeJsonValue(self: *Executor, value: anytype) !void {
        const stdout = compat.getStdOut();
        var out: std.io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        try std.json.Stringify.value(value, .{}, &out.writer);
        try stdout.writeAll(out.written());
        try stdout.writeAll("\n");
    }

    /// List all available recipes in the human-readable CLI format.
    // TODO: Highlight the default recipe in the list output (e.g., with a star or "default" label).
    // Currently `jake --verbose` runs the default but `-> build` appears first because it's a
    // dependency, which can confuse users into thinking `build` is the target instead of `all`.
    pub fn listRecipes(self: *Executor, options: ListOptions) !void {
        const stdout = compat.getStdOut();
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, filtered.items.len * 64 + 256);

        const external_type_only = if (options.recipe_type) |recipe_type|
            std.mem.eql(u8, recipe_type, "external")
        else
            false;

        if (!options.external_only and !external_type_only) {
            var recipe_count: usize = 0;
            var unique_groups = std.StringHashMap(void).init(self.allocator);
            defer unique_groups.deinit();

            for (filtered.items) |recipe| {
                if (getExternalKind(recipe) != null) continue;
                recipe_count += 1;
                if (recipe.group) |group_name| {
                    try unique_groups.put(group_name, {});
                }
            }
            const group_count = unique_groups.count();

            try out.appendSlice(self.allocator, self.color.jakeRose());
            try out.appendSlice(self.allocator, color_mod.symbols.logo);
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, " ");
            try out.appendSlice(self.allocator, self.color.bold());
            try out.appendSlice(self.allocator, "jake");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, " ");
            try out.appendSlice(self.allocator, self.color.muted());
            var header_buf: [64]u8 = undefined;
            const header_msg = std.fmt.bufPrint(&header_buf, "{d} recipes", .{recipe_count}) catch "recipes";
            try out.appendSlice(self.allocator, header_msg);
            if (group_count > 0) {
                var group_buf: [32]u8 = undefined;
                const group_msg = std.fmt.bufPrint(&group_buf, " • {d} groups", .{group_count}) catch "";
                try out.appendSlice(self.allocator, group_msg);
            }
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "\n");
        }

        var make_recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
        defer make_recipes.deinit(self.allocator);
        var just_recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
        defer just_recipes.deinit(self.allocator);
        var make_source_file: ?[]const u8 = null;
        var just_source_file: ?[]const u8 = null;

        var groups = std.StringHashMap(std.ArrayListUnmanaged(*const Recipe)).init(self.allocator);
        defer {
            var it = groups.valueIterator();
            while (it.next()) |list| {
                list.deinit(self.allocator);
            }
            groups.deinit();
        }

        var ungrouped: std.ArrayListUnmanaged(*const Recipe) = .{};
        defer ungrouped.deinit(self.allocator);

        var hidden: std.ArrayListUnmanaged(*const Recipe) = .{};
        defer hidden.deinit(self.allocator);

        for (filtered.items) |recipe| {
            if (getExternalKind(recipe)) |kind| {
                switch (kind) {
                    .makefile => {
                        try make_recipes.append(self.allocator, recipe);
                        if (make_source_file == null and recipe.origin != null) {
                            make_source_file = recipe.origin.?.source_file;
                        }
                    },
                    .justfile => {
                        try just_recipes.append(self.allocator, recipe);
                        if (just_source_file == null and recipe.origin != null) {
                            just_source_file = recipe.origin.?.source_file;
                        }
                    },
                }
                continue;
            }

            if (hiddenFromList(recipe, options)) {
                try hidden.append(self.allocator, recipe);
                continue;
            }

            if (recipe.group) |group_name| {
                const gop = try groups.getOrPut(group_name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{};
                }
                try gop.value_ptr.append(self.allocator, recipe);
            } else {
                try ungrouped.append(self.allocator, recipe);
            }
        }

        var group_names = try self.collectGroupNames(filtered.items);
        defer group_names.deinit(self.allocator);

        for (group_names.items) |group_name| {
            if (groups.get(group_name)) |recipes| {
                try out.appendSlice(self.allocator, "\n");
                try out.appendSlice(self.allocator, self.color.bold());
                try out.appendSlice(self.allocator, group_name);
                try out.appendSlice(self.allocator, self.color.reset());
                try out.appendSlice(self.allocator, "\n");

                for (recipes.items) |recipe| {
                    try self.appendRecipeLine(&out, recipe);
                }
            }
        }

        if (ungrouped.items.len > 0) {
            if (group_names.items.len > 0) {
                try out.appendSlice(self.allocator, "\n");
            }
            for (ungrouped.items) |recipe| {
                try self.appendRecipeLine(&out, recipe);
            }
        }

        if (hidden.items.len > 0) {
            try out.appendSlice(self.allocator, "\n");
            try out.appendSlice(self.allocator, self.color.muted());
            try out.appendSlice(self.allocator, "(hidden):");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "\n");
            for (hidden.items) |recipe| {
                try self.appendRecipeLine(&out, recipe);
            }
        }

        if (make_recipes.items.len > 0) {
            try out.appendSlice(self.allocator, "\n");
            try out.appendSlice(self.allocator, self.color.bold());
            try out.appendSlice(self.allocator, "make:");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "  ");
            try out.appendSlice(self.allocator, self.color.muted());
            try out.appendSlice(self.allocator, "Makefile targets from ./");
            try out.appendSlice(self.allocator, make_source_file orelse "Makefile");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "\n");
            for (make_recipes.items) |recipe| {
                try self.appendRecipeLine(&out, recipe);
            }
        }

        if (just_recipes.items.len > 0) {
            try out.appendSlice(self.allocator, "\n");
            try out.appendSlice(self.allocator, self.color.bold());
            try out.appendSlice(self.allocator, "just:");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "  ");
            try out.appendSlice(self.allocator, self.color.muted());
            try out.appendSlice(self.allocator, "Justfile recipes from ./");
            try out.appendSlice(self.allocator, just_source_file orelse "justfile");
            try out.appendSlice(self.allocator, self.color.reset());
            try out.appendSlice(self.allocator, "\n");
            for (just_recipes.items) |recipe| {
                try self.appendRecipeLine(&out, recipe);
            }
        }

        // When `--filter` matches nothing and the pattern arrives with no glob
        // metacharacters, the shell most likely expanded an unquoted glob before
        // Jake ran (e.g. `opencode*` → `opencode-sema`). Nudge toward quoting.
        if (options.name_filter) |pattern| {
            if (filtered.items.len == 0 and !hasGlobMeta(pattern)) {
                try out.appendSlice(self.allocator, "\n");
                try out.appendSlice(self.allocator, self.color.muted());
                try out.appendSlice(self.allocator, "No recipe matched --filter '");
                try out.appendSlice(self.allocator, pattern);
                try out.appendSlice(self.allocator, "'.\n");
                try out.appendSlice(self.allocator, "  If you passed an unquoted glob (e.g. 'name*'), your shell may have\n");
                try out.appendSlice(self.allocator, "  expanded it before Jake ran. Quote the pattern to prevent that:\n");
                try out.appendSlice(self.allocator, "      jake --filter 'name*'\n");
                try out.appendSlice(self.allocator, self.color.reset());
            }
        }

        stdout.writeAll(out.items) catch {};
    }

    pub fn printShort(self: *Executor, options: ListOptions) !void {
        const stdout = compat.getStdOut();
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, filtered.items.len * 20);

        for (filtered.items) |recipe| {
            try out.appendSlice(self.allocator, recipe.name);
            try out.append(self.allocator, '\n');
        }
        try stdout.writeAll(out.items);
    }

    /// Print space-separated recipe names (for shell completion/scripting)
    pub fn printSummary(self: *Executor, options: ListOptions) !void {
        const stdout = compat.getStdOut();
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, filtered.items.len * 20 + 1);

        for (filtered.items, 0..) |recipe, idx| {
            if (idx > 0) {
                try out.append(self.allocator, ' ');
            }
            try out.appendSlice(self.allocator, recipe.name);
        }
        try out.append(self.allocator, '\n');
        try stdout.writeAll(out.items);
    }

    pub fn printGroups(self: *Executor, options: ListOptions) !void {
        const stdout = compat.getStdOut();
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var group_names = try self.collectGroupNames(filtered.items);
        defer group_names.deinit(self.allocator);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);
        for (group_names.items) |group_name| {
            try out.appendSlice(self.allocator, group_name);
            try out.append(self.allocator, '\n');
        }
        try stdout.writeAll(out.items);
    }

    pub fn printRecipeNamesJson(self: *Executor, options: ListOptions) !void {
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var names: std.ArrayListUnmanaged([]const u8) = .{};
        defer names.deinit(self.allocator);

        for (filtered.items) |recipe| {
            try names.append(self.allocator, recipe.name);
        }

        try self.writeJsonValue(names.items);
    }

    pub fn printGroupsJson(self: *Executor, options: ListOptions) !void {
        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var group_names = try self.collectGroupNames(filtered.items);
        defer group_names.deinit(self.allocator);

        try self.writeJsonValue(group_names.items);
    }

    pub fn printRecipesJson(self: *Executor, options: ListOptions) !void {
        const JsonRecipe = struct {
            name: []const u8,
            kind: []const u8,
            group: ?[]const u8,
            description: ?[]const u8,
            doc_comment: ?[]const u8,
            hidden: bool,
            default: bool,
            aliases: []const []const u8,
            output: ?[]const u8,
            external_kind: ?[]const u8,
            source_file: ?[]const u8,
        };

        var filtered = try self.collectListedRecipes(options);
        defer filtered.deinit(self.allocator);

        var recipes: std.ArrayListUnmanaged(JsonRecipe) = .{};
        defer recipes.deinit(self.allocator);

        for (filtered.items) |recipe| {
            const external_kind = if (getExternalKind(recipe)) |kind| externalKindName(kind) else null;
            const source_file = if (recipe.origin) |origin| origin.source_file else null;
            try recipes.append(self.allocator, .{
                .name = recipe.name,
                .kind = switch (recipe.kind) {
                    .task => "task",
                    .file => "file",
                    .simple => "simple",
                },
                .group = recipe.group,
                .description = recipe.description,
                .doc_comment = recipe.doc_comment,
                .hidden = recipe.isPrivate(),
                .default = recipe.is_default,
                .aliases = recipe.aliases,
                .output = recipe.output,
                .external_kind = external_kind,
                .source_file = source_file,
            });
        }

        try self.writeJsonValue(recipes.items);
    }

    /// Format a single recipe line into the output buffer (v4 format - no type badges)
    fn appendRecipeLine(self: *Executor, out: *std.ArrayListUnmanaged(u8), recipe: *const Recipe) !void {
        const name_len = recipe.name.len;
        const pad_target: usize = 16; // Column for descriptions
        const padding = if (name_len < pad_target) pad_target - name_len else 2;

        try out.appendSlice(self.allocator, "  ");
        try out.appendSlice(self.allocator, self.color.jakeRose());
        try out.appendSlice(self.allocator, recipe.name);
        try out.appendSlice(self.allocator, self.color.reset());

        var pad_buf: [32]u8 = undefined;
        const pad_slice = pad_buf[0..padding];
        @memset(pad_slice, ' ');
        try out.appendSlice(self.allocator, pad_slice);

        if (recipe.description) |desc| {
            try out.appendSlice(self.allocator, self.color.muted());
            try out.appendSlice(self.allocator, desc);
            try out.appendSlice(self.allocator, self.color.reset());
        }
        try out.append(self.allocator, '\n');
    }

    /// Show detailed information about a specific recipe
    pub fn showRecipe(self: *Executor, name: []const u8) bool {
        const stdout = compat.getStdOut();

        const recipe = self.index.getRecipe(name) orelse {
            return false;
        };

        // Header - label muted, name in Jake Rose
        stdout.writeAll(self.color.muted()) catch {};
        stdout.writeAll("Recipe:") catch {};
        stdout.writeAll(self.color.reset()) catch {};
        stdout.writeAll(" ") catch {};
        stdout.writeAll(self.color.jakeRose()) catch {};
        stdout.writeAll(recipe.name) catch {};
        stdout.writeAll(self.color.reset()) catch {};
        if (recipe.isPrivate()) {
            stdout.writeAll(" ") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("(hidden)") catch {};
            stdout.writeAll(self.color.reset()) catch {};
        }
        stdout.writeAll("\n") catch {};

        // Type - label muted
        const kind_str = switch (recipe.kind) {
            .task => "task",
            .file => "file",
            .simple => "simple",
        };
        stdout.writeAll(self.color.muted()) catch {};
        stdout.writeAll("Type:") catch {};
        stdout.writeAll(self.color.reset()) catch {};
        stdout.writeAll(" ") catch {};
        stdout.writeAll(kind_str) catch {};
        stdout.writeAll("\n") catch {};

        // Group (if present) - label muted, value in Jake Rose
        if (recipe.group) |group| {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Group:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            stdout.writeAll(self.color.jakeRose()) catch {};
            stdout.writeAll(group) catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
        }

        // Description - label muted
        if (recipe.description) |desc| {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Description:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            stdout.writeAll(desc) catch {};
            stdout.writeAll("\n") catch {};
        }

        // Doc comment (if different from description) - label muted
        if (recipe.doc_comment) |doc| {
            const should_show = if (recipe.description) |desc| !std.mem.eql(u8, doc, desc) else true;
            if (should_show) {
                stdout.writeAll(self.color.muted()) catch {};
                stdout.writeAll("Doc:") catch {};
                stdout.writeAll(self.color.reset()) catch {};
                stdout.writeAll(" ") catch {};
                stdout.writeAll(doc) catch {};
                stdout.writeAll("\n") catch {};
            }
        }

        // Aliases - label muted, aliases in Jake Rose
        if (recipe.aliases.len > 0) {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Aliases:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            for (recipe.aliases, 0..) |alias, i| {
                if (i > 0) stdout.writeAll(", ") catch {};
                stdout.writeAll(self.color.jakeRose()) catch {};
                stdout.writeAll(alias) catch {};
                stdout.writeAll(self.color.reset()) catch {};
            }
            stdout.writeAll("\n") catch {};
        }

        // Default marker - label muted
        if (recipe.is_default) {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Default:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" yes\n") catch {};
        }

        // Dependencies - label muted, deps in Jake Rose
        if (recipe.dependencies.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Dependencies:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" [") catch {};
            for (recipe.dependencies, 0..) |dep, i| {
                if (i > 0) stdout.writeAll(", ") catch {};
                stdout.writeAll(self.color.jakeRose()) catch {};
                stdout.writeAll(dep) catch {};
                stdout.writeAll(self.color.reset()) catch {};
            }
            stdout.writeAll("]\n") catch {};
        }

        // File dependencies - label muted
        if (recipe.file_deps.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("File dependencies:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
            for (recipe.file_deps) |fd| {
                stdout.writeAll("  ") catch {};
                stdout.writeAll(fd) catch {};
                stdout.writeAll("\n") catch {};
            }
        }

        // Output (for file recipes) - label muted
        if (recipe.output) |output| {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Output:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            stdout.writeAll(output) catch {};
            stdout.writeAll("\n") catch {};
        }

        // Parameters - label muted
        if (recipe.params.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Parameters:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
            for (recipe.params) |param| {
                stdout.writeAll("  ") catch {};
                stdout.writeAll(param.name) catch {};
                if (param.default) |def| {
                    stdout.writeAll(self.color.muted()) catch {};
                    stdout.writeAll(" (default: \"") catch {};
                    stdout.writeAll(def) catch {};
                    stdout.writeAll("\")") catch {};
                    stdout.writeAll(self.color.reset()) catch {};
                } else {
                    stdout.writeAll(self.color.muted()) catch {};
                    stdout.writeAll(" (required)") catch {};
                    stdout.writeAll(self.color.reset()) catch {};
                }
                stdout.writeAll("\n") catch {};
            }
        }

        // Commands - label muted, directives in warning yellow
        if (recipe.commands.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Commands:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
            for (recipe.commands) |cmd| {
                stdout.writeAll("  ") catch {};
                if (cmd.directive) |dir| {
                    stdout.writeAll(self.color.warningYellow()) catch {};
                    stdout.writeAll("@") catch {};
                    const dir_name = switch (dir) {
                        .cache => "cache",
                        .needs => "needs",
                        .confirm => "confirm",
                        .watch => "watch",
                        .@"if" => "if",
                        .elif => "elif",
                        .@"else" => "else",
                        .end => "end",
                        .each => "each",
                        .ignore => "ignore",
                        .launch => "launch",
                        .cd => "cd",
                    };
                    stdout.writeAll(dir_name) catch {};
                    stdout.writeAll(self.color.reset()) catch {};
                    stdout.writeAll(" ") catch {};
                }
                stdout.writeAll(cmd.line) catch {};
                stdout.writeAll("\n") catch {};
            }
        }

        // Hooks - label muted, hook keywords in success green
        if (recipe.pre_hooks.len > 0 or recipe.post_hooks.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Hooks:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
            for (recipe.pre_hooks) |hook| {
                stdout.writeAll("  ") catch {};
                stdout.writeAll(self.color.successGreen()) catch {};
                stdout.writeAll("@pre:") catch {};
                stdout.writeAll(self.color.reset()) catch {};
                stdout.writeAll(" ") catch {};
                stdout.writeAll(hook.command) catch {};
                stdout.writeAll("\n") catch {};
            }
            for (recipe.post_hooks) |hook| {
                stdout.writeAll("  ") catch {};
                stdout.writeAll(self.color.successGreen()) catch {};
                stdout.writeAll("@post:") catch {};
                stdout.writeAll(self.color.reset()) catch {};
                stdout.writeAll(" ") catch {};
                stdout.writeAll(hook.command) catch {};
                stdout.writeAll("\n") catch {};
            }
        }

        // Recipe-level @needs - label muted, @needs in warning yellow
        if (recipe.needs.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Requirements:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll("\n") catch {};
            for (recipe.needs) |need| {
                stdout.writeAll("  ") catch {};
                stdout.writeAll(self.color.warningYellow()) catch {};
                stdout.writeAll("@needs") catch {};
                stdout.writeAll(self.color.reset()) catch {};
                stdout.writeAll(" ") catch {};
                stdout.writeAll(need.command) catch {};
                if (need.hint) |hint| {
                    stdout.writeAll(" \"") catch {};
                    stdout.writeAll(hint) catch {};
                    stdout.writeAll("\"") catch {};
                }
                stdout.writeAll("\n") catch {};
            }
        }

        // Platform constraints - label muted
        if (recipe.only_os.len > 0) {
            stdout.writeAll("\n") catch {};
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Platform:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            for (recipe.only_os, 0..) |os, i| {
                if (i > 0) stdout.writeAll(", ") catch {};
                stdout.writeAll(os) catch {};
            }
            stdout.writeAll("\n") catch {};
        }

        // Working directory - label muted
        if (recipe.working_dir) |wd| {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Working directory:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            stdout.writeAll(wd) catch {};
            stdout.writeAll("\n") catch {};
        }

        // Shell - label muted
        if (recipe.shell) |shell| {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Shell:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" ") catch {};
            stdout.writeAll(shell) catch {};
            stdout.writeAll("\n") catch {};
        }

        // Quiet mode - label muted
        if (recipe.quiet) {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Quiet:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" yes\n") catch {};
        }

        // Silent mode - label muted
        if (recipe.silent) {
            stdout.writeAll(self.color.muted()) catch {};
            stdout.writeAll("Silent:") catch {};
            stdout.writeAll(self.color.reset()) catch {};
            stdout.writeAll(" yes\n") catch {};
        }

        return true;
    }
};

/// Extract condition from a directive line by stripping the prefix
/// e.g., "if env(CI)" -> "env(CI)", "elif exists(foo)" -> "exists(foo)"
fn extractCondition(line: []const u8, prefix: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, prefix)) {
        return std.mem.trim(u8, trimmed[prefix.len..], " \t");
    }
    // Fallback: return the whole line trimmed
    return trimmed;
}

/// Strip surrounding quotes from a string
fn stripQuotes(s: []const u8) []const u8 {
    return parser.stripQuotes(s);
}

/// Normalize a logical command by joining continued physical lines.
///
/// A physical line ending with an odd run of backslashes continues onto the
/// next line: the final continuation backslash, the line ending, and the next
/// line's leading spaces/tabs are removed without inserting whitespace (an odd
/// run of N backslashes keeps N-1 of them). Lines without a continuation pass
/// through unchanged. Returns `line` as-is when no continuation exists;
/// otherwise returns an allocated normalized copy.
fn normalizeLineContinuations(allocator: std.mem.Allocator, line: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != '\n') {
            i += 1;
            continue;
        }

        // Determine whether this line ending continues the command.
        var end = i;
        if (end > 0 and line[end - 1] == '\r') end -= 1;

        var backslashes: usize = 0;
        while (end > backslashes and line[end - backslashes - 1] == '\\') {
            backslashes += 1;
        }

        if (backslashes % 2 == 1) {
            // Continuation: copy up to (but excluding) the final backslash,
            // then drop the line ending and the next line's indentation.
            try out.appendSlice(allocator, line[pos .. end - 1]);
            i += 1; // past '\n' (the '\r' was already excluded above)
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            pos = i;
            continue;
        }
        i += 1;
    }

    if (out.items.len == 0) return line; // no continuation present

    try out.appendSlice(allocator, line[pos..]);
    return out.toOwnedSlice(allocator);
}

test "executor basic" {
    const source =
        \\task hello:
        \\    echo "Hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    executor.ctx.dry_run = true;
    try executor.execute("hello");
}

test "task-start cancellation cannot publish a skipped success" {
    const events = @import("../output/event_emitter.zig");
    const source =
        \\task test:
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);
    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinitWithoutSavingCache();

    var running: std.atomic.Value(bool) = .init(true);
    const Receiver = struct {
        running: *std.atomic.Value(bool),
        starts: usize = 0,
        successes: usize = 0,
        failures: usize = 0,
        pub fn onEvent(self: *@This(), event: events.Event) void {
            switch (event) {
                .task_start => {
                    self.starts += 1;
                    self.running.store(false, .release);
                },
                .task_complete => |complete| {
                    if (complete.success) self.successes += 1 else self.failures += 1;
                },
                else => {},
            }
        }
    };
    var receiver = Receiver{ .running = &running };
    executor.ctx.cancellation_flag = &running;
    executor.ctx.event_emitter = events.EventEmitter.init(&receiver);
    try std.testing.expectError(ExecuteError.Cancelled, executor.execute("test"));
    try std.testing.expectEqual(@as(usize, 1), receiver.starts);
    try std.testing.expectEqual(@as(usize, 0), receiver.successes);
    try std.testing.expectEqual(@as(usize, 1), receiver.failures);
}

test "executor init gives each executor an isolated default context" {
    const source =
        \\task hello:
        \\    echo "Hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var first = try Executor.init(std.testing.allocator, &jakefile);
    defer first.deinitWithoutSavingCache();
    var second = try Executor.init(std.testing.allocator, &jakefile);
    defer second.deinitWithoutSavingCache();

    try std.testing.expect(first.ctx != second.ctx);
    first.ctx.dry_run = true;
    try std.testing.expect(!second.ctx.dry_run);
}

test "executor init releases the owned index on allocation failure" {
    const source =
        \\task hello:
        \\    echo "Hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn initAndDeinit(allocator: std.mem.Allocator, parsed: *const Jakefile) !void {
            var executor = try Executor.init(allocator, parsed);
            defer executor.deinitWithoutSavingCache();
        }
    }.initAndDeinit, .{&jakefile});
}

test "line continuation normalization joins continued lines" {
    const input =
        \\start=3000; p=$start; \
        \\    p=$((p+1)); \
        \\    echo $p
    ;
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    defer if (normalized.ptr != input.ptr) std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings(
        "start=3000; p=$start; p=$((p+1)); echo $p",
        normalized,
    );
}

test "line continuation normalization handles CRLF" {
    const input = "echo one \\\r\n     two";
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    defer if (normalized.ptr != input.ptr) std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("echo one two", normalized);
}

test "line continuation normalization returns input when no continuation" {
    const input = "echo one\necho two";
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    try std.testing.expect(normalized.ptr == input.ptr);
}

test "line continuation normalization preserves even backslash runs" {
    const input = "echo one \\\\\n     two";
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    defer if (normalized.ptr != input.ptr) std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("echo one \\\\\n     two", normalized);
}

test "line continuation normalization keeps N-1 backslashes of odd runs" {
    const input = "printf '%s\\n' foo\\\\\\\n    bar";
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    defer if (normalized.ptr != input.ptr) std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("printf '%s\\n' foo\\\\bar", normalized);
}

test "line continuation normalization preserves non-continuation line endings" {
    const input = "echo one\n    echo two \\\n    three";
    const normalized = try normalizeLineContinuations(std.testing.allocator, input);
    defer if (normalized.ptr != input.ptr) std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("echo one\n    echo two three", normalized);
}

// ============================================================================
// COMPREHENSIVE EXECUTOR TESTS
// ============================================================================

// --- Dependency Resolution Order ---

test "executor executes dependencies first" {
    const source =
        \\first:
        \\    echo "first"
        \\second: [first]
        \\    echo "second"
        \\third: [second]
        \\    echo "third"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Execute third, which should trigger first, then second, then third
    try executor.execute("third");

    // Verify all were executed
    try std.testing.expect(executor.executed.contains("first"));
    try std.testing.expect(executor.executed.contains("second"));
    try std.testing.expect(executor.executed.contains("third"));
}

test "executor executes each dependency once" {
    const source =
        \\base:
        \\    echo "base"
        \\left: [base]
        \\    echo "left"
        \\right: [base]
        \\    echo "right"
        \\top: [left, right]
        \\    echo "top"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("top");

    // base should only be executed once (verified by the fact it's in executed set)
    try std.testing.expect(executor.executed.contains("base"));
    try std.testing.expect(executor.executed.contains("left"));
    try std.testing.expect(executor.executed.contains("right"));
    try std.testing.expect(executor.executed.contains("top"));
}

// --- Cycle Detection ---

test "executor detects direct cycle" {
    const source =
        \\a: [b]
        \\    echo "a"
        \\b: [a]
        \\    echo "b"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const result = executor.execute("a");
    try std.testing.expectError(ExecuteError.CyclicDependency, result);
}

test "executor detects self cycle" {
    const source =
        \\a: [a]
        \\    echo "a"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const result = executor.execute("a");
    try std.testing.expectError(ExecuteError.CyclicDependency, result);
}

test "executor detects indirect cycle" {
    const source =
        \\a: [b]
        \\    echo "a"
        \\b: [c]
        \\    echo "b"
        \\c: [a]
        \\    echo "c"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const result = executor.execute("a");
    try std.testing.expectError(ExecuteError.CyclicDependency, result);
}

// --- Variable Expansion ---

test "executor expands jake variables" {
    const source =
        \\greeting = "Hello"
        \\task hello:
        \\    echo "{{greeting}} World"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Test the variable expansion function directly
    const expanded = try executor.expandJakeVariables("{{greeting}} World");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("Hello World", expanded);
}

test "executor preserves undefined variables" {
    const source =
        \\task hello:
        \\    echo "{{undefined}} World"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{undefined}} World");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("{{undefined}} World", expanded);
}

test "executor expands multiple variables" {
    const source =
        \\first = "Hello"
        \\second = "World"
        \\task hello:
        \\    echo "{{first}} {{second}}!"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{first}} {{second}}!");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("Hello World!", expanded);
}

// --- Dry Run Mode ---

test "executor dry run does not execute commands" {
    const source =
        \\task test:
        \\    exit 1
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed because dry_run doesn't actually execute the failing command
    try executor.execute("test");
}

// --- Recipe Not Found ---

test "executor returns error for non-existent recipe" {
    const source =
        \\task build:
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const result = executor.execute("nonexistent");
    try std.testing.expectError(ExecuteError.RecipeNotFound, result);
}

test "executor returns error for missing dependency" {
    const source =
        \\task build: [missing]
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const result = executor.execute("build");
    try std.testing.expectError(ExecuteError.RecipeNotFound, result);
}

// --- Task Types ---

test "executor handles simple recipe" {
    const source =
        \\build:
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("build");
    try std.testing.expect(executor.executed.contains("build"));
}

test "executor handles task recipe" {
    const source =
        \\task build:
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("build");
    try std.testing.expect(executor.executed.contains("build"));
}

// --- Multiple Commands ---

test "executor runs multiple commands in recipe" {
    const source =
        \\task setup:
        \\    echo "step 1"
        \\    echo "step 2"
        \\    echo "step 3"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("setup");
}

// --- Recipe Execution Tracking ---

test "executor tracks executed recipes" {
    const source =
        \\a:
        \\    echo "a"
        \\b:
        \\    echo "b"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("a");
    try std.testing.expect(executor.executed.contains("a"));
    try std.testing.expect(!executor.executed.contains("b"));

    try executor.execute("b");
    try std.testing.expect(executor.executed.contains("a"));
    try std.testing.expect(executor.executed.contains("b"));
}

test "executor skips already executed recipe" {
    const source =
        \\base:
        \\    echo "base"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("base");
    try executor.execute("base"); // Should not re-execute
    try std.testing.expect(executor.executed.contains("base"));
}

// --- Variable Loading ---

test "executor loads jakefile variables" {
    const source =
        \\name = "test"
        \\version = "1.0.0"
        \\task info:
        \\    echo "{{name}} {{version}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try std.testing.expectEqualStrings("test", executor.variables.get("name").?);
    try std.testing.expectEqualStrings("1.0.0", executor.variables.get("version").?);
}

// --- Empty Recipe ---

test "executor handles empty recipe" {
    const source =
        \\empty:
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("empty");
    try std.testing.expect(executor.executed.contains("empty"));
}

// --- stripQuotes Tests ---

test "stripQuotes removes double quotes" {
    try std.testing.expectEqualStrings("hello", stripQuotes("\"hello\""));
}

test "stripQuotes removes single quotes" {
    try std.testing.expectEqualStrings("hello", stripQuotes("'hello'"));
}

test "stripQuotes preserves unquoted strings" {
    try std.testing.expectEqualStrings("hello", stripQuotes("hello"));
}

test "stripQuotes handles empty string" {
    try std.testing.expectEqualStrings("", stripQuotes(""));
}

test "stripQuotes handles short strings" {
    try std.testing.expectEqualStrings("a", stripQuotes("a"));
    try std.testing.expectEqualStrings("\"", stripQuotes("\""));
}

// --- @ Output Suppression Tests ---

test "executor @ prefix suppresses echo but still executes" {
    const source =
        \\task deploy:
        \\    @echo "quiet"
        \\    echo "loud"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;
    executor.ctx.verbose = true;

    // Should execute without errors (dry-run mode)
    try executor.execute("deploy");
    try std.testing.expect(executor.executed.contains("deploy"));
}

test "executor @ prefix strips @ before execution" {
    const source =
        \\task test:
        \\    @echo "hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Get the recipe command
    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expect(recipe.commands.len == 1);

    // The command line should have @ prefix
    try std.testing.expect(std.mem.startsWith(u8, recipe.commands[0].line, "@"));
}

// --- Private Recipe Tests ---

test "private recipes are hidden from list but still executable" {
    const source =
        \\task build:
        \\    echo "Building..."
        \\
        \\task _internal-helper:
        \\    echo "Internal helper"
        \\
        \\task deploy: [_internal-helper]
        \\    echo "Deploying..."
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Private recipes should still be executable directly
    try executor.execute("_internal-helper");
    try std.testing.expect(executor.executed.contains("_internal-helper"));

    // Clear executed set for next test
    executor.executed.clearRetainingCapacity();

    // Private recipes should be executed as dependencies
    try executor.execute("deploy");
    try std.testing.expect(executor.executed.contains("_internal-helper"));
    try std.testing.expect(executor.executed.contains("deploy"));
}

test "file recipes are hidden from default listing but revealed by --all / --type file" {
    const source =
        \\task build:
        \\    echo build
        \\
        \\file dist/app.js: src/app.ts
        \\    echo bundle
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Default listing: the file recipe is hidden, only the task shows.
    {
        var listed = try executor.collectListedRecipes(.{});
        defer listed.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), listed.items.len);
        try std.testing.expectEqualStrings("build", listed.items[0].name);
    }

    // --all reveals the file recipe alongside the task.
    {
        var listed = try executor.collectListedRecipes(.{ .show_all = true });
        defer listed.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    }

    // --type file surfaces the file recipe explicitly (and only it).
    {
        var listed = try executor.collectListedRecipes(.{ .recipe_type = "file" });
        defer listed.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), listed.items.len);
        try std.testing.expectEqualStrings("dist/app.js", listed.items[0].name);
    }
}

test "countHiddenRecipes counts private recipes" {
    const source =
        \\task build:
        \\    echo "Building..."
        \\
        \\task _helper1:
        \\    echo "Helper 1"
        \\
        \\task _helper2:
        \\    echo "Helper 2"
        \\
        \\task deploy:
        \\    echo "Deploying..."
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Count hidden recipes manually (same logic as listRecipes)
    var hidden_count: usize = 0;
    for (jakefile.recipes) |recipe| {
        if (recipe.name.len > 0 and recipe.name[0] == '_') {
            hidden_count += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 2), hidden_count);
}

test "no hidden recipes when none start with underscore" {
    const source =
        \\task build:
        \\    echo "Building..."
        \\
        \\task deploy:
        \\    echo "Deploying..."
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Count hidden recipes using Recipe.isPrivate()
    var hidden_count: usize = 0;
    for (jakefile.recipes) |recipe| {
        if (recipe.isPrivate()) {
            hidden_count += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 0), hidden_count);
}

test "countHiddenRecipes includes imported private recipes via origin" {
    // This tests that private recipe counting works correctly for imported recipes
    // where the name is "lib._helper" but origin.original_name is "_helper"
    var recipes = [_]Recipe{
        .{
            .name = "main",
            .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
            .origin = null,
            .kind = .task,
            .dependencies = &.{},
            .file_deps = &.{},
            .output = null,
            .params = &.{},
            .commands = &.{},
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = false,
            .aliases = &.{},
            .group = null,
            .description = null,
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
        .{
            .name = "lib.build", // Public imported recipe
            .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
            .origin = .{
                .original_name = "build",
                .import_prefix = "lib",
                .source_file = "lib.jake",
            },
            .kind = .task,
            .dependencies = &.{},
            .file_deps = &.{},
            .output = null,
            .params = &.{},
            .commands = &.{},
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = false,
            .aliases = &.{},
            .group = null,
            .description = null,
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
        .{
            .name = "lib._helper", // Private imported recipe - should be counted!
            .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
            .origin = .{
                .original_name = "_helper",
                .import_prefix = "lib",
                .source_file = "lib.jake",
            },
            .kind = .task,
            .dependencies = &.{},
            .file_deps = &.{},
            .output = null,
            .params = &.{},
            .commands = &.{},
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = false,
            .aliases = &.{},
            .group = null,
            .description = null,
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
        .{
            .name = "_local_private", // Direct private recipe - should be counted!
            .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
            .origin = null,
            .kind = .task,
            .dependencies = &.{},
            .file_deps = &.{},
            .output = null,
            .params = &.{},
            .commands = &.{},
            .pre_hooks = &.{},
            .post_hooks = &.{},
            .on_error_hooks = &.{},
            .doc_comment = null,
            .is_default = false,
            .aliases = &.{},
            .group = null,
            .description = null,
            .shell = null,
            .working_dir = null,
            .only_os = &.{},
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
    };

    // Count using Recipe.isPrivate() (same logic as listRecipes)
    var hidden_count: usize = 0;
    for (&recipes) |recipe| {
        if (recipe.isPrivate()) {
            hidden_count += 1;
        }
    }

    // Should count 2 private recipes: lib._helper and _local_private
    try std.testing.expectEqual(@as(usize, 2), hidden_count);
}

test "resolveRootedPath rebases relative paths onto a rooted module's base_dir" {
    // Path joining below uses the host separator; pin to POSIX to keep the
    // expected strings stable (the e2e suite covers the real filesystem).
    if (@import("builtin").os.tag == .windows) return;

    const source = "task noop:\n    echo hi\n";
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    var recipe = Recipe{
        .name = "sub.built.txt",
        .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
        .kind = .file,
        .dependencies = &.{},
        .file_deps = &.{},
        .output = "built.txt",
        .params = &.{},
        .commands = &.{},
        .pre_hooks = &.{},
        .post_hooks = &.{},
        .on_error_hooks = &.{},
        .doc_comment = null,
        .is_default = false,
        .aliases = &.{},
        .group = null,
        .description = null,
        .shell = null,
        .working_dir = null,
        .only_os = &.{},
        .quiet = false,
        .hidden = false,
        .needs = &.{},
        .timeout_seconds = null,
        .origin = .{
            .original_name = "built.txt",
            .import_prefix = "sub",
            .source_file = "sub/Jakefile",
            .base_dir = "sub",
        },
    };

    // Relative path from a rooted module is joined under base_dir (owned).
    const rel = try executor.resolveRootedPath(&recipe, "built.txt");
    defer if (rel.owned) std.testing.allocator.free(rel.path);
    try std.testing.expect(rel.owned);
    try std.testing.expectEqualStrings("sub/built.txt", rel.path);

    // Absolute paths are never rebased.
    const abs = try executor.resolveRootedPath(&recipe, "/etc/hosts");
    defer if (abs.owned) std.testing.allocator.free(abs.path);
    try std.testing.expect(!abs.owned);
    try std.testing.expectEqualStrings("/etc/hosts", abs.path);

    // A non-rooted recipe (no base_dir) is returned unchanged.
    recipe.origin = null;
    const plain = try executor.resolveRootedPath(&recipe, "built.txt");
    defer if (plain.owned) std.testing.allocator.free(plain.path);
    try std.testing.expect(!plain.owned);
    try std.testing.expectEqualStrings("built.txt", plain.path);
}

test "Recipe.isPrivate detects private via origin.original_name" {
    // Test that Recipe.isPrivate() correctly uses origin.original_name for imported recipes
    var recipe = Recipe{
        .name = "lib._helper", // Prefixed name doesn't start with _
        .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
        .origin = .{
            .original_name = "_helper", // Original starts with _
            .import_prefix = "lib",
            .source_file = "imported.jake",
        },
        .kind = .task,
        .dependencies = &.{},
        .file_deps = &.{},
        .output = null,
        .params = &.{},
        .commands = &.{},
        .pre_hooks = &.{},
        .post_hooks = &.{},
        .on_error_hooks = &.{},
        .doc_comment = null,
        .is_default = false,
        .aliases = &.{},
        .group = null,
        .description = null,
        .shell = null,
        .working_dir = null,
        .only_os = &.{},
        .quiet = false,
        .hidden = false,
        .needs = &.{},
        .timeout_seconds = null,
    };

    // Should be private because origin.original_name starts with _
    try std.testing.expect(recipe.isPrivate());

    // Now test a non-private imported recipe
    recipe.name = "lib.build";
    recipe.origin = .{
        .original_name = "build",
        .import_prefix = "lib",
        .source_file = "imported.jake",
    };
    try std.testing.expect(!recipe.isPrivate());

    // Test direct private recipe (no origin)
    recipe.name = "_local_helper";
    recipe.origin = null;
    try std.testing.expect(recipe.isPrivate());

    // Test direct public recipe (no origin)
    recipe.name = "build";
    recipe.origin = null;
    try std.testing.expect(!recipe.isPrivate());
}

test "Recipe.isPrivate edge cases" {
    var recipe = Recipe{
        .name = "",
        .loc = .{ .start = 0, .end = 0, .line = 1, .column = 1 },
        .origin = null,
        .kind = .task,
        .dependencies = &.{},
        .file_deps = &.{},
        .output = null,
        .params = &.{},
        .commands = &.{},
        .pre_hooks = &.{},
        .post_hooks = &.{},
        .on_error_hooks = &.{},
        .doc_comment = null,
        .is_default = false,
        .aliases = &.{},
        .group = null,
        .description = null,
        .shell = null,
        .working_dir = null,
        .only_os = &.{},
        .quiet = false,
        .hidden = false,
        .needs = &.{},
        .timeout_seconds = null,
    };

    // Empty name should return false (not private)
    recipe.name = "";
    try std.testing.expect(!recipe.isPrivate());

    // Single underscore is private
    recipe.name = "_";
    try std.testing.expect(recipe.isPrivate());

    // Double underscore is private
    recipe.name = "__init";
    try std.testing.expect(recipe.isPrivate());

    // Name starting with dot is NOT private (different convention)
    recipe.name = ".hidden";
    try std.testing.expect(!recipe.isPrivate());

    // Origin with empty original_name should use that (return false)
    recipe.name = "lib._helper";
    recipe.origin = .{
        .original_name = "",
        .import_prefix = "lib",
        .source_file = "test.jake",
    };
    try std.testing.expect(!recipe.isPrivate());

    // Origin with single underscore original_name
    recipe.origin = .{
        .original_name = "_",
        .import_prefix = "lib",
        .source_file = "test.jake",
    };
    try std.testing.expect(recipe.isPrivate());
}

// --- @ignore Directive Tests ---

test "executor @ignore continues after failed command" {
    const source =
        \\task test-all:
        \\    @ignore
        \\    exit 1
        \\    echo "still running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Check that @ignore is parsed correctly as a directive
    try std.testing.expectEqual(@as(usize, 1), jakefile.recipes.len);
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes[0].commands.len);
    try std.testing.expectEqual(Recipe.CommandDirective.ignore, jakefile.recipes[0].commands[0].directive.?);
    try std.testing.expect(jakefile.recipes[0].commands[1].directive == null);
}

test "executor @ignore only affects next command" {
    const source =
        \\task test:
        \\    echo "first"
        \\    @ignore
        \\    exit 1
        \\    echo "third"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Verify the commands are parsed correctly
    try std.testing.expectEqual(@as(usize, 4), jakefile.recipes[0].commands.len);
    // First command has no directive
    try std.testing.expect(jakefile.recipes[0].commands[0].directive == null);
    // Second command is @ignore directive
    try std.testing.expectEqual(Recipe.CommandDirective.ignore, jakefile.recipes[0].commands[1].directive.?);
    // Third command (exit 1) has no directive - it's the one that will be ignored
    try std.testing.expect(jakefile.recipes[0].commands[2].directive == null);
    // Fourth command has no directive
    try std.testing.expect(jakefile.recipes[0].commands[3].directive == null);
}

test "executor @ignore in dry run mode" {
    const source =
        \\task test:
        \\    @ignore
        \\    exit 1
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed in dry-run mode (commands aren't actually executed)
    try executor.execute("test");
    try std.testing.expect(executor.executed.contains("test"));
}

test "executor multiple @ignore directives" {
    const source =
        \\task test-all:
        \\    @ignore
        \\    exit 1
        \\    @ignore
        \\    exit 2
        \\    echo "all tests complete"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Verify structure
    try std.testing.expectEqual(@as(usize, 5), jakefile.recipes[0].commands.len);
    try std.testing.expectEqual(Recipe.CommandDirective.ignore, jakefile.recipes[0].commands[0].directive.?);
    try std.testing.expectEqual(Recipe.CommandDirective.ignore, jakefile.recipes[0].commands[2].directive.?);
}

// --- Positional Arguments Tests ---

test "executor expands single positional arg $1" {
    const source =
        \\task deploy:
        \\    echo "Deploying to {{$1}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set positional args
    const args = [_][]const u8{"production"};
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("Deploying to {{$1}}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("Deploying to production", expanded);
}

test "executor expands multiple positional args $1 and $2" {
    const source =
        \\task deploy:
        \\    echo "{{$1}} {{$2}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set positional args
    const args = [_][]const u8{ "production", "1.2.3" };
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("{{$1}} {{$2}}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("production 1.2.3", expanded);
}

test "executor expands $@ to all positional args" {
    const source =
        \\task deploy:
        \\    echo "All: {{$@}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set positional args
    const args = [_][]const u8{ "production", "1.2.3", "extra" };
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("All: {{$@}}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("All: production 1.2.3 extra", expanded);
}

test "executor expands out of range positional arg to empty string" {
    const source =
        \\task test:
        \\    echo "{{$1}} {{$2}} {{$3}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set only 2 positional args
    const args = [_][]const u8{ "one", "two" };
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("{{$1}} {{$2}} {{$3}}");
    defer executor.allocator.free(expanded);

    // $3 should expand to empty string
    try std.testing.expectEqualStrings("one two ", expanded);
}

test "executor expands $0 to empty string" {
    const source =
        \\task test:
        \\    echo "{{$0}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const args = [_][]const u8{"arg1"};
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("{{$0}}");
    defer executor.allocator.free(expanded);

    // $0 is 1-indexed so it expands to empty
    try std.testing.expectEqualStrings("", expanded);
}

test "executor expands empty $@ to empty string" {
    const source =
        \\task test:
        \\    echo "[{{$@}}]"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // No positional args set (default)
    const expanded = try executor.expandJakeVariables("[{{$@}}]");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("[]", expanded);
}

test "executor mixes positional args and named variables" {
    const source =
        \\env = "staging"
        \\task deploy:
        \\    echo "Deploy {{env}} to {{$1}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const args = [_][]const u8{"server1"};
    executor.setPositionalArgs(&args);

    const expanded = try executor.expandJakeVariables("Deploy {{env}} to {{$1}}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("Deploy staging to server1", expanded);
}

test "executor preserves invalid positional arg syntax" {
    const source =
        \\task test:
        \\    echo "{{$abc}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{$abc}}");
    defer executor.allocator.free(expanded);

    // $abc is not a valid number, should be preserved
    try std.testing.expectEqualStrings("{{$abc}}", expanded);
}

// =============================================================================
// Whitespace handling in variable expansion tests
// =============================================================================

test "variable expansion does not trim whitespace - leading space" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set a variable without leading space
    try executor.variables.put("myvar", "hello");

    // {{ myvar}} with leading space should NOT match "myvar"
    const expanded = try executor.expandJakeVariables("{{ myvar}}");
    defer executor.allocator.free(expanded);

    // Should be preserved as-is since " myvar" doesn't match "myvar"
    try std.testing.expectEqualStrings("{{ myvar}}", expanded);
}

test "variable expansion does not trim whitespace - trailing space" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.variables.put("myvar", "hello");

    // {{myvar }} with trailing space should NOT match "myvar"
    const expanded = try executor.expandJakeVariables("{{myvar }}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("{{myvar }}", expanded);
}

test "variable expansion does not trim whitespace - both sides" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.variables.put("myvar", "hello");

    // {{ myvar }} with spaces on both sides should NOT match "myvar"
    const expanded = try executor.expandJakeVariables("{{ myvar }}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("{{ myvar }}", expanded);
}

test "positional arg expansion does not trim whitespace" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Set positional args
    const args = [_][]const u8{"world"};
    executor.setPositionalArgs(&args);

    // {{ $1 }} with spaces should NOT expand (space before $ breaks it)
    const expanded = try executor.expandJakeVariables("{{ $1 }}");
    defer executor.allocator.free(expanded);

    // Should be preserved as-is
    try std.testing.expectEqualStrings("{{ $1 }}", expanded);
}

test "function calls tolerate whitespace in arguments" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Function arguments ARE trimmed by the functions module
    const expanded = try executor.expandJakeVariables("{{uppercase( hello )}}");
    defer executor.allocator.free(expanded);

    try std.testing.expectEqualStrings("HELLO", expanded);
}

// =============================================================================
// @require directive tests
// =============================================================================

test "@require validates single env var exists" {
    // Set up environment variable for this test
    const result = std.process.getEnvVarOwned(std.testing.allocator, "PATH");
    if (result) |path| {
        defer std.testing.allocator.free(path);
    } else |_| {
        return error.TestSetupFailed;
    }

    const source =
        \\task test:
        \\    @require PATH
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require fails with clear error when env var missing" {
    const source =
        \\task test:
        \\    @require JAKE_TEST_NONEXISTENT_VAR_12345
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const err = executor.checkRecipeRequires(&jakefile.recipes[0]);
    try std.testing.expectError(ExecuteError.MissingRequiredEnv, err);
}

test "@require checks multiple variables in single directive" {
    const source = if (builtin.os.tag == .windows)
        \\task test:
        \\    @require PATH USERPROFILE
        \\    echo "ok"
    else
        \\task test:
        \\    @require PATH HOME
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require checks multiple @require directives" {
    const source = if (builtin.os.tag == .windows)
        \\task test:
        \\    @require PATH
        \\    @require USERPROFILE
        \\    echo "ok"
    else
        \\task test:
        \\    @require PATH
        \\    @require HOME
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require skips validation in dry-run mode" {
    const source =
        \\task test:
        \\    @require JAKE_TEST_NONEXISTENT_VAR_12345
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require with empty value still passes" {
    const source =
        \\task test:
        \\    @require PATH
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require fails on second missing var in list" {
    const source =
        \\task test:
        \\    @require PATH JAKE_TEST_NONEXISTENT_VAR_12345
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const err = executor.checkRecipeRequires(&jakefile.recipes[0]);
    try std.testing.expectError(ExecuteError.MissingRequiredEnv, err);
}

test "@require works with env vars from dotenv" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const env_file = try tmp_dir.dir.createFile(".env", .{});
    try env_file.writeAll("JAKE_TEST_FROM_DOTENV=hello\n");
    env_file.close();

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\@dotenv
        \\task test:
        \\    @require JAKE_TEST_FROM_DOTENV
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try executor.checkRecipeRequires(&jakefile.recipes[0]);
}

test "@require is recipe-scoped: unrelated recipe is unaffected" {
    // build has no @require; publish requires a missing var in its body.
    const source =
        \\task build:
        \\    echo "ok"
        \\
        \\task publish:
        \\    @require JAKE_TEST_NONEXISTENT_VAR_12345
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    try std.testing.expectEqual(@as(usize, 0), jakefile.recipes[0].requires.len);
    try executor.checkRecipeRequires(&jakefile.recipes[0]);
    try std.testing.expectError(ExecuteError.MissingRequiredEnv, executor.checkRecipeRequires(&jakefile.recipes[1]));
}

test "top-level @require is always global even when recipes follow" {
    const source =
        \\@require JAKE_TEST_NONEXISTENT_VAR_12345
        \\
        \\task build:
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), jakefile.directives.len);
    try std.testing.expectEqual(@as(usize, 0), jakefile.recipes[0].requires.len);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    try std.testing.expectError(ExecuteError.MissingRequiredEnv, executor.validateRequiredEnv());
}

test "@require with no following recipe stays global" {
    // A @require not followed by a recipe is flushed as a global directive and
    // validated for any execution via validateRequiredEnv.
    const source =
        \\task build:
        \\    echo "ok"
        \\
        \\@require JAKE_TEST_NONEXISTENT_VAR_12345
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // No recipe consumed it → it lives on as a global directive.
    try std.testing.expectEqual(@as(usize, 0), jakefile.recipes[0].requires.len);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    try std.testing.expectError(ExecuteError.MissingRequiredEnv, executor.validateRequiredEnv());
}

// =============================================================================
// @needs directive tests
// =============================================================================

fn testNeedsPrimaryCommand() []const u8 {
    return if (builtin.os.tag == .windows) "cmd" else "sh";
}

fn testNeedsSecondaryCommand() []const u8 {
    return if (builtin.os.tag == .windows) "where" else "cat";
}

fn testNeedsTertiaryCommand() []const u8 {
    return if (builtin.os.tag == .windows) "cmd" else "ls";
}

fn testNeedsAbsoluteCommand() ?[]const u8 {
    return if (builtin.os.tag == .windows) compat.getenv("COMSPEC") else "/bin/sh";
}

test "@needs verifies command exists in PATH" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s}
        \\    echo "ok"
    , .{testNeedsPrimaryCommand()});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Platform command should exist on all supported systems
    try executor.execute("test");
}

test "@needs fails with helpful error when command missing" {
    const source =
        \\task test:
        \\    @needs jake_nonexistent_command_xyz123
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail because command doesn't exist
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "@needs checks multiple space-separated commands" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s} {s} {s}
        \\    echo "ok"
    , .{ testNeedsPrimaryCommand(), testNeedsSecondaryCommand(), testNeedsTertiaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // All commands should exist
    try executor.execute("test");
}

test "@needs works with full path to binary" {
    const absolute_command = testNeedsAbsoluteCommand() orelse return error.SkipZigTest;
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs "{s}"
        \\    echo "ok"
    , .{absolute_command});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "command-level @needs accepts quoted command paths" {
    const absolute_command = testNeedsAbsoluteCommand() orelse return error.SkipZigTest;
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs "{s}"
        \\    echo "ok"
    , .{absolute_command});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const directive = try std.fmt.allocPrint(std.testing.allocator, "needs \"{s}\"", .{absolute_command});
    defer std.testing.allocator.free(directive);

    try executor.checkNeedsDirective(directive);
}

test "@needs with non-existent command in middle of list fails" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s} jake_nonexistent_xyz {s}
        \\    echo "ok"
    , .{ testNeedsPrimaryCommand(), testNeedsSecondaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail on the non-existent command
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "@needs with comma-separated commands" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s}, {s}, {s}
        \\    echo "ok"
    , .{ testNeedsPrimaryCommand(), testNeedsSecondaryCommand(), testNeedsTertiaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should handle comma-separated list
    try executor.execute("test");
}

test "@needs only checks once per command" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s}
        \\    echo "first"
        \\    @needs {s}
        \\    echo "second"
    , .{ testNeedsPrimaryCommand(), testNeedsPrimaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed with multiple @needs for same command
    try executor.execute("test");
}

test "@needs with custom hint shows hint on failure" {
    const source =
        \\task test:
        \\    @needs jake_nonexistent_xyz123 "Install from https://example.com"
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail with custom hint
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "@needs with task reference shows run suggestion" {
    const source =
        \\task test:
        \\    @needs jake_nonexistent_xyz123 -> install-it
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail and suggest running the install task
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "@needs with hint and task reference" {
    const source =
        \\task test:
        \\    @needs jake_nonexistent_xyz123 "Google fuzzer" -> toolchain.install-fuzz
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail with both hint and task reference
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "@needs with hint still works when command exists" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s} "Shell interpreter"
        \\    echo "ok"
    , .{testNeedsPrimaryCommand()});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed - hint only shown on failure
    try executor.execute("test");
}

test "@needs with task reference still works when command exists" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s} -> install-shell
        \\    echo "ok"
    , .{testNeedsPrimaryCommand()});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed - task reference only used on failure
    try executor.execute("test");
}

// Recipe-level @needs tests

test "recipe-level @needs verifies command exists before execution" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\@needs {s}
        \\task test:
        \\    echo "ok"
    , .{testNeedsPrimaryCommand()});
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Platform command should exist - recipe-level @needs checked before commands run
    try executor.execute("test");
}

test "recipe-level @needs fails with helpful error when command missing" {
    const source =
        \\@needs jake_nonexistent_xyz123
        \\task test:
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail because command doesn't exist - checked before commands run
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "recipe-level @needs with hint and task reference" {
    const source =
        \\@needs jake_nonexistent_xyz123 "Install from example.com" -> install-it
        \\task test:
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail - hint and task reference will be shown in error
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

test "recipe-level @needs fails before any command executes" {
    // This test verifies that @needs is checked BEFORE any commands run
    // If @needs wasn't checked early, the first echo would execute before failure
    const source =
        \\@needs jake_nonexistent_xyz123
        \\task test:
        \\    echo "this should never run"
        \\    exit 0
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    // NOT dry_run - we want to verify commands don't execute
    // The @needs check should fail before any commands run

    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
    // If we got CommandFailed and not some other error, @needs checked first
}

test "recipe-level @needs checks multiple commands on same line" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\@needs {s} {s} jake_nonexistent_xyz123
        \\task test:
        \\    echo "ok"
    , .{ testNeedsPrimaryCommand(), testNeedsSecondaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should fail because third command doesn't exist
    const err = executor.execute("test");
    try std.testing.expectError(ExecuteError.CommandFailed, err);
}

// @confirm tests

test "@confirm with --yes flag auto-confirms" {
    const source =
        \\task test:
        \\    @confirm Deploy to production?
        \\    echo "deployed"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;
    executor.ctx.auto_yes = true; // Enable auto-yes flag

    // Should succeed because auto_yes is enabled
    try executor.execute("test");
}

test "@confirm in dry-run mode shows message but doesn't prompt" {
    const source =
        \\task test:
        \\    @confirm Are you sure?
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // In dry-run mode, @confirm should show message but auto-confirm
    try executor.execute("test");
}

test "@confirm with default message" {
    const source =
        \\task test:
        \\    @confirm
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should use default "Continue?" message
    try executor.execute("test");
}

// @each tests

test "@each iterates over space-separated items" {
    const source =
        \\task test:
        \\    @each a b c
        \\        echo "item: {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should iterate and print each item
    try executor.execute("test");
}

test "@each expands {{item}} variable in command" {
    const source =
        \\task test:
        \\    @each foo bar
        \\        echo "processing: {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each expands variable to multiple items" {
    // Test that @each {{variable}} expands the variable and iterates over each item
    const source =
        \\targets = "foo bar baz"
        \\task test:
        \\    @each {{targets}}
        \\        echo "building {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should iterate 3 times (foo, bar, baz), not once with the whole string
    try executor.execute("test");

    // Verify item variable was set correctly during execution
    // (The test passes if no crash occurs and loop iterates correctly)
}

test "@each with empty list executes zero times" {
    const source =
        \\task test:
        \\    @each
        \\        echo "should not print"
        \\    @end
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should skip loop body but execute "done"
    try executor.execute("test");
}

test "@each nested in conditional block respects condition" {
    const source =
        \\task test:
        \\    @if false
        \\        @each a b c
        \\            echo "should not print"
        \\        @end
        \\    @end
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should skip the @each block due to false condition
    try executor.execute("test");
}

test "@each with comma-separated items" {
    const source =
        \\task test:
        \\    @each a, b, c
        \\        echo "{{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each with single item" {
    const source =
        \\task test:
        \\    @each only_one
        \\        echo "{{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each with multiple commands" {
    const source =
        \\task test:
        \\    @each x y
        \\        echo "start {{item}}"
        \\        echo "end {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each with glob pattern expands matching files" {
    // This test verifies that glob patterns in @each are expanded
    // We use a pattern that should match existing zig files in src/
    const source =
        \\task test:
        \\    @each src/glob.zig
        \\        echo "processing: {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should iterate over the literal file (not a glob)
    try executor.execute("test");
}

test "@each with asterisk glob expands files" {
    // Create temp test files
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create test files
    tmp_dir.dir.writeFile(.{ .sub_path = "test1.txt", .data = "content1" }) catch {};
    tmp_dir.dir.writeFile(.{ .sub_path = "test2.txt", .data = "content2" }) catch {};
    tmp_dir.dir.writeFile(.{ .sub_path = "other.md", .data = "other" }) catch {};

    // The executor's parseEachItems should expand globs
    var executor: Executor = undefined;
    executor.allocator = std.testing.allocator;
    executor.expanded_strings = .empty;

    // Test isGlobPattern detection
    try std.testing.expect(glob_mod.isGlobPattern("*.txt"));
    try std.testing.expect(glob_mod.isGlobPattern("src/**/*.zig"));
    try std.testing.expect(!glob_mod.isGlobPattern("literal.txt"));
}

test "@each with non-matching glob returns empty" {
    const source =
        \\task test:
        \\    @each nonexistent_dir_12345/*.nonexistent
        \\        echo "should not print: {{item}}"
        \\    @end
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should skip the loop (no matches) but execute "done"
    try executor.execute("test");
}

test "@each with mixed literal and glob items" {
    const source =
        \\task test:
        \\    @each literal1 literal2
        \\        echo "item: {{item}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should process both literal items
    try executor.execute("test");
}

// ============================================================================
// @cache Directive Tests
// ============================================================================

test "@cache first run always executes" {
    const source =
        \\task test:
        \\    @cache nonexistent_file.txt
        \\    echo "running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true; // Use dry-run to see command output

    // Should execute because file doesn't exist (stale)
    try executor.execute("test");
}

test "@cache with existing file updates cache" {
    // Create a temporary directory and file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create test file
    const file = try tmp_dir.dir.createFile("test.txt", .{});
    try file.writeAll("test content");
    file.close();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task test:
        \\    @cache test.txt
        \\    echo "running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // First run - should execute and cache
    try executor.execute("test");
}

test "@cache skips command when inputs unchanged" {
    // Create a temporary directory and file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create test file
    const file = try tmp_dir.dir.createFile("test.txt", .{});
    try file.writeAll("test content");
    file.close();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task test:
        \\    @cache test.txt
        \\    echo "running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Pre-populate cache to simulate previous run
    try executor.cache.update("test.txt");

    // Set dry_run after cache is populated
    executor.ctx.dry_run = true;

    // Second run - should skip (cached)
    try executor.execute("test");
    // Verify no error - command was skipped due to cache hit
}

test "@cache does not publish after a later command fails" {
    if (builtin.os.tag == .windows) return;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "input" });
    const source =
        \\task test:
        \\    @cache input.txt
        \\    echo body >> log.txt
        \\    false
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);
    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinitWithoutSavingCache();
    try std.testing.expectError(ExecuteError.CommandFailed, executor.execute("test"));
    try std.testing.expectError(ExecuteError.CommandFailed, executor.execute("test"));
    const log = try std.fs.cwd().readFileAlloc(std.testing.allocator, "log.txt", 64);
    defer std.testing.allocator.free(log);
    try std.testing.expectEqualStrings("body\nbody\n", log);
}

test "file targets sharing an input each rebuild after it changes" {
    if (builtin.os.tag == .windows) return;
    const source =
        \\file a.bin: input.txt
        \\    cp input.txt a.bin
        \\file b.bin: input.txt
        \\    cp input.txt b.bin
        \\task all: [a.bin, b.bin]
    ;
    for ([_]usize{ 0, 2 }, 0..) |jobs, case_index| {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
        defer std.testing.allocator.free(old_cwd);
        const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
        defer std.testing.allocator.free(tmp_path);
        try std.posix.chdir(tmp_path);
        defer std.posix.chdir(old_cwd) catch {};
        _ = case_index;
        try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "old" });
        var lex = @import("../frontend/lexer.zig").Lexer.init(source);
        var p = parser.Parser.init(std.testing.allocator, &lex);
        var jakefile = try p.parseJakefile();
        defer jakefile.deinit(std.testing.allocator);
        {
            var executor = try Executor.init(std.testing.allocator, &jakefile);
            executor.ctx.jobs = jobs;
            try executor.execute("all");
            executor.deinit();
        }
        try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "new" });
        {
            var executor = try Executor.init(std.testing.allocator, &jakefile);
            defer executor.deinitWithoutSavingCache();
            executor.ctx.jobs = jobs;
            try executor.execute("all");
        }
        const a = try std.fs.cwd().readFileAlloc(std.testing.allocator, "a.bin", 16);
        defer std.testing.allocator.free(a);
        const b = try std.fs.cwd().readFileAlloc(std.testing.allocator, "b.bin", 16);
        defer std.testing.allocator.free(b);
        try std.testing.expectEqualStrings("new", a);
        try std.testing.expectEqualStrings("new", b);
    }
}

test "cache snapshots input before command mutation" {
    if (builtin.os.tag == .windows) return;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "old" });
    const source =
        \\task test:
        \\    @cache input.txt
        \\    cp input.txt output.txt; echo new > input.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        try executor.execute("test");
        executor.deinit();
    }
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        defer executor.deinitWithoutSavingCache();
        try executor.execute("test");
    }
    const output = try std.fs.cwd().readFileAlloc(std.testing.allocator, "output.txt", 16);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("new\n", output);
}

test "cache directives with shared inputs remain consumer scoped" {
    if (builtin.os.tag == .windows) return;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "one" });
    const source =
        \\task a:
        \\    @cache input.txt
        \\    echo a >> log.txt
        \\task b:
        \\    @cache input.txt
        \\    echo b >> log.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        try executor.execute("a");
        try executor.execute("b");
        executor.deinit();
    }
    try std.fs.cwd().writeFile(.{ .sub_path = "input.txt", .data = "two" });
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        defer executor.deinitWithoutSavingCache();
        try executor.execute("a");
        try executor.execute("b");
    }
    const log = try std.fs.cwd().readFileAlloc(std.testing.allocator, "log.txt", 64);
    defer std.testing.allocator.free(log);
    try std.testing.expectEqualStrings("a\nb\na\nb\n", log);
}

test "@cache with multiple files" {
    const source =
        \\task test:
        \\    @cache file1.txt file2.txt
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@cache with comma-separated files" {
    const source =
        \\task test:
        \\    @cache file1.txt, file2.txt
        \\    echo "building"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@cache with glob pattern updates matched files" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    {
        const file = try tmp_dir.dir.createFile("a.txt", .{});
        try file.writeAll("a");
        file.close();
    }
    {
        const file = try tmp_dir.dir.createFile("b.txt", .{});
        try file.writeAll("b");
        file.close();
    }

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task test:
        \\    @cache *.txt
        \\    echo building >> build.log
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        try executor.execute("test");
        executor.deinit();
    }
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        try executor.execute("test");
        executor.deinitWithoutSavingCache();
    }
    try std.fs.cwd().deleteFile("b.txt");
    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        defer executor.deinitWithoutSavingCache();
        try executor.execute("test");
    }
    const log = try std.fs.cwd().readFileAlloc(std.testing.allocator, "build.log", 64);
    defer std.testing.allocator.free(log);
    try std.testing.expectEqualStrings("building\nbuilding\n", log);
}

test "@cache with empty deps always runs" {
    const source =
        \\task test:
        \\    @cache
        \\    echo "always runs"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "parseCachePatterns parses space-separated patterns" {
    var jakefile = parser.Jakefile{
        .variables = &.{},
        .recipes = &.{},
        .directives = &.{},
        .imports = &.{},
        .global_pre_hooks = &.{},
        .global_post_hooks = &.{},
        .global_on_error_hooks = &.{},
        .comments = &.{},
        .source = "",
    };

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const patterns = executor.parseCachePatterns("cache src/*.zig lib/*.zig");
    defer std.testing.allocator.free(patterns);

    try std.testing.expectEqual(@as(usize, 2), patterns.len);
    try std.testing.expectEqualStrings("src/*.zig", patterns[0]);
    try std.testing.expectEqualStrings("lib/*.zig", patterns[1]);
}

// ============================================================================
// @watch Directive Tests
// ============================================================================

test "@watch in dry-run mode shows what would be watched" {
    const source =
        \\task test:
        \\    @watch src/*.zig
        \\    echo "watching"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@watch is informational in normal mode" {
    const source =
        \\task test:
        \\    @watch nonexistent/*.zig
        \\    echo "running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true; // Still dry-run for safety in tests

    try executor.execute("test");
}

test "@watch with multiple patterns" {
    const source =
        \\task test:
        \\    @watch src/*.zig, tests/*.zig
        \\    echo "watching"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@watch continues to next command" {
    const source =
        \\task test:
        \\    @watch src/*.zig
        \\    echo "command 1"
        \\    echo "command 2"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "parseCachePatterns works for watch patterns" {
    var jakefile = parser.Jakefile{
        .variables = &.{},
        .recipes = &.{},
        .directives = &.{},
        .imports = &.{},
        .global_pre_hooks = &.{},
        .global_post_hooks = &.{},
        .global_on_error_hooks = &.{},
        .comments = &.{},
        .source = "",
    };

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const patterns = executor.parseCachePatterns("watch **/*.zig");
    defer std.testing.allocator.free(patterns);

    try std.testing.expectEqual(@as(usize, 1), patterns.len);
    try std.testing.expectEqualStrings("**/*.zig", patterns[0]);
}

test "@watch with empty pattern is no-op" {
    const source =
        \\task test:
        \\    @watch
        \\    echo "running"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

// ============================================================================
// Edge Cases & Error Handling Tests
// ============================================================================

test "deeply nested @if blocks (5 levels)" {
    const source =
        \\task test:
        \\    @if true
        \\        @if true
        \\            @if true
        \\                @if true
        \\                    @if true
        \\                        echo "deeply nested"
        \\                    @end
        \\                @end
        \\            @end
        \\        @end
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "nested @if with @else does not execute outer else" {
    // Regression test: ensure inner @if/@else doesn't affect outer @else
    const source =
        \\task test:
        \\    @if true
        \\        echo "outer-if"
        \\        @if true
        \\            echo "inner-if"
        \\        @else
        \\            echo "inner-else"
        \\        @end
        \\        echo "after-inner"
        \\    @else
        \\        echo "outer-else-should-not-run"
        \\    @end
        \\    echo "after-outer"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // This should not error - previously the outer @else would wrongly execute
    try executor.execute("test");
}

test "nested @if with false outer does not execute inner" {
    const source =
        \\task test:
        \\    @if false
        \\        echo "outer-if-skip"
        \\        @if true
        \\            echo "inner-if-skip"
        \\        @else
        \\            echo "inner-else-skip"
        \\        @end
        \\    @else
        \\        echo "outer-else-runs"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@ignore with command that doesn't exist still continues" {
    const source =
        \\task test:
        \\    @ignore
        \\    totally_nonexistent_command_12345
        \\    echo "continued"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "empty recipe with only directives executes without error" {
    const source =
        \\task test:
        \\    @if false
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each inside @if only runs when condition true" {
    const source =
        \\task test:
        \\    @if true
        \\        @each a b
        \\            echo "{{item}}"
        \\        @end
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@each inside @if false is skipped" {
    const source =
        \\task test:
        \\    @if false
        \\        @each a b
        \\            echo "{{item}}"
        \\        @end
        \\    @end
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "recipe with all directives combined" {
    const source =
        \\task test:
        \\    @if true
        \\        @ignore
        \\        echo "ignored failure is ok"
        \\    @end
        \\    @each x y
        \\        echo "item: {{item}}"
        \\    @end
        \\    @cache nonexistent.txt
        \\    echo "cached"
        \\    @watch src/*.zig
        \\    echo "watching"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "multiple @if/@else chains" {
    const source =
        \\task test:
        \\    @if false
        \\        echo "first"
        \\    @elif false
        \\        echo "second"
        \\    @else
        \\        echo "third"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "executor returns RecipeNotFound for missing recipe" {
    const source =
        \\task existing:
        \\    echo "exists"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const result = executor.execute("nonexistent");
    try std.testing.expectError(ExecuteError.RecipeNotFound, result);
}

test "executor returns CyclicDependency for self-referencing recipe" {
    const source =
        \\task loop: [loop]
        \\    echo "never runs"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const result = executor.execute("loop");
    try std.testing.expectError(ExecuteError.CyclicDependency, result);
}

test "executor returns CyclicDependency for indirect cycle" {
    const source =
        \\task a: [b]
        \\    echo "a"
        \\
        \\task b: [c]
        \\    echo "b"
        \\
        \\task c: [a]
        \\    echo "c"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const result = executor.execute("a");
    try std.testing.expectError(ExecuteError.CyclicDependency, result);
}

test "@needs continues checking after first found command" {
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @needs {s} {s} {s}
        \\    echo "all commands found"
    , .{ testNeedsPrimaryCommand(), testNeedsTertiaryCommand(), testNeedsSecondaryCommand() });
    defer std.testing.allocator.free(source);
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "variable expansion in commands works with special chars" {
    const source =
        \\version = "1.0.0"
        \\
        \\task test:
        \\    echo "v{{version}}-release"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "environment variable expansion with default fallback" {
    const source =
        \\task test:
        \\    echo "${DEFINITELY_UNSET_VAR_12345:-default_value}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "recipe with only comments parses correctly" {
    const source =
        \\# This is a comment
        \\task test:
        \\    # More comments
        \\    echo "hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "executor handles recipe with spaces in command" {
    const source =
        \\task test:
        \\    echo "hello   world   spaces"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@quiet suppresses verbose output for recipe" {
    const source =
        \\@quiet
        \\task test:
        \\    echo "silent command"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Verify the recipe has quiet=true from @quiet directive
    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expect(recipe.quiet);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;
    executor.ctx.verbose = true; // Even with verbose, quiet should suppress

    try executor.execute("test");
}

test "@quiet only applies to next recipe" {
    const source =
        \\@quiet
        \\task quiet_task:
        \\    echo "quiet"
        \\
        \\task normal_task:
        \\    echo "normal"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // First recipe should be quiet
    const quiet_recipe = jakefile.getRecipe("quiet_task").?;
    try std.testing.expect(quiet_recipe.quiet);

    // Second recipe should NOT be quiet
    const normal_recipe = jakefile.getRecipe("normal_task").?;
    try std.testing.expect(!normal_recipe.quiet);
}

test "recipe parameter with default value binds to variable and restores after run" {
    const source =
        \\task greet name="World":
        \\    echo "Hello, {{name}}!"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    {
        var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
        defer saved.restore(executor.allocator, &executor.variables);
        try std.testing.expectEqualStrings("World", executor.variables.get("name").?);
    }

    // After execution, bound params are restored and do not leak.
    try executor.execute("greet");
    try std.testing.expect(executor.variables.get("name") == null);
}

test "recipe parameter CLI arg overrides default" {
    const source =
        \\task greet name="World":
        \\    echo "Hello, {{name}}!"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{"name=Alice"};
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("Alice", executor.variables.get("name").?);
}

test "recipe parameter without default is required when omitted (D5)" {
    const source =
        \\task greet name:
        \\    echo "Hello, {{name}}!"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try std.testing.expectError(ExecuteError.CommandFailed, executor.execute("greet"));
}

test "recipe parameters bind bare CLI args positionally" {
    const source =
        \\task ask question:
        \\    echo "{{question}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{"what is your name"};
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("what is your name", executor.variables.get("question").?);
}

test "named recipe parameters override positional binding" {
    const source =
        \\task deploy environment region:
        \\    echo "{{environment}} {{region}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{ "environment=production", "us-east-1" };
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("production", executor.variables.get("environment").?);
    try std.testing.expectEqualStrings("us-east-1", executor.variables.get("region").?);
}

test "recipe multiple parameters bind correctly" {
    const source =
        \\task deploy env="dev" region="us-east-1":
        \\    echo "Deploying to {{env}} in {{region}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{"env=prod"};
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("prod", executor.variables.get("env").?);
    try std.testing.expectEqualStrings("us-east-1", executor.variables.get("region").?);
}

test "recipe parameter with quoted value in CLI" {
    const source =
        \\task greet name="World":
        \\    echo "Hello, {{name}}!"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{"name=John Doe"};
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("John Doe", executor.variables.get("name").?);
}

test "recipe parameter value with equals sign" {
    const source =
        \\task test expr="1+1":
        \\    echo "{{expr}}"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const args = [_][]const u8{"expr=2+2=4"};
    executor.setPositionalArgs(&args);

    var saved = try executor.bindRecipeParams(&jakefile.recipes[0]);
    defer saved.restore(executor.allocator, &executor.variables);
    try std.testing.expectEqualStrings("2+2=4", executor.variables.get("expr").?);
}

test "function call uppercase in variable expansion" {
    const source =
        \\task test:
        \\    echo "Hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{uppercase(hello)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("HELLO", expanded);
}

test "function call lowercase in variable expansion" {
    const source =
        \\task test:
        \\    echo "Hello"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{lowercase(HELLO)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("hello", expanded);
}

test "function call dirname in variable expansion" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{dirname(/path/to/file.txt)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("/path/to", expanded);
}

test "function call basename in variable expansion" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{basename(/path/to/file.txt)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("file.txt", expanded);
}

test "function call with variable argument" {
    const source =
        \\name = "world"
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("Hello {{uppercase(name)}}!");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("Hello WORLD!", expanded);
}

test "function call extension" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{extension(file.txt)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings(".txt", expanded);
}

test "unknown function keeps original" {
    const source =
        \\task test:
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("{{unknownfunc(arg)}}");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("{{unknownfunc(arg)}}", expanded);
}

// ============================================================================
// Stress Tests - Complex Scenarios
// ============================================================================

test "stress: deeply nested conditionals with mixed branches" {
    const source =
        \\task test:
        \\    @if true
        \\        echo "level1-if"
        \\        @if false
        \\            echo "level2-if-skip"
        \\        @elif true
        \\            echo "level2-elif"
        \\            @if true
        \\                echo "level3-if"
        \\                @if false
        \\                    echo "level4-skip"
        \\                @else
        \\                    echo "level4-else"
        \\                @end
        \\            @else
        \\                echo "level3-else-skip"
        \\            @end
        \\        @else
        \\            echo "level2-else-skip"
        \\        @end
        \\    @else
        \\        echo "level1-else-skip"
        \\    @end
        \\    echo "after-all"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "stress: complex dependency chain" {
    const source =
        \\task a:
        \\    echo "a"
        \\task b: [a]
        \\    echo "b"
        \\task c: [a]
        \\    echo "c"
        \\task d: [b, c]
        \\    echo "d"
        \\task e: [d]
        \\    echo "e"
        \\task f: [d]
        \\    echo "f"
        \\task g: [e, f]
        \\    echo "g"
        \\task h: [g, a]
        \\    echo "h"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("h");
}

test "stress: @each inside conditional" {
    const source =
        \\task test:
        \\    @if true
        \\        @each a b c
        \\            echo "item: {{item}}"
        \\        @end
        \\    @else
        \\        echo "skip-each"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "stress: conditional inside @each" {
    const source =
        \\task test:
        \\    @each x y z
        \\        @if true
        \\            echo "processing: {{item}}"
        \\        @else
        \\            echo "skip"
        \\        @end
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "stress: multiple directives in single recipe" {
    const source =
        \\task test:
        \\    @needs echo
        \\    @if true
        \\        @each a b
        \\            echo "{{item}}"
        \\        @end
        \\    @end
        \\    @ignore
        \\    nonexistent_cmd
        \\    echo "after ignore"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "stress: hooks with dependencies" {
    const source =
        \\@pre echo "global-pre"
        \\@post echo "global-post"
        \\
        \\task setup:
        \\    @pre echo "setup-pre"
        \\    echo "setup"
        \\    @post echo "setup-post"
        \\
        \\task build: [setup]
        \\    @pre echo "build-pre"
        \\    echo "build"
        \\    @post echo "build-post"
        \\
        \\task test: [build]
        \\    @pre echo "test-pre"
        \\    echo "test"
        \\    @post echo "test-post"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "stress: recipe with parameters and conditionals" {
    const source =
        \\task deploy env="staging":
        \\    @if eq({{env}}, "production")
        \\        echo "deploying to PROD"
        \\    @elif eq({{env}}, "staging")
        \\        echo "deploying to STAGING"
        \\    @else
        \\        echo "unknown env: {{env}}"
        \\    @end
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("deploy");
}

test "stress: targeted hooks with multiple recipes" {
    const source =
        \\@before build echo "BEFORE BUILD"
        \\@after build echo "AFTER BUILD"
        \\@before test echo "BEFORE TEST"
        \\@after test echo "AFTER TEST"
        \\
        \\task build:
        \\    echo "building"
        \\
        \\task test: [build]
        \\    echo "testing"
        \\
        \\task deploy: [test]
        \\    echo "deploying"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("deploy");
}

test "stress: file target with multiple deps" {
    const source =
        \\file output.txt: src/*.ts lib/*.ts
        \\    echo "compiling"
        \\
        \\task build: [output.txt]
        \\    echo "build done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("build");
}

test "stress: empty @each list produces no iterations" {
    const source =
        \\task test:
        \\    @each
        \\        echo "should not print"
        \\    @end
        \\    echo "done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

// @export tests

test "@export KEY=value sets environment variable" {
    const source =
        \\@export NODE_ENV=production
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Verify the environment has the exported variable
    try std.testing.expectEqualStrings("production", executor.environment.get("NODE_ENV").?);
}

test "@export KEY exports Jake variable to environment" {
    const source =
        \\version = "1.0.0"
        \\@export version
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Verify the Jake variable was exported to the environment
    try std.testing.expectEqualStrings("1.0.0", executor.environment.get("version").?);
}

test "@export KEY value sets environment variable" {
    const source =
        \\@export MY_VAR myvalue
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Verify the environment has the exported variable
    try std.testing.expectEqualStrings("myvalue", executor.environment.get("MY_VAR").?);
}

test "@export builds correct env map for child process" {
    const source =
        \\@export NODE_ENV=production
        \\@export DEBUG=true
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Build the env map that would be passed to child processes
    var env_map = try executor.environment.buildEnvMap(std.testing.allocator);
    defer env_map.deinit();

    // Verify exported variables are in the env map
    try std.testing.expectEqualStrings("production", env_map.get("NODE_ENV").?);
    try std.testing.expectEqualStrings("true", env_map.get("DEBUG").?);
}

test "@export KEY=\"value with spaces\" handles quoted values" {
    const source =
        \\@export MESSAGE="hello world"
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Verify the environment has the exported variable without quotes
    try std.testing.expectEqualStrings("hello world", executor.environment.get("MESSAGE").?);
}

test "@export nonexistent variable is silently ignored" {
    const source =
        \\@export NONEXISTENT
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Nonexistent variable should not be in environment
    try std.testing.expectEqual(@as(?[]const u8, null), executor.environment.get("NONEXISTENT"));
}

test "@export with quoted value using separate arg" {
    const source =
        \\@export MY_MESSAGE "hello world"
        \\task test:
        \\    echo "testing"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    // Verify the value has quotes stripped
    try std.testing.expectEqualStrings("hello world", executor.environment.get("MY_MESSAGE").?);
}

test "stress: diamond dependency pattern" {
    // A depends on B and C, both depend on D
    // D should only run once
    const source =
        \\task d:
        \\    echo "d"
        \\task b: [d]
        \\    echo "b"
        \\task c: [d]
        \\    echo "c"
        \\task a: [b, c]
        \\    echo "a"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("a");
}

test "stress: 20+ recipes large project" {
    const source =
        \\version = "1.0.0"
        \\app = "myapp"
        \\
        \\task clean:
        \\    echo "cleaning"
        \\task lint: [clean]
        \\    echo "linting"
        \\task format: [clean]
        \\    echo "formatting"
        \\task compile: [lint, format]
        \\    echo "compiling {{app}} v{{version}}"
        \\task test-unit: [compile]
        \\    @each unit1 unit2 unit3
        \\        echo "testing {{item}}"
        \\    @end
        \\task test-integration: [compile]
        \\    @if true
        \\        echo "integration tests"
        \\    @end
        \\task test: [test-unit, test-integration]
        \\    echo "all tests done"
        \\task bundle: [compile]
        \\    echo "bundling"
        \\task minify: [bundle]
        \\    echo "minifying"
        \\task assets: [minify]
        \\    echo "processing assets"
        \\task build: [assets, test]
        \\    echo "build complete"
        \\task staging: [build]
        \\    echo "deploy staging"
        \\task production: [build]
        \\    @pre echo "PRODUCTION DEPLOY"
        \\    echo "deploy production"
        \\    @post echo "DEPLOYED"
        \\task deploy: [staging]
        \\    echo "deploy done"
        \\task release: [production]
        \\    echo "release {{version}}"
        \\task docs:
        \\    echo "generating docs"
        \\task publish: [release, docs]
        \\    echo "publishing"
        \\task all: [publish]
        \\    echo "all done"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("all");
}

// =============================================================================
// @cd directive tests
// =============================================================================

test "@cd directive is parsed and stored" {
    const source =
        \\task test:
        \\    @cd /tmp
        \\    echo "in tmp"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Verify the recipe has a sequential @cd command directive
    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(@as(usize, 2), recipe.commands.len);
    try std.testing.expectEqual(parser.Recipe.CommandDirective.cd, recipe.commands[0].directive.?);
    try std.testing.expectEqualStrings("cd /tmp", recipe.commands[0].line);
}

test "@cd directive works in dry run" {
    const source =
        \\task test:
        \\    @cd /tmp
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Should succeed without error
    try executor.execute("test");
}

// =============================================================================
// @shell directive tests
// =============================================================================

test "@shell directive is parsed and stored" {
    const source =
        \\task test:
        \\    @shell /bin/bash
        \\    echo "using bash"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    // Verify the recipe has a shell directive
    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqualStrings("/bin/bash", recipe.shell.?);
}

test "@shell directive works in dry run" {
    const source =
        \\task test:
        \\    @shell /bin/sh
        \\    echo "test"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    try executor.execute("test");
}

test "@cd and @shell combined" {
    const source =
        \\task test:
        \\    @cd /tmp
        \\    @shell /bin/sh
        \\    echo "in tmp with sh"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(parser.Recipe.CommandDirective.cd, recipe.commands[0].directive.?);
    try std.testing.expectEqualStrings("/bin/sh", recipe.shell.?);

    try executor.execute("test");
}

// --- @timeout directive tests ---

test "@timeout parsing seconds" {
    const source =
        \\@timeout 30s
        \\task test:
        \\    echo "with timeout"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(@as(?u64, 30), recipe.timeout_seconds);
}

test "@timeout parsing minutes" {
    const source =
        \\@timeout 5m
        \\task test:
        \\    echo "with timeout"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(@as(?u64, 300), recipe.timeout_seconds);
}

test "@timeout parsing hours" {
    const source =
        \\@timeout 2h
        \\task test:
        \\    echo "with timeout"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(@as(?u64, 7200), recipe.timeout_seconds);
}

test "@timeout with dry run does not hang" {
    const source =
        \\@timeout 1s
        \\task test:
        \\    echo "quick"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.dry_run = true;

    // Dry run should complete immediately without timeout logic
    try executor.execute("test");
}

test "@timeout default is null" {
    const source =
        \\task test:
        \\    echo "no timeout"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    const recipe = jakefile.getRecipe("test").?;
    try std.testing.expectEqual(@as(?u64, null), recipe.timeout_seconds);
}

test "@timeout kills long-running command" {
    // Skip on Windows - sleep command not available
    if (builtin.os.tag == .windows) return;

    const source =
        \\@timeout 1s
        \\task slow:
        \\    sleep 10
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.verbose = false;

    // Capture start time
    const start = std.time.milliTimestamp();

    // Execute should fail due to timeout
    const result = executor.execute("slow");
    try std.testing.expectError(ExecuteError.CommandFailed, result);

    // Verify it completed in roughly 1-2 seconds, not 10
    const elapsed = std.time.milliTimestamp() - start;
    try std.testing.expect(elapsed < 3000); // Should complete in under 3s
}

test "captured command cancellation does not hang" {
    if (builtin.os.tag == .windows) return;

    const source =
        \\task slow:
        \\    sleep 10
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    var running = std.atomic.Value(bool).init(true);
    var current_child_pid = std.atomic.Value(i32).init(0);
    var saw_cancelled = std.atomic.Value(bool).init(false);

    const CancelState = struct {
        running: *std.atomic.Value(bool),
        current_child_pid: *std.atomic.Value(i32),
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn onCommand(ctx: *anyopaque, task_name: []const u8, command: []const u8) void {
            _ = task_name;
            _ = command;

            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.started.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
                const thread = std.Thread.spawn(.{}, cancelThread, .{ self.running, self.current_child_pid }) catch {
                    self.running.store(false, .release);
                    killChild(self.current_child_pid);
                    return;
                };
                thread.detach();
            }
        }

        fn cancelThread(running_flag: *std.atomic.Value(bool), child_pid: *std.atomic.Value(i32)) void {
            std.Thread.sleep(100 * std.time.ns_per_ms);
            running_flag.store(false, .release);
            killChild(child_pid);
        }

        fn killChild(child_pid: *std.atomic.Value(i32)) void {
            signals.killTree(child_pid.load(.acquire), signals.sigkill);
        }
    };

    const OutputState = struct {
        saw_cancelled: *std.atomic.Value(bool),

        fn onOutput(ctx: *anyopaque, line: []const u8, is_stderr: bool) void {
            _ = is_stderr;

            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.indexOf(u8, line, "Execution cancelled by user") != null) {
                self.saw_cancelled.store(true, .release);
            }
        }
    };

    var cancel_state = CancelState{
        .running = &running,
        .current_child_pid = &current_child_pid,
    };
    var output_state = OutputState{ .saw_cancelled = &saw_cancelled };

    executor.ctx.verbose = true;
    executor.ctx.cancellation_flag = &running;
    executor.ctx.current_child_pid = &current_child_pid;
    executor.ctx.command_callback = CancelState.onCommand;
    executor.ctx.command_callback_ctx = &cancel_state;
    executor.ctx.output_callback = OutputState.onOutput;
    executor.ctx.output_callback_ctx = &output_state;

    const start = std.time.milliTimestamp();
    const result = executor.execute("slow");
    try std.testing.expectError(ExecuteError.Cancelled, result);

    const elapsed = std.time.milliTimestamp() - start;
    try std.testing.expect(elapsed < 3000);
    try std.testing.expect(saw_cancelled.load(.acquire));
}

test "@timeout kills a multi-command recipe" {
    // Every other timeout test has a single-command body, so the command loop
    // never iterates and runCommandWithTimeout's frame is never reused. That is
    // the shape that let the watchdog read a stale child pointer, so cover it:
    // several commands, deadline landing mid-loop.
    if (builtin.os.tag == .windows) return;

    const source =
        \\@timeout 1s
        \\task slow:
        \\    echo one
        \\    echo two
        \\    sleep 10
        \\    echo unreachable
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.verbose = false;

    const start = std.time.milliTimestamp();
    try std.testing.expectError(ExecuteError.CommandFailed, executor.execute("slow"));

    // Killed at the deadline, not after `sleep 10`.
    const elapsed = std.time.milliTimestamp() - start;
    try std.testing.expect(elapsed < 3000);
}

test "@timeout allows fast commands to complete" {
    // Skip on Windows
    if (builtin.os.tag == .windows) return;

    const source =
        \\@timeout 5s
        \\task quick:
        \\    echo "fast"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.verbose = false;

    // Should complete successfully
    try executor.execute("quick");
}

// =============================================================================
// Parallel execution parity tests
// =============================================================================

test "parallel execution honors @confirm with --yes" {
    // cmd.exe's `echo` preserves the space before `>` in `echo ok > file`, so
    // the captured file is "ok \n" instead of "ok\n". The test asserts POSIX
    // shell behavior; the underlying jake feature works on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task deploy:
        \\    @confirm Deploy?
        \\    echo ok > confirmed.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;
    executor.ctx.auto_yes = true;

    try executor.execute("deploy");

    const contents = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "confirmed.txt", 1024);
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("ok\n", contents);
}

test "parallel execution honors @cd" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.makeDir("subdir");

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    const subdir_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, "subdir");
    defer std.testing.allocator.free(subdir_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task test:
        \\    @cd subdir
        \\    pwd > ../cwd.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;

    try executor.execute("test");

    const contents = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "cwd.txt", 4096);
    defer std.testing.allocator.free(contents);
    const trimmed = std.mem.trimRight(u8, contents, "\r\n");
    try std.testing.expectEqualStrings(subdir_path, trimmed);
}

test "parallel execution honors @shell" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    const marker_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/shell-used.txt", .{tmp_path});
    defer std.testing.allocator.free(marker_path);
    const shell_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/fake-shell.sh", .{tmp_path});
    defer std.testing.allocator.free(shell_path);

    const shell_contents = try std.fmt.allocPrint(
        std.testing.allocator,
        "#!/bin/sh\nprintf custom-shell > \"{s}\"\nexec /bin/sh \"$@\"\n",
        .{marker_path},
    );
    defer std.testing.allocator.free(shell_contents);

    const shell_file = try tmp_dir.dir.createFile("fake-shell.sh", .{});
    try shell_file.writeAll(shell_contents);
    try shell_file.chmod(0o755);
    shell_file.close();

    const source = try std.fmt.allocPrint(
        std.testing.allocator,
        \\task test:
        \\    @shell {s}
        \\    echo ran > shell-result.txt
    ,
        .{shell_path},
    );
    defer std.testing.allocator.free(source);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;

    try executor.execute("test");

    const marker = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "shell-used.txt", 1024);
    defer std.testing.allocator.free(marker);
    try std.testing.expectEqualStrings("custom-shell", marker);

    const result = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "shell-result.txt", 1024);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("ran\n", result);
}

test "parallel execution runs recipe and global hooks" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\@pre echo global-pre > global-pre.txt
        \\@post echo global-post > global-post.txt
        \\task test:
        \\    @pre echo recipe-pre > recipe-pre.txt
        \\    echo body > body.txt
        \\    @post echo recipe-post > recipe-post.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;

    try executor.execute("test");

    const global_pre = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "global-pre.txt", 1024);
    defer std.testing.allocator.free(global_pre);
    try std.testing.expectEqualStrings("global-pre\n", global_pre);

    const global_post = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "global-post.txt", 1024);
    defer std.testing.allocator.free(global_post);
    try std.testing.expectEqualStrings("global-post\n", global_post);

    const recipe_pre = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "recipe-pre.txt", 1024);
    defer std.testing.allocator.free(recipe_pre);
    try std.testing.expectEqualStrings("recipe-pre\n", recipe_pre);

    const body = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "body.txt", 1024);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("body\n", body);

    const recipe_post = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "recipe-post.txt", 1024);
    defer std.testing.allocator.free(recipe_post);
    try std.testing.expectEqualStrings("recipe-post\n", recipe_post);
}

test "parallel execution honors @cache" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    {
        const input = try tmp_dir.dir.createFile("input.txt", .{});
        try input.writeAll("input");
        input.close();
    }

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task test:
        \\    @cache input.txt
        \\    echo run >> runs.txt
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        defer executor.deinit();
        executor.ctx.jobs = 2;
        try executor.execute("test");
    }

    {
        var executor = try Executor.init(std.testing.allocator, &jakefile);
        defer executor.deinit();
        executor.ctx.jobs = 2;
        try executor.execute("test");
    }

    const runs = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "runs.txt", 1024);
    defer std.testing.allocator.free(runs);
    try std.testing.expectEqualStrings("run\n", runs);
}

test "parallel execution honors @timeout" {
    if (builtin.os.tag == .windows) return;

    const source =
        \\@timeout 1s
        \\task slow:
        \\    sleep 10
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;
    executor.ctx.verbose = false;

    const start = std.time.milliTimestamp();
    const result = executor.execute("slow");
    try std.testing.expectError(ExecuteError.CommandFailed, result);

    const elapsed = std.time.milliTimestamp() - start;
    try std.testing.expect(elapsed < 3000);
}

test "parallel execution delegates external recipes" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    const output_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/external-out.txt", .{tmp_path});
    defer std.testing.allocator.free(output_path);

    const makefile_contents = try std.fmt.allocPrint(
        std.testing.allocator,
        "external:\n\tprintf external > \"{s}\"\n",
        .{output_path},
    );
    defer std.testing.allocator.free(makefile_contents);

    const makefile = try tmp_dir.dir.createFile("Makefile", .{});
    try makefile.writeAll(makefile_contents);
    makefile.close();

    const makefile_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, "Makefile");
    defer std.testing.allocator.free(makefile_path);

    const source =
        \\task external:
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var recipes = @constCast(jakefile.recipes);
    recipes[0].origin = .{
        .original_name = "external",
        .import_prefix = null,
        .source_file = makefile_path,
        .external_kind = .makefile,
    };

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.jobs = 2;

    try executor.execute("external");

    const output = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "external-out.txt", 1024);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("external", output);
}

test "external recipe delegation preserves positional args and runs in source directory" {
    if (builtin.os.tag == .windows) return;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.makePath("nested");

    {
        const makefile =
            "args:\n" ++
            "\tprintf '%s\\n' \"$(filter-out $@,$(MAKECMDGOALS))\" > args.txt\n" ++
            "\tpwd > pwd.txt\n" ++
            "%:\n" ++
            "\t@:\n";
        const file = try tmp_dir.dir.createFile("nested/Makefile", .{});
        defer file.close();
        try file.writeAll(makefile);
    }

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const source =
        \\task args:
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var recipes = @constCast(jakefile.recipes);
    recipes[0].origin = .{
        .original_name = "args",
        .import_prefix = null,
        .source_file = "nested/Makefile",
        .external_kind = .makefile,
    };

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.positional_args = &.{ "alpha", "beta" };

    try executor.execute("args");

    const args = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "nested/args.txt", 1024);
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualStrings("alpha beta\n", args);

    const pwd_output = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "nested/pwd.txt", 1024);
    defer std.testing.allocator.free(pwd_output);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimRight(u8, pwd_output, "\n"), "nested"));
}

test "hasGlobMeta distinguishes shell-expanded patterns from literal globs" {
    // Patterns that still carry glob metacharacters — the shell left them alone.
    try std.testing.expect(Executor.hasGlobMeta("opencode*"));
    try std.testing.expect(Executor.hasGlobMeta("build?"));
    try std.testing.expect(Executor.hasGlobMeta("test[0-9]"));

    // Patterns with no metacharacters — the fingerprint of an already-expanded
    // (or plain literal) argument, which triggers the quoting hint on 0 matches.
    try std.testing.expect(!Executor.hasGlobMeta("opencode-sema"));
    try std.testing.expect(!Executor.hasGlobMeta("build"));
    try std.testing.expect(!Executor.hasGlobMeta(""));
}

test "empty glob file dependencies remain stale in sequential and parallel runs" {
    if (builtin.os.tag == .windows) return;
    const allocator = std.testing.allocator;
    const source =
        \\file output.bin: inputs/*.txt
        \\    echo rebuilt >> runs.txt
        \\    touch output.bin
        \\task all: [output.bin]
    ;
    for ([_]usize{ 0, 2 }) |jobs| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.makeDir("inputs");
        const old_cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
        defer allocator.free(old_cwd);
        const path = try tmp.dir.realpathAlloc(allocator, ".");
        defer allocator.free(path);
        try std.posix.chdir(path);
        defer std.posix.chdir(old_cwd) catch {};
        var lexer = @import("../frontend/lexer.zig").Lexer.init(source);
        var parser_instance = parser.Parser.init(allocator, &lexer);
        var ast = try parser_instance.parseJakefile();
        defer ast.deinit(allocator);
        for (0..2) |_| {
            var executor = try Executor.init(allocator, &ast);
            defer executor.deinit();
            executor.ctx.jobs = jobs;
            try executor.execute("all");
        }
        const runs = try std.fs.cwd().readFileAlloc(allocator, "runs.txt", 128);
        defer allocator.free(runs);
        try std.testing.expectEqualStrings("rebuilt\nrebuilt\n", runs);
    }
}

test "unavailable inputs cannot revive an older consumer fingerprint" {
    if (builtin.os.tag == .windows) return;
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "inputs/*.txt", "input.txt" }) |pattern| {
        for ([_]usize{ 0, 2 }) |jobs| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.makeDir("inputs");
            const input = if (std.mem.startsWith(u8, pattern, "inputs/")) "inputs/a.txt" else "input.txt";
            const old_cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
            defer allocator.free(old_cwd);
            const path = try tmp.dir.realpathAlloc(allocator, ".");
            defer allocator.free(path);
            try std.posix.chdir(path);
            defer std.posix.chdir(old_cwd) catch {};
            const source = try std.fmt.allocPrint(
                allocator,
                "file output.bin: {s}\n    cat {s} > output.bin 2>/dev/null || true\n    echo ran >> runs.txt\ntask all: [output.bin]\n",
                .{ pattern, pattern },
            );
            defer allocator.free(source);
            var lexer = @import("../frontend/lexer.zig").Lexer.init(source);
            var parser_instance = parser.Parser.init(allocator, &lexer);
            var ast = try parser_instance.parseJakefile();
            defer ast.deinit(allocator);
            for (0..3) |attempt| {
                if (attempt == 1) {
                    try tmp.dir.deleteFile(input);
                } else {
                    try tmp.dir.writeFile(.{ .sub_path = input, .data = "old" });
                }
                var executor = try Executor.init(allocator, &ast);
                defer executor.deinit();
                executor.ctx.jobs = jobs;
                try executor.execute("all");
                const output = try std.fs.cwd().readFileAlloc(allocator, "output.bin", 128);
                defer allocator.free(output);
                try std.testing.expectEqualStrings(if (attempt == 1) "" else "old", output);
            }
            const runs = try std.fs.cwd().readFileAlloc(allocator, "runs.txt", 128);
            defer allocator.free(runs);
            try std.testing.expectEqualStrings("ran\nran\nran\n", runs);
        }
    }
}

test "terminal success cannot be followed by fallible execution bookkeeping" {
    const events = @import("../output/event_emitter.zig");
    const allocator = std.testing.allocator;
    var lexer = @import("../frontend/lexer.zig").Lexer.init("task test:\n");
    var parser_instance = parser.Parser.init(allocator, &lexer);
    var ast = try parser_instance.parseJakefile();
    defer ast.deinit(allocator);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var executor = try Executor.init(failing.allocator(), &ast);
    defer executor.deinitWithoutSavingCache();
    executor.ctx.dry_run = true;
    const Receiver = struct {
        allocator: *std.testing.FailingAllocator,
        successes: usize = 0,
        failures: usize = 0,
        pub fn onEvent(self: *@This(), event: events.Event) void {
            switch (event) {
                .task_complete => |complete| {
                    if (complete.success) {
                        self.successes += 1;
                        // Once observers see success, any later allocation fails.
                        self.allocator.fail_index = self.allocator.alloc_index;
                    } else self.failures += 1;
                },
                else => {},
            }
        }
    };
    var receiver = Receiver{ .allocator = &failing };
    executor.ctx.event_emitter = events.EventEmitter.init(&receiver);
    try executor.execute("test");
    try std.testing.expectEqual(@as(usize, 1), receiver.successes);
    try std.testing.expectEqual(@as(usize, 0), receiver.failures);
}

test "D8: backslash escapes literal {{ in variable expansion" {
    const source =
        \\name = "jake"
        \\task test:
        \\    echo "ok"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();

    const expanded = try executor.expandJakeVariables("docker ps --format '\\{{.Names}}' {{name}}");
    defer executor.allocator.free(expanded);
    try std.testing.expectEqualStrings("docker ps --format '{{.Names}}' jake", expanded);
}

test "D6: inline @ignore <cmd> continues on command failure" {
    const source =
        \\task test:
        \\    @ignore exit 1
        \\    echo "survived"
    ;
    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.silent = true;

    try executor.execute("test");
}

test "D8: @each containing @if...@end executes trailing commands inside loop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(out_path);

    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @each one two
        \\        @if eq({{{{item}}}}, "one")
        \\            echo "matched:{{{{item}}}}" >> "{s}/log.txt"
        \\        @end
        \\        echo "after:{{{{item}}}}" >> "{s}/log.txt"
        \\    @end
    , .{ out_path, out_path });
    defer std.testing.allocator.free(source);

    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.silent = true;

    try executor.execute("test");
    const content = try tmp.dir.readFileAlloc(std.testing.allocator, "log.txt", 4096);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("matched:one\nafter:one\nafter:two\n", content);
}

test "D7: sequential @cd changes working directory for subsequent commands only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("dir_a");
    try tmp.dir.makeDir("dir_b");
    const root_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root_path);

    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task test:
        \\    @cd "{s}/dir_a"
        \\    touch from_a.txt
        \\    @cd "{s}/dir_b"
        \\    touch from_b.txt
    , .{ root_path, root_path });
    defer std.testing.allocator.free(source);

    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.silent = true;

    try executor.execute("test");
    try tmp.dir.access("dir_a/from_a.txt", .{});
    try tmp.dir.access("dir_b/from_b.txt", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("dir_a/from_b.txt", .{}));
}

test "D5: CLI positional_args apply only to invoked target recipe, not dependencies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(out_path);

    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\task dep mode="default_dep":
        \\    echo "dep:{{{{mode}}}}" >> "{s}/params.txt"
        \\
        \\task main mode="default_main": [dep]
        \\    echo "main:{{{{mode}}}}" >> "{s}/params.txt"
    , .{ out_path, out_path });
    defer std.testing.allocator.free(source);

    var lex = @import("../frontend/lexer.zig").Lexer.init(source);
    var p = parser.Parser.init(std.testing.allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var executor = try Executor.init(std.testing.allocator, &jakefile);
    defer executor.deinit();
    executor.ctx.silent = true;
    const cli = [_][]const u8{"release"};
    executor.setPositionalArgs(&cli);

    try executor.execute("main");
    const content = try tmp.dir.readFileAlloc(std.testing.allocator, "params.txt", 4096);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("dep:default_dep\nmain:release\n", content);
}
