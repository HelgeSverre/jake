//! @import directive resolution with namespacing.
//!
//! Features:
// - @import "path/to/file.jake" - import all recipes
// - @import "file.jake" as prefix - import with namespace prefix
// - Circular import detection
// - Relative path resolution

const std = @import("std");
const parser_mod = @import("parser.zig");
const lexer_mod = @import("lexer.zig");
const hooks_mod = @import("../runtime/hooks.zig");

const Jakefile = parser_mod.Jakefile;
const ImportDirective = parser_mod.ImportDirective;
const Recipe = parser_mod.Recipe;
const Variable = parser_mod.Variable;
const Directive = parser_mod.Directive;
const NeedsRequirement = parser_mod.NeedsRequirement;
const RecipeOrigin = parser_mod.RecipeOrigin;
const Parser = parser_mod.Parser;
const Lexer = lexer_mod.Lexer;
const Hook = hooks_mod.Hook;

pub const ImportError = error{
    CircularImport,
    FileNotFound,
    AccessDenied,
    ParseError,
    OutOfMemory,
    InvalidPath,
    Unexpected,
};

/// Path (as written in the `@import` directive) of the import that most
/// recently failed. `ImportError` values carry no payload, so we stash the
/// offending path here for the loader's error message. Single-threaded CLI, so
/// a module-level buffer is fine; `resolveImports` clears it at the start of
/// each run and the deepest failing import writes last.
var failed_import_buf: [std.fs.max_path_bytes]u8 = undefined;
var failed_import_len: usize = 0;

fn recordFailedImport(path: []const u8) void {
    const n = @min(path.len, failed_import_buf.len);
    @memcpy(failed_import_buf[0..n], path[0..n]);
    failed_import_len = n;
}

/// The import path that caused the most recent resolve failure, or null.
pub fn lastFailedImport() ?[]const u8 {
    if (failed_import_len == 0) return null;
    return failed_import_buf[0..failed_import_len];
}

/// Allocations that persist after import resolution.
/// The caller must call deinit() when the Jakefile is no longer needed.
pub const ImportAllocations = struct {
    sources: []const []const u8,
    names: []const []const u8,
    imported_files: []const []const u8 = &.{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ImportAllocations) void {
        for (self.sources) |source| {
            self.allocator.free(source);
        }
        self.allocator.free(self.sources);
        for (self.names) |name| {
            self.allocator.free(name);
        }
        self.allocator.free(self.names);
        for (self.imported_files) |path| {
            self.allocator.free(path);
        }
        if (self.imported_files.len > 0) {
            self.allocator.free(self.imported_files);
        }
    }
};

/// Resolves and processes imports for Jakefiles
pub const ImportResolver = struct {
    allocator: std.mem.Allocator,
    /// Stack of file paths currently being processed (for cycle detection)
    import_stack: std.StringHashMapUnmanaged(void),
    /// Cache of imports already merged into an equivalent namespace/rooted scope.
    resolved_cache: std.StringHashMapUnmanaged(void),
    /// Imported source files whose global hooks have already been merged.
    /// Recipes can be replayed under a different namespace, but global hooks
    /// apply project-wide and must only be installed once.
    hook_cache: std.StringHashMapUnmanaged(void),
    /// Sources that have been loaded (kept alive for slices in Jakefile)
    loaded_sources: std.ArrayListUnmanaged([]const u8),
    /// Prefixed names that have been allocated (need to outlive resolver)
    allocated_names: std.ArrayListUnmanaged([]const u8),
    /// Canonical paths of all resolved imported files (used by watch mode without re-parsing)
    visited_files: std.ArrayListUnmanaged([]const u8),
    /// Old slices that were replaced during merging (to be freed)
    replaced_slices: struct {
        variables: std.ArrayListUnmanaged([]const Variable),
        recipes: std.ArrayListUnmanaged([]const Recipe),
        directives: std.ArrayListUnmanaged([]const Directive),
        pre_hooks: std.ArrayListUnmanaged([]const Hook),
        post_hooks: std.ArrayListUnmanaged([]const Hook),
        on_error_hooks: std.ArrayListUnmanaged([]const Hook),
        dependencies: std.ArrayListUnmanaged([]const []const u8),
        aliases: std.ArrayListUnmanaged([]const []const u8),
        needs: std.ArrayListUnmanaged([]const NeedsRequirement),
        imports: std.ArrayListUnmanaged([]const ImportDirective),
        comments: std.ArrayListUnmanaged([]const parser_mod.CommentNode),
    },

    pub fn init(allocator: std.mem.Allocator) ImportResolver {
        return .{
            .allocator = allocator,
            .import_stack = .{},
            .resolved_cache = .{},
            .hook_cache = .{},
            .loaded_sources = .{},
            .allocated_names = .{},
            .visited_files = .{},
            .replaced_slices = .{
                .variables = .{},
                .recipes = .{},
                .directives = .{},
                .pre_hooks = .{},
                .post_hooks = .{},
                .on_error_hooks = .{},
                .dependencies = .{},
                .aliases = .{},
                .needs = .{},
                .imports = .{},
                .comments = .{},
            },
        };
    }

    pub fn deinit(self: *ImportResolver) void {
        // Free import_stack keys (duplicated path strings)
        var stack_it = self.import_stack.keyIterator();
        while (stack_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.import_stack.deinit(self.allocator);

        // Free resolved_cache keys (duplicated path strings)
        var cache_it = self.resolved_cache.keyIterator();
        while (cache_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.resolved_cache.deinit(self.allocator);

        var hook_it = self.hook_cache.keyIterator();
        while (hook_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.hook_cache.deinit(self.allocator);

        // Free all replaced slices that were orphaned during merging
        for (self.replaced_slices.variables.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.variables.deinit(self.allocator);

        // Only free the outer slices, not the inner content of recipes.
        // The inner content (dependencies, commands, etc.) is shallow-copied
        // to the new merged slices and still in use.
        for (self.replaced_slices.recipes.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.recipes.deinit(self.allocator);

        // Same for directives - only free the outer slice
        for (self.replaced_slices.directives.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.directives.deinit(self.allocator);

        for (self.replaced_slices.pre_hooks.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.pre_hooks.deinit(self.allocator);

        for (self.replaced_slices.post_hooks.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.post_hooks.deinit(self.allocator);

        for (self.replaced_slices.on_error_hooks.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.on_error_hooks.deinit(self.allocator);

        for (self.replaced_slices.dependencies.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.dependencies.deinit(self.allocator);

        for (self.replaced_slices.aliases.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.aliases.deinit(self.allocator);

        for (self.replaced_slices.needs.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.needs.deinit(self.allocator);

        for (self.replaced_slices.imports.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.imports.deinit(self.allocator);

        // Free comments slices from imported Jakefiles
        for (self.replaced_slices.comments.items) |slice| {
            self.allocator.free(slice);
        }
        self.replaced_slices.comments.deinit(self.allocator);

        // Free loaded_sources and allocated_names if they weren't extracted.
        // After extractPersistentAllocations(), these arrays will be empty.
        // On error paths, they may still contain data that needs to be freed.
        for (self.loaded_sources.items) |source| {
            self.allocator.free(source);
        }
        self.loaded_sources.deinit(self.allocator);

        for (self.allocated_names.items) |name| {
            self.allocator.free(name);
        }
        self.allocated_names.deinit(self.allocator);

        for (self.visited_files.items) |path| {
            self.allocator.free(path);
        }
        self.visited_files.deinit(self.allocator);
    }

    /// Extract allocations that must persist after the resolver is deinitialized.
    /// The caller is responsible for freeing these when the Jakefile is no longer needed.
    /// Returns OutOfMemory if allocation fails (caller should not call deinit in this case
    /// as the resolver still owns the allocations).
    pub fn extractPersistentAllocations(self: *ImportResolver) ImportError!ImportAllocations {
        const sources = self.loaded_sources.toOwnedSlice(self.allocator) catch return ImportError.OutOfMemory;
        const names = self.allocated_names.toOwnedSlice(self.allocator) catch {
            // Put sources back so deinit can clean them up
            self.loaded_sources = std.ArrayListUnmanaged([]const u8).fromOwnedSlice(sources);
            return ImportError.OutOfMemory;
        };
        const imported_files = self.visited_files.toOwnedSlice(self.allocator) catch {
            self.loaded_sources = std.ArrayListUnmanaged([]const u8).fromOwnedSlice(sources);
            self.allocated_names = std.ArrayListUnmanaged([]const u8).fromOwnedSlice(names);
            return ImportError.OutOfMemory;
        };
        return ImportAllocations{
            .sources = sources,
            .names = names,
            .imported_files = imported_files,
            .allocator = self.allocator,
        };
    }

    fn recordVisitedFile(self: *ImportResolver, resolved_path: []const u8) ImportError!void {
        for (self.visited_files.items) |existing| {
            if (std.mem.eql(u8, existing, resolved_path)) return;
        }
        const duped = self.allocator.dupe(u8, resolved_path) catch return ImportError.OutOfMemory;
        self.visited_files.append(self.allocator, duped) catch {
            self.allocator.free(duped);
            return ImportError.OutOfMemory;
        };
    }

    /// Resolve all imports for a Jakefile, merging imported content into it.
    /// The base_path is the directory containing the Jakefile being processed.
    pub fn resolveImports(
        self: *ImportResolver,
        jakefile: *Jakefile,
        base_path: []const u8,
    ) ImportError!void {
        try self.resolveImportsInScope(jakefile, base_path, .{});
    }

    const ImportScope = struct {
        namespace: []const u8 = "",
        rooted: bool = false,
    };

    fn resolveImportsInScope(
        self: *ImportResolver,
        jakefile: *Jakefile,
        base_path: []const u8,
        scope: ImportScope,
    ) ImportError!void {
        // Process each import directive
        for (jakefile.imports) |import_directive| {
            try self.processImport(jakefile, import_directive, base_path, scope);
        }
    }

    /// Process a single import directive
    fn processImport(
        self: *ImportResolver,
        target: *Jakefile,
        import_directive: ImportDirective,
        base_path: []const u8,
        parent_scope: ImportScope,
    ) ImportError!void {
        // Resolve the import path relative to base_path
        const resolved_path = self.resolvePath(import_directive.path, base_path) catch |err| {
            recordFailedImport(import_directive.path);
            return err;
        };
        defer self.allocator.free(resolved_path);

        // Check for circular imports
        if (self.import_stack.contains(resolved_path)) {
            recordFailedImport(import_directive.path);
            return ImportError.CircularImport;
        }

        // Mark as in-progress
        const stack_key = try self.allocator.dupe(u8, resolved_path);
        self.import_stack.put(self.allocator, stack_key, {}) catch {
            self.allocator.free(stack_key);
            return ImportError.OutOfMemory;
        };
        var stack_active = true;
        errdefer if (stack_active) {
            if (self.import_stack.fetchRemove(resolved_path)) |entry| {
                self.allocator.free(entry.key);
            }
        };

        // Load and parse the imported file
        const prev_sources_len = self.loaded_sources.items.len;
        var imported = self.loadAndParse(resolved_path) catch |err| {
            recordFailedImport(import_directive.path);
            return err;
        };
        var imported_active = true;
        errdefer if (imported_active) imported.deinit(self.allocator);

        const namespace = if (import_directive.prefix) |prefix| blk: {
            if (parent_scope.namespace.len == 0) {
                break :blk self.allocator.dupe(u8, prefix) catch return ImportError.OutOfMemory;
            }
            break :blk std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ parent_scope.namespace, prefix }) catch return ImportError.OutOfMemory;
        } else parent_scope.namespace;
        defer if (import_directive.prefix != null) self.allocator.free(namespace);

        const scope = ImportScope{
            .namespace = namespace,
            .rooted = parent_scope.rooted or import_directive.rooted or imported.rooted,
        };
        const cache_key = try self.makeCacheKey(resolved_path, scope);
        var cache_key_owned = true;
        defer if (cache_key_owned) self.allocator.free(cache_key);

        // Identical imports into one effective target scope are idempotent.
        // A different namespace or rooted context changes the merged AST and
        // must be replayed, even when the source file is the same.
        if (self.resolved_cache.contains(cache_key)) {
            imported.deinit(self.allocator);
            imported_active = false;
            // Release the unused source buffer that loadAndParse just appended.
            if (self.loaded_sources.items.len == prev_sources_len + 1) {
                if (self.loaded_sources.pop()) |unused_source| {
                    self.allocator.free(unused_source);
                }
            }
            if (self.import_stack.fetchRemove(resolved_path)) |entry| {
                self.allocator.free(entry.key);
            }
            stack_active = false;
            return;
        }

        try self.recordVisitedFile(resolved_path);

        // Get the directory of the imported file for resolving its imports
        const import_base = std.fs.path.dirname(resolved_path) orelse ".";

        // Recursively resolve imports in the imported file
        try self.resolveImportsInScope(&imported, import_base, scope);

        // Merge the imported content into target. The module is rooted if EITHER
        // its file declared `@rooted` OR this import directive says `rooted`
        // (monotonic — additive only).
        const merge_global_hooks = !self.hook_cache.contains(resolved_path);
        try self.mergeJakefile(target, imported, import_directive.prefix, resolved_path, import_directive.rooted, merge_global_hooks);
        imported_active = false;

        // Remove from in-progress (free the duplicated key), add to resolved cache
        if (self.import_stack.fetchRemove(resolved_path)) |entry| {
            self.allocator.free(entry.key);
        }
        stack_active = false;
        self.resolved_cache.put(self.allocator, cache_key, {}) catch {
            return ImportError.OutOfMemory;
        };
        cache_key_owned = false;

        if (merge_global_hooks) {
            const hook_key = try self.allocator.dupe(u8, resolved_path);
            self.hook_cache.put(self.allocator, hook_key, {}) catch {
                self.allocator.free(hook_key);
                return ImportError.OutOfMemory;
            };
        }
    }

    fn makeCacheKey(self: *ImportResolver, resolved_path: []const u8, scope: ImportScope) ImportError![]u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "{d}:{s}{d}:{s}{c}",
            .{ resolved_path.len, resolved_path, scope.namespace.len, scope.namespace, @as(u8, if (scope.rooted) '1' else '0') },
        ) catch return ImportError.OutOfMemory;
    }

    /// Resolve a potentially relative path to a canonical absolute path
    fn resolvePath(self: *ImportResolver, path: []const u8, base_path: []const u8) ImportError![]const u8 {
        const joined = if (std.fs.path.isAbsolute(path))
            self.allocator.dupe(u8, path) catch return ImportError.OutOfMemory
        else
            std.fs.path.join(self.allocator, &[_][]const u8{ base_path, path }) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(joined);

        // Resolve to canonical real path (handles .., symlinks like /tmp -> /private/tmp, etc.)
        const real_path = std.fs.cwd().realpathAlloc(self.allocator, joined) catch |err| {
            return switch (err) {
                error.FileNotFound => ImportError.FileNotFound,
                error.AccessDenied => ImportError.AccessDenied,
                error.OutOfMemory => ImportError.OutOfMemory,
                else => ImportError.InvalidPath,
            };
        };
        self.allocator.free(joined);

        return real_path;
    }

    /// Load a file and parse it as a Jakefile
    fn loadAndParse(self: *ImportResolver, path: []const u8) ImportError!Jakefile {
        // Open and read file
        const file = std.fs.cwd().openFile(path, .{}) catch |err| {
            return switch (err) {
                error.FileNotFound => ImportError.FileNotFound,
                error.AccessDenied => ImportError.AccessDenied,
                else => ImportError.Unexpected,
            };
        };
        defer file.close();

        const source = file.readToEndAlloc(self.allocator, 1024 * 1024) catch return ImportError.OutOfMemory;
        // Keep source alive
        self.loaded_sources.append(self.allocator, source) catch {
            self.allocator.free(source);
            return ImportError.OutOfMemory;
        };

        // Parse
        var lex = Lexer.init(source);
        var p = Parser.init(self.allocator, &lex);
        return p.parseJakefile() catch |err| switch (err) {
            error.OutOfMemory => ImportError.OutOfMemory,
            else => ImportError.ParseError,
        };
    }

    /// Merge an imported Jakefile into the target, optionally with a prefix
    fn mergeJakefile(
        self: *ImportResolver,
        target: *Jakefile,
        imported: Jakefile,
        prefix: ?[]const u8,
        source_file: []const u8,
        force_rooted: bool,
        merge_global_hooks: bool,
    ) ImportError!void {
        // Until commit, both input ASTs still own their slices. On failure
        // discard retirement records, and free only newly built dependency
        // arrays; the caller can then safely deinit the original ASTs.
        const fields = @typeInfo(@TypeOf(self.replaced_slices)).@"struct".fields;
        var lengths: [fields.len]usize = undefined;
        inline for (fields, 0..) |field, i| lengths[i] = @field(self.replaced_slices, field.name).items.len;
        errdefer {
            inline for (fields, 0..) |field, i| @field(self.replaced_slices, field.name).items.len = lengths[i];
        }
        var new_dependency_arrays: std.ArrayListUnmanaged([]const []const u8) = .empty;
        defer new_dependency_arrays.deinit(self.allocator);
        errdefer for (new_dependency_arrays.items) |deps| self.allocator.free(deps);
        var new_needs_arrays: std.ArrayListUnmanaged([]const NeedsRequirement) = .empty;
        defer new_needs_arrays.deinit(self.allocator);
        errdefer for (new_needs_arrays.items) |needs| self.allocator.free(needs);
        const owned_source_file = try self.keepName(try self.allocator.dupe(u8, source_file));

        // Track old slices from target that will be replaced (only if they have content)
        // These will be freed when the resolver is deinitialized
        if (target.variables.len > 0) {
            self.replaced_slices.variables.append(self.allocator, target.variables) catch return ImportError.OutOfMemory;
        }
        if (target.recipes.len > 0) {
            self.replaced_slices.recipes.append(self.allocator, target.recipes) catch return ImportError.OutOfMemory;
        }
        if (target.directives.len > 0) {
            self.replaced_slices.directives.append(self.allocator, target.directives) catch return ImportError.OutOfMemory;
        }
        if (target.global_pre_hooks.len > 0) {
            self.replaced_slices.pre_hooks.append(self.allocator, target.global_pre_hooks) catch return ImportError.OutOfMemory;
        }
        if (target.global_post_hooks.len > 0) {
            self.replaced_slices.post_hooks.append(self.allocator, target.global_post_hooks) catch return ImportError.OutOfMemory;
        }
        if (target.global_on_error_hooks.len > 0) {
            self.replaced_slices.on_error_hooks.append(self.allocator, target.global_on_error_hooks) catch return ImportError.OutOfMemory;
        }

        // Also track the imported jakefile's slices (they'll be orphaned after merge)
        if (imported.variables.len > 0) {
            self.replaced_slices.variables.append(self.allocator, imported.variables) catch return ImportError.OutOfMemory;
        }
        if (imported.recipes.len > 0) {
            self.replaced_slices.recipes.append(self.allocator, imported.recipes) catch return ImportError.OutOfMemory;
        }
        if (imported.directives.len > 0) {
            self.replaced_slices.directives.append(self.allocator, imported.directives) catch return ImportError.OutOfMemory;
        }
        if (imported.global_pre_hooks.len > 0) {
            self.replaced_slices.pre_hooks.append(self.allocator, imported.global_pre_hooks) catch return ImportError.OutOfMemory;
        }
        if (imported.global_post_hooks.len > 0) {
            self.replaced_slices.post_hooks.append(self.allocator, imported.global_post_hooks) catch return ImportError.OutOfMemory;
        }
        if (imported.global_on_error_hooks.len > 0) {
            self.replaced_slices.on_error_hooks.append(self.allocator, imported.global_on_error_hooks) catch return ImportError.OutOfMemory;
        }
        // Track imported file's imports slice (they've already been processed)
        if (imported.imports.len > 0) {
            self.replaced_slices.imports.append(self.allocator, imported.imports) catch return ImportError.OutOfMemory;
        }
        // Track imported file's comments slice (not merged, just needs to be freed)
        if (imported.comments.len > 0) {
            self.replaced_slices.comments.append(self.allocator, imported.comments) catch return ImportError.OutOfMemory;
        }

        // Note: We intentionally do NOT track needs slices in replaced_slices.
        // The needs arrays are shallow-copied when recipes are merged, and
        // jakefile.deinit() will free them via allocator.free(recipe.needs).

        // Merge variables (no prefix on variables)
        const new_vars_len = target.variables.len + imported.variables.len;
        const new_vars = self.allocator.alloc(Variable, new_vars_len) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_vars);
        @memcpy(new_vars[0..target.variables.len], target.variables);
        @memcpy(new_vars[target.variables.len..], imported.variables);

        // Merge recipes (with optional prefix)
        const new_recipes_len = target.recipes.len + imported.recipes.len;
        const new_recipes = self.allocator.alloc(Recipe, new_recipes_len) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_recipes);
        @memcpy(new_recipes[0..target.recipes.len], target.recipes);

        // The module is rooted if its own file declared `@rooted` OR the import
        // directive forced it (`@import "x" rooted`). Either way its recipes
        // resolve relative paths against its own directory. Compute (and persist)
        // that dir once. Recipes coming from a *nested* import already carry
        // their own base_dir; we must preserve theirs rather than overwrite it
        // with this file's dir.
        const rooted_base_dir: ?[]const u8 = if (imported.rooted or force_rooted) blk: {
            const dir = std.fs.path.dirname(source_file) orelse ".";
            // dirname() slices into source_file (a resolved path that is freed
            // after this import finishes); dupe it into a persistent allocation.
            const owned = self.allocator.dupe(u8, dir) catch return ImportError.OutOfMemory;
            self.allocated_names.append(self.allocator, owned) catch {
                self.allocator.free(owned);
                return ImportError.OutOfMemory;
            };
            break :blk owned;
        } else null;

        for (imported.recipes, 0..) |recipe, i| {
            var new_recipe = recipe;
            // Preserve a base_dir set by a deeper (nested) rooted import; otherwise
            // apply this file's rooted dir, if any.
            const base_dir: ?[]const u8 = if (recipe.origin) |o|
                (if (o.base_dir != null) o.base_dir else rooted_base_dir)
            else
                rooted_base_dir;

            if (prefix) |p| {
                // Create prefixed name: "prefix.recipe_name"
                const prefixed_name = self.createPrefixedName(p, recipe.name) catch return ImportError.OutOfMemory;
                // Track the allocated name so it can be freed later
                _ = try self.keepName(prefixed_name);
                new_recipe.name = prefixed_name;

                // Preserve original_name from deeper nested imports so private
                // (`_`-prefixed) recipes stay private across nested namespaces.
                new_recipe.origin = .{
                    .original_name = if (recipe.origin) |o| o.original_name else recipe.name,
                    .import_prefix = p,
                    .source_file = owned_source_file,
                    .base_dir = base_dir,
                };

                // Prefix recipe aliases into the same namespace.
                if (recipe.aliases.len > 0) {
                    self.replaced_slices.aliases.append(self.allocator, recipe.aliases) catch return ImportError.OutOfMemory;
                    const new_aliases = self.allocator.alloc([]const u8, recipe.aliases.len) catch return ImportError.OutOfMemory;
                    new_dependency_arrays.append(self.allocator, new_aliases) catch {
                        self.allocator.free(new_aliases);
                        return ImportError.OutOfMemory;
                    };
                    for (recipe.aliases, 0..) |alias, j| {
                        const prefixed_alias = self.createPrefixedName(p, alias) catch return ImportError.OutOfMemory;
                        _ = try self.keepName(prefixed_alias);
                        new_aliases[j] = prefixed_alias;
                    }
                    new_recipe.aliases = new_aliases;
                }

                // Prefix `-> install_task` references in @needs when they target an imported recipe.
                if (recipe.needs.len > 0) {
                    var has_imported_install = false;
                    for (recipe.needs) |need| {
                        if (need.install_task) |task_name| {
                            if (self.isImportedRecipe(imported.recipes, task_name)) {
                                has_imported_install = true;
                                break;
                            }
                        }
                    }
                    if (has_imported_install) {
                        self.replaced_slices.needs.append(self.allocator, recipe.needs) catch return ImportError.OutOfMemory;
                        const new_needs = self.allocator.alloc(NeedsRequirement, recipe.needs.len) catch return ImportError.OutOfMemory;
                        new_needs_arrays.append(self.allocator, new_needs) catch {
                            self.allocator.free(new_needs);
                            return ImportError.OutOfMemory;
                        };
                        for (recipe.needs, 0..) |need, j| {
                            var updated = need;
                            if (need.install_task) |task_name| {
                                if (self.isImportedRecipe(imported.recipes, task_name)) {
                                    const prefixed_task = self.createPrefixedName(p, task_name) catch return ImportError.OutOfMemory;
                                    _ = try self.keepName(prefixed_task);
                                    updated.install_task = prefixed_task;
                                }
                            }
                            new_needs[j] = updated;
                        }
                        new_recipe.needs = new_needs;
                    }
                }

                // Also prefix dependencies that point to imported recipes
                if (recipe.dependencies.len > 0) {
                    // Track the original dependencies slice before replacing it
                    self.replaced_slices.dependencies.append(self.allocator, recipe.dependencies) catch return ImportError.OutOfMemory;

                    const new_deps = self.allocator.alloc([]const u8, recipe.dependencies.len) catch return ImportError.OutOfMemory;
                    new_dependency_arrays.append(self.allocator, new_deps) catch {
                        self.allocator.free(new_deps);
                        return ImportError.OutOfMemory;
                    };
                    for (recipe.dependencies, 0..) |dep, j| {
                        // Check if this dependency is from the imported file
                        if (self.isImportedRecipe(imported.recipes, dep)) {
                            const prefixed_dep = self.createPrefixedName(p, dep) catch return ImportError.OutOfMemory;
                            _ = try self.keepName(prefixed_dep);
                            new_deps[j] = prefixed_dep;
                        } else {
                            new_deps[j] = dep;
                        }
                    }
                    new_recipe.dependencies = new_deps;
                }
            } else if (base_dir != null) {
                // No prefix, but this recipe needs a base_dir (rooted import).
                // Attach/refresh an origin that carries it, preserving any
                // original_name / import_prefix from a nested import.
                new_recipe.origin = .{
                    .original_name = if (recipe.origin) |o| o.original_name else recipe.name,
                    .import_prefix = if (recipe.origin) |o| o.import_prefix else null,
                    .source_file = owned_source_file,
                    .base_dir = base_dir,
                };
            }
            // Don't carry over is_default from imported files
            new_recipe.is_default = false;
            new_recipes[target.recipes.len + i] = new_recipe;
        }

        // Merge directives (import directives are stored separately in imports array)
        const new_directives_len = target.directives.len + imported.directives.len;
        const new_directives = self.allocator.alloc(Directive, new_directives_len) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_directives);
        @memcpy(new_directives[0..target.directives.len], target.directives);
        @memcpy(new_directives[target.directives.len..], imported.directives);

        // Merge global & targeted hooks. Global hooks (recipe_name == null) are
        // merged once per source file; targeted hooks (@before/@after/@on_error)
        // are prefixed when imported under a namespace so they target `ns.recipe`.
        const pre_to_add = countHooksToMerge(imported.global_pre_hooks, merge_global_hooks);
        const new_pre_hooks = self.allocator.alloc(Hook, target.global_pre_hooks.len + pre_to_add) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_pre_hooks);
        @memcpy(new_pre_hooks[0..target.global_pre_hooks.len], target.global_pre_hooks);
        try self.copyMergedHooks(new_pre_hooks[target.global_pre_hooks.len..], imported.global_pre_hooks, imported.recipes, prefix, merge_global_hooks);

        const post_to_add = countHooksToMerge(imported.global_post_hooks, merge_global_hooks);
        const new_post_hooks = self.allocator.alloc(Hook, target.global_post_hooks.len + post_to_add) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_post_hooks);
        @memcpy(new_post_hooks[0..target.global_post_hooks.len], target.global_post_hooks);
        try self.copyMergedHooks(new_post_hooks[target.global_post_hooks.len..], imported.global_post_hooks, imported.recipes, prefix, merge_global_hooks);

        const on_err_to_add = countHooksToMerge(imported.global_on_error_hooks, merge_global_hooks);
        const new_on_error_hooks = self.allocator.alloc(Hook, target.global_on_error_hooks.len + on_err_to_add) catch return ImportError.OutOfMemory;
        errdefer self.allocator.free(new_on_error_hooks);
        @memcpy(new_on_error_hooks[0..target.global_on_error_hooks.len], target.global_on_error_hooks);
        try self.copyMergedHooks(new_on_error_hooks[target.global_on_error_hooks.len..], imported.global_on_error_hooks, imported.recipes, prefix, merge_global_hooks);

        // Update target with merged content
        target.variables = new_vars;
        target.recipes = new_recipes;
        target.directives = new_directives;
        target.global_pre_hooks = new_pre_hooks;
        target.global_post_hooks = new_post_hooks;
        target.global_on_error_hooks = new_on_error_hooks;
    }

    fn countHooksToMerge(hooks: []const Hook, merge_global_hooks: bool) usize {
        if (merge_global_hooks) return hooks.len;
        var count: usize = 0;
        for (hooks) |h| {
            if (h.recipe_name != null) count += 1;
        }
        return count;
    }

    fn copyMergedHooks(
        self: *ImportResolver,
        dest: []Hook,
        hooks: []const Hook,
        imported_recipes: []const Recipe,
        prefix: ?[]const u8,
        merge_global_hooks: bool,
    ) ImportError!void {
        var idx: usize = 0;
        for (hooks) |h| {
            if (h.recipe_name == null and !merge_global_hooks) continue;
            var copied = h;
            if (prefix) |p| {
                if (h.recipe_name) |target_name| {
                    if (self.isImportedRecipe(imported_recipes, target_name)) {
                        const prefixed = self.createPrefixedName(p, target_name) catch return ImportError.OutOfMemory;
                        _ = try self.keepName(prefixed);
                        copied.recipe_name = prefixed;
                    }
                }
            }
            dest[idx] = copied;
            idx += 1;
        }
    }

    fn keepName(self: *ImportResolver, name: []const u8) ![]const u8 {
        self.allocated_names.append(self.allocator, name) catch {
            self.allocator.free(name);
            return ImportError.OutOfMemory;
        };
        return name;
    }

    /// Create a prefixed name like "prefix.name"
    fn createPrefixedName(self: *ImportResolver, prefix: []const u8, name: []const u8) ![]const u8 {
        const prefixed = self.allocator.alloc(u8, prefix.len + 1 + name.len) catch return ImportError.OutOfMemory;
        @memcpy(prefixed[0..prefix.len], prefix);
        prefixed[prefix.len] = '.';
        @memcpy(prefixed[prefix.len + 1 ..], name);
        return prefixed;
    }

    /// Check if a dependency name refers to a recipe (or alias) in the given list
    fn isImportedRecipe(self: *ImportResolver, recipes: []const Recipe, dep_name: []const u8) bool {
        _ = self;
        for (recipes) |recipe| {
            if (std.mem.eql(u8, recipe.name, dep_name)) {
                return true;
            }
            for (recipe.aliases) |alias| {
                if (std.mem.eql(u8, alias, dep_name)) {
                    return true;
                }
            }
        }
        return false;
    }
};

/// Convenience function to resolve imports for a Jakefile.
/// Returns allocations that must be freed when the Jakefile is no longer needed.
pub fn resolveImports(
    allocator: std.mem.Allocator,
    jakefile: *Jakefile,
    jakefile_path: []const u8,
) ImportError!ImportAllocations {
    failed_import_len = 0;
    var resolver = ImportResolver.init(allocator);
    errdefer resolver.deinit();

    // Get the directory containing the jakefile
    const base_path = std.fs.path.dirname(jakefile_path) orelse ".";

    // Add the main jakefile to import_stack for cycle detection
    const real_path = std.fs.cwd().realpathAlloc(allocator, jakefile_path) catch |err| {
        if (err == error.OutOfMemory) return ImportError.OutOfMemory;
        try resolver.resolveImports(jakefile, base_path);
        const allocations = try resolver.extractPersistentAllocations();
        resolver.deinit();
        return allocations;
    };
    // Add to import_stack (not resolved_cache) so that circular imports are detected
    resolver.import_stack.put(allocator, real_path, {}) catch {
        allocator.free(real_path);
        return ImportError.OutOfMemory;
    };

    try resolver.resolveImports(jakefile, base_path);

    // The root stays on the path-global stack only while its imports resolve.
    // It is not an import-cache entry: those are keyed by semantic scope.
    if (resolver.import_stack.fetchRemove(real_path)) |entry| {
        allocator.free(entry.key);
    }
    const allocations = try resolver.extractPersistentAllocations();
    resolver.deinit();
    return allocations;
}

test "import resolver init" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    try std.testing.expectEqual(@as(usize, 0), resolver.import_stack.count());
    try std.testing.expectEqual(@as(usize, 0), resolver.resolved_cache.count());
}

test "prefixed name creation" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    const prefixed = try resolver.createPrefixedName("docker", "build");
    defer std.testing.allocator.free(prefixed);

    try std.testing.expectEqualStrings("docker.build", prefixed);
}

test "prefixed name with multi-char prefix" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    const prefixed = try resolver.createPrefixedName("deployment", "production");
    defer std.testing.allocator.free(prefixed);

    try std.testing.expectEqualStrings("deployment.production", prefixed);
}

test "isImportedRecipe finds matching recipe" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    const recipes = [_]Recipe{
        .{
            .name = "build",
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
            .only_os = &.{},
            .shell = null,
            .working_dir = null,
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
        .{
            .name = "test",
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
            .only_os = &.{},
            .shell = null,
            .working_dir = null,
            .quiet = false,
            .hidden = false,
            .needs = &.{},
            .timeout_seconds = null,
        },
    };

    try std.testing.expect(resolver.isImportedRecipe(&recipes, "build"));
    try std.testing.expect(resolver.isImportedRecipe(&recipes, "test"));
    try std.testing.expect(!resolver.isImportedRecipe(&recipes, "deploy"));
}

test "isImportedRecipe returns false for empty recipe list" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    const recipes: []const Recipe = &.{};
    try std.testing.expect(!resolver.isImportedRecipe(recipes, "anything"));
}

test "import stack tracks in-progress imports" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    // Simulate adding to import stack - deinit() will free the key
    try resolver.import_stack.put(std.testing.allocator, try std.testing.allocator.dupe(u8, "/path/to/file.jake"), {});

    try std.testing.expect(resolver.import_stack.contains("/path/to/file.jake"));
    try std.testing.expect(!resolver.import_stack.contains("/other/file.jake"));
}

test "resolved cache prevents re-processing" {
    var resolver = ImportResolver.init(std.testing.allocator);
    defer resolver.deinit();

    // Simulate adding to resolved cache - deinit() will free the key
    try resolver.resolved_cache.put(std.testing.allocator, try std.testing.allocator.dupe(u8, "/resolved/file.jake"), {});

    try std.testing.expect(resolver.resolved_cache.contains("/resolved/file.jake"));
    try std.testing.expectEqual(@as(usize, 1), resolver.resolved_cache.count());
}

test "loaded sources are tracked for cleanup" {
    var resolver = ImportResolver.init(std.testing.allocator);

    // Simulate adding loaded sources
    const source1 = try std.testing.allocator.dupe(u8, "task build:\n    echo hello");
    try resolver.loaded_sources.append(std.testing.allocator, source1);

    const source2 = try std.testing.allocator.dupe(u8, "task test:\n    echo test");
    try resolver.loaded_sources.append(std.testing.allocator, source2);

    try std.testing.expectEqual(@as(usize, 2), resolver.loaded_sources.items.len);

    // Extract allocations and then free them (this is the proper cleanup pattern)
    var allocs = try resolver.extractPersistentAllocations();
    resolver.deinit();
    allocs.deinit();
}

test "import resolution cleans up all memory" {
    // This test exercises the full import pipeline and checks for memory leaks.
    // It creates temporary jake files, parses and resolves imports, then cleans up.
    // The testing allocator will fail if any memory is leaked.
    const allocator = std.testing.allocator;

    // Create a temporary directory for test files
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Write the imported file
    const imported_content = "task helper:\n    echo \"helper task\"\n\ntask util:\n    echo \"util task\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "imported.jake", .data = imported_content });

    // Write the main file with an import
    const main_content = "@import \"imported.jake\" as lib\n\ntask main:\n    echo \"main task\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    // Get the full path to main.jake
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    // Read and parse the main file
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    // Verify we have the import directive
    try std.testing.expectEqual(@as(usize, 1), jakefile.imports.len);
    try std.testing.expectEqualStrings("imported.jake", jakefile.imports[0].path);
    try std.testing.expectEqualStrings("lib", jakefile.imports[0].prefix.?);

    // Resolve imports - this should not leak memory
    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Verify the imports were merged correctly
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);

    // Find each recipe by name
    var found_main = false;
    var found_lib_helper = false;
    var found_lib_util = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "main")) found_main = true;
        if (std.mem.eql(u8, recipe.name, "lib.helper")) found_lib_helper = true;
        if (std.mem.eql(u8, recipe.name, "lib.util")) found_lib_util = true;
    }

    try std.testing.expect(found_main);
    try std.testing.expect(found_lib_helper);
    try std.testing.expect(found_lib_util);
}

test "import resolution cleans up needs arrays from imported recipes" {
    // This test verifies that @needs arrays from imported recipes are properly freed.
    // Without proper tracking, the needs slices would leak memory.
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Imported file with @needs directive - this allocates a needs array during parsing
    const imported_content =
        \\@needs git
        \\task deploy:
        \\    echo "deploying"
        \\
        \\@needs docker
        \\@needs kubectl "Install kubectl"
        \\task k8s:
        \\    echo "kubernetes"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "imported.jake", .data = imported_content });

    const main_content = "@import \"imported.jake\" as lib\n\ntask main:\n    echo \"main\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    // Resolve imports - the testing allocator will fail if needs arrays leak
    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Verify recipes were merged
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);

    // Verify the imported recipes have their needs
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "lib.deploy")) {
            try std.testing.expectEqual(@as(usize, 1), recipe.needs.len);
            try std.testing.expectEqualStrings("git", recipe.needs[0].command);
        }
        if (std.mem.eql(u8, recipe.name, "lib.k8s")) {
            try std.testing.expectEqual(@as(usize, 2), recipe.needs.len);
        }
    }
}

test "import sets origin for prefixed recipes with private detection" {
    // This test verifies that:
    // 1. RecipeOrigin is set correctly for imported recipes
    // 2. Private recipes (starting with _) can be detected via origin.original_name
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Imported file with a private helper task
    const imported_content =
        \\task build:
        \\    echo "building"
        \\
        \\task _helper:
        \\    echo "private helper"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "imported.jake", .data = imported_content });

    const main_content = "@import \"imported.jake\" as lib\n\ntask main:\n    echo \"main\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Verify recipes were merged (main + lib.build + lib._helper)
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);

    // Verify origin tracking for imported recipes
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "main")) {
            // Main recipe should have no origin
            try std.testing.expect(recipe.origin == null);
        }
        if (std.mem.eql(u8, recipe.name, "lib.build")) {
            // Should have origin with original_name = "build"
            try std.testing.expect(recipe.origin != null);
            const origin = recipe.origin.?;
            try std.testing.expectEqualStrings("build", origin.original_name);
            try std.testing.expectEqualStrings("lib", origin.import_prefix.?);
            try std.testing.expect(origin.source_file != null);
        }
        if (std.mem.eql(u8, recipe.name, "lib._helper")) {
            // Should have origin with original_name = "_helper" (private)
            try std.testing.expect(recipe.origin != null);
            const origin = recipe.origin.?;
            try std.testing.expectEqualStrings("_helper", origin.original_name);
            // Verify we can detect it's private from original_name
            try std.testing.expect(origin.original_name[0] == '_');
        }
    }
}

test "import without prefix merges recipes without prefixing" {
    // Test that @import "file.jake" (without "as prefix") merges recipes unprefixed
    // and does NOT set origin (since names aren't changed)
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const imported_content =
        \\task helper:
        \\    echo "helper"
        \\
        \\task _private:
        \\    echo "private"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "imported.jake", .data = imported_content });

    // Import WITHOUT "as prefix"
    const main_content = "@import \"imported.jake\"\n\ntask main:\n    echo \"main\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Should have 3 recipes: main, helper, _private (unprefixed)
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);

    // Verify recipes are NOT prefixed
    var found_main = false;
    var found_helper = false;
    var found_private = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "main")) {
            found_main = true;
            try std.testing.expect(recipe.origin == null);
        }
        if (std.mem.eql(u8, recipe.name, "helper")) {
            found_helper = true;
            // Without prefix, origin should still be null (no name change)
            try std.testing.expect(recipe.origin == null);
        }
        if (std.mem.eql(u8, recipe.name, "_private")) {
            found_private = true;
            try std.testing.expect(recipe.origin == null);
        }
    }
    try std.testing.expect(found_main);
    try std.testing.expect(found_helper);
    try std.testing.expect(found_private);
}

test "rooted import sets base_dir on merged recipes" {
    // A `@rooted` imported module's recipes should carry origin.base_dir pointing
    // at the module's own directory. A normal (non-rooted) import must not.
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Rooted module in subdir `sub/`
    try tmp_dir.dir.makeDir("sub");
    const rooted_content =
        \\@rooted
        \\
        \\task build:
        \\    echo "rooted build"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "sub/Jakefile", .data = rooted_content });

    // Plain (non-rooted) module in subdir `plain/`
    try tmp_dir.dir.makeDir("plain");
    const plain_content =
        \\task lint:
        \\    echo "plain lint"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "plain/Jakefile", .data = plain_content });

    const main_content =
        \\@import "sub/Jakefile" as sub
        \\@import "plain/Jakefile" as plain
        \\
        \\task main:
        \\    echo "main"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "Jakefile", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("Jakefile", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "Jakefile", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    var checked_rooted = false;
    var checked_plain = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "sub.build")) {
            checked_rooted = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expect(recipe.origin.?.base_dir != null);
            // base_dir must end with the module's directory name.
            const bd = recipe.origin.?.base_dir.?;
            try std.testing.expectEqualStrings("sub", std.fs.path.basename(bd));
            // And it must be an absolute path (safe to use as a child cwd).
            try std.testing.expect(std.fs.path.isAbsolute(bd));
        }
        if (std.mem.eql(u8, recipe.name, "plain.lint")) {
            checked_plain = true;
            try std.testing.expect(recipe.origin != null);
            // Non-rooted import: base_dir stays null (root-relative behavior).
            try std.testing.expect(recipe.origin.?.base_dir == null);
        }
    }
    try std.testing.expect(checked_rooted);
    try std.testing.expect(checked_plain);
}

test "rooted import without prefix still sets base_dir" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.makeDir("mod");
    const rooted_content =
        \\@rooted
        \\
        \\task build:
        \\    echo "mod build"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "mod/Jakefile", .data = rooted_content });

    // Import WITHOUT "as prefix"
    const main_content =
        \\@import "mod/Jakefile"
        \\
        \\task main:
        \\    echo "main"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "Jakefile", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("Jakefile", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "Jakefile", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    var checked = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "build")) {
            checked = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expect(recipe.origin.?.base_dir != null);
            try std.testing.expectEqualStrings("mod", std.fs.path.basename(recipe.origin.?.base_dir.?));
        }
    }
    try std.testing.expect(checked);
}

test "import-site rooted modifier roots a non-rooted module" {
    // A module whose file does NOT declare `@rooted`, imported with a trailing
    // `rooted` modifier, must still carry origin.base_dir (import-site forcing).
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Plain module (no @rooted in the file itself).
    try tmp_dir.dir.makeDir("vendored");
    const plain_content =
        \\task build:
        \\    echo "vendored build"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "vendored/Jakefile", .data = plain_content });

    // Import it with the `rooted` modifier (with prefix) and without prefix.
    try tmp_dir.dir.makeDir("other");
    try tmp_dir.dir.writeFile(.{ .sub_path = "other/Jakefile", .data = plain_content });

    const main_content =
        \\@import "vendored/Jakefile" as tool rooted
        \\@import "other/Jakefile" rooted
        \\
        \\task main:
        \\    echo "main"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "Jakefile", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("Jakefile", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "Jakefile", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    var checked_prefixed = false;
    var checked_unprefixed = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "tool.build")) {
            checked_prefixed = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expect(recipe.origin.?.base_dir != null);
            try std.testing.expectEqualStrings("vendored", std.fs.path.basename(recipe.origin.?.base_dir.?));
            try std.testing.expect(std.fs.path.isAbsolute(recipe.origin.?.base_dir.?));
        }
        if (std.mem.eql(u8, recipe.name, "build")) {
            checked_unprefixed = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expect(recipe.origin.?.base_dir != null);
            try std.testing.expectEqualStrings("other", std.fs.path.basename(recipe.origin.?.base_dir.?));
        }
    }
    try std.testing.expect(checked_prefixed);
    try std.testing.expect(checked_unprefixed);
}

test "multiple imports with different prefixes" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // First imported file
    const lib1_content = "task build:\n    echo \"lib1 build\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "lib1.jake", .data = lib1_content });

    // Second imported file
    const lib2_content = "task build:\n    echo \"lib2 build\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "lib2.jake", .data = lib2_content });

    // Main file imports both with different prefixes
    const main_content =
        \\@import "lib1.jake" as a
        \\@import "lib2.jake" as b
        \\
        \\task main:
        \\    echo "main"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Should have 3 recipes: main, a.build, b.build
    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);

    var found_main = false;
    var found_a_build = false;
    var found_b_build = false;
    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "main")) {
            found_main = true;
        }
        if (std.mem.eql(u8, recipe.name, "a.build")) {
            found_a_build = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expectEqualStrings("build", recipe.origin.?.original_name);
            try std.testing.expectEqualStrings("a", recipe.origin.?.import_prefix.?);
        }
        if (std.mem.eql(u8, recipe.name, "b.build")) {
            found_b_build = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expectEqualStrings("build", recipe.origin.?.original_name);
            try std.testing.expectEqualStrings("b", recipe.origin.?.import_prefix.?);
        }
    }
    try std.testing.expect(found_main);
    try std.testing.expect(found_a_build);
    try std.testing.expect(found_b_build);
}

test "identical imports in one scope merge once" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "library.jake", .data = "task build:\n    echo build\n" });
    try tmp_dir.dir.writeFile(.{
        .sub_path = "main.jake",
        .data = "@import \"library.jake\"\n" ++
            "@import \"library.jake\"\n" ++
            "task main:\n    echo main\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);
    var lex = Lexer.init(main_source);
    var parser = Parser.init(allocator, &lex);
    var jakefile = try parser.parseJakefile();
    defer jakefile.deinit(allocator);

    var allocations = try resolveImports(allocator, &jakefile, main_path);
    defer allocations.deinit();

    try std.testing.expectEqual(@as(usize, 2), jakefile.recipes.len);
    try std.testing.expect(jakefile.getRecipe("build") != null);
    try std.testing.expect(jakefile.getRecipe("main") != null);
}

test "same import replays recipes for aliases but merges global hooks once" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{
        .sub_path = "library.jake",
        .data = "@pre echo prepare\n" ++
            "task build:\n    echo build\n",
    });
    try tmp_dir.dir.writeFile(.{
        .sub_path = "main.jake",
        .data = "@import \"library.jake\" as first\n" ++
            "@import \"library.jake\" as second\n" ++
            "task main:\n    echo main\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);
    var lex = Lexer.init(main_source);
    var parser = Parser.init(allocator, &lex);
    var jakefile = try parser.parseJakefile();
    defer jakefile.deinit(allocator);

    var allocations = try resolveImports(allocator, &jakefile, main_path);
    defer allocations.deinit();

    try std.testing.expectEqual(@as(usize, 3), jakefile.recipes.len);
    try std.testing.expect(jakefile.getRecipe("first.build") != null);
    try std.testing.expect(jakefile.getRecipe("second.build") != null);
    try std.testing.expectEqual(@as(usize, 1), jakefile.global_pre_hooks.len);
}

test "diamond imports replay a shared child in distinct namespace scopes" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "shared.jake", .data = "task shared:\n    echo shared\n" });
    try tmp_dir.dir.writeFile(.{ .sub_path = "a.jake", .data = "@import \"shared.jake\"\ntask build:\n    echo a\n" });
    try tmp_dir.dir.writeFile(.{ .sub_path = "b.jake", .data = "@import \"shared.jake\"\ntask build:\n    echo b\n" });
    try tmp_dir.dir.writeFile(.{
        .sub_path = "main.jake",
        .data = "@import \"a.jake\" as a\n" ++
            "@import \"b.jake\" as b\n" ++
            "task main:\n    echo main\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);
    var lex = Lexer.init(main_source);
    var parser = Parser.init(allocator, &lex);
    var jakefile = try parser.parseJakefile();
    defer jakefile.deinit(allocator);

    var allocations = try resolveImports(allocator, &jakefile, main_path);
    defer allocations.deinit();

    try std.testing.expectEqual(@as(usize, 5), jakefile.recipes.len);
    try std.testing.expect(jakefile.getRecipe("a.build") != null);
    try std.testing.expect(jakefile.getRecipe("a.shared") != null);
    try std.testing.expect(jakefile.getRecipe("b.build") != null);
    try std.testing.expect(jakefile.getRecipe("b.shared") != null);
}

test "rooted imports have a distinct semantic cache identity" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "library.jake", .data = "task build:\n    echo build\n" });
    try tmp_dir.dir.writeFile(.{
        .sub_path = "main.jake",
        .data = "@import \"library.jake\" as plain\n" ++
            "@import \"library.jake\" as forced rooted\n" ++
            "task main:\n    echo main\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);
    var lex = Lexer.init(main_source);
    var parser = Parser.init(allocator, &lex);
    var jakefile = try parser.parseJakefile();
    defer jakefile.deinit(allocator);

    var allocations = try resolveImports(allocator, &jakefile, main_path);
    defer allocations.deinit();

    const plain = jakefile.getRecipe("plain.build") orelse return error.TestUnexpectedResult;
    const rooted = jakefile.getRecipe("forced.build") orelse return error.TestUnexpectedResult;
    try std.testing.expect(plain.origin.?.base_dir == null);
    try std.testing.expect(rooted.origin.?.base_dir != null);
}

test "failed import can be resolved on retry with the same resolver" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = "@import \"library.jake\" as lib\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_path = try tmp_dir.dir.realpath(".", &path_buf);
    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);
    var lex = Lexer.init(main_source);
    var parser = Parser.init(allocator, &lex);
    var jakefile = try parser.parseJakefile();
    defer jakefile.deinit(allocator);

    var resolver = ImportResolver.init(allocator);
    defer resolver.deinit();
    try std.testing.expectError(ImportError.FileNotFound, resolver.resolveImports(&jakefile, base_path));
    try std.testing.expectEqual(@as(usize, 0), resolver.import_stack.count());
    try std.testing.expectEqual(@as(usize, 0), resolver.resolved_cache.count());

    try tmp_dir.dir.writeFile(.{ .sub_path = "library.jake", .data = "task build:\n    echo build\n" });
    try resolver.resolveImports(&jakefile, base_path);
    try std.testing.expect(jakefile.getRecipe("lib.build") != null);
}

test "nested imports 2 levels deep with prefixes" {
    // Test: main.jake imports lib.jake (as lib), lib.jake imports util.jake (as util)
    // Result: main has recipes: main, lib.build, lib.util.helper
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Deepest level - util.jake
    const util_content =
        \\task helper:
        \\    echo "util helper"
        \\
        \\task _private_util:
        \\    echo "private util"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "util.jake", .data = util_content });

    // Middle level - lib.jake imports util
    const lib_content =
        \\@import "util.jake" as util
        \\
        \\task build:
        \\    echo "lib build"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "lib.jake", .data = lib_content });

    // Top level - main.jake imports lib
    const main_content =
        \\@import "lib.jake" as lib
        \\
        \\task main:
        \\    echo "main"
        \\
    ;
    try tmp_dir.dir.writeFile(.{ .sub_path = "main.jake", .data = main_content });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try tmp_dir.dir.realpath("main.jake", &path_buf);

    const main_source = try tmp_dir.dir.readFileAlloc(allocator, "main.jake", 1024 * 1024);
    defer allocator.free(main_source);

    var lex = Lexer.init(main_source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    var import_allocs = try resolveImports(allocator, &jakefile, main_path);
    defer import_allocs.deinit();

    // Should have: main, lib.build, lib.util.helper, lib.util._private_util
    try std.testing.expectEqual(@as(usize, 4), jakefile.recipes.len);

    var found_main = false;
    var found_lib_build = false;
    var found_lib_util_helper = false;
    var found_lib_util_private = false;

    for (jakefile.recipes) |recipe| {
        if (std.mem.eql(u8, recipe.name, "main")) {
            found_main = true;
            try std.testing.expect(recipe.origin == null);
        }
        if (std.mem.eql(u8, recipe.name, "lib.build")) {
            found_lib_build = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expectEqualStrings("build", recipe.origin.?.original_name);
        }
        if (std.mem.eql(u8, recipe.name, "lib.util.helper")) {
            found_lib_util_helper = true;
            try std.testing.expect(recipe.origin != null);
            try std.testing.expectEqualStrings("helper", recipe.origin.?.original_name);
            try std.testing.expect(!recipe.isPrivate());
        }
        if (std.mem.eql(u8, recipe.name, "lib.util._private_util")) {
            found_lib_util_private = true;
            try std.testing.expect(recipe.origin != null);
            // Preserving the defining original_name keeps nested `_` recipes private.
            try std.testing.expectEqualStrings("_private_util", recipe.origin.?.original_name);
            try std.testing.expect(recipe.isPrivate());
        }
    }

    try std.testing.expect(found_main);
    try std.testing.expect(found_lib_build);
    try std.testing.expect(found_lib_util_helper);
    try std.testing.expect(found_lib_util_private);
}

test "import detects direct circular dependency" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Write file A that imports file B
    const file_a = "@import \"b.jake\"\n\ntask a:\n    echo \"a\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "a.jake", .data = file_a });

    // Write file B that imports file A (circular!)
    const file_b = "@import \"a.jake\"\n\ntask b:\n    echo \"b\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "b.jake", .data = file_b });

    // Get the full path
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_path = try tmp_dir.dir.realpath("a.jake", &path_buf);

    // Read and parse file A
    const source = try tmp_dir.dir.readFileAlloc(allocator, "a.jake", 1024 * 1024);
    defer allocator.free(source);

    var lex = Lexer.init(source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    // Attempt to resolve imports - should detect circular dependency
    const result = resolveImports(allocator, &jakefile, a_path);
    try std.testing.expectError(ImportError.CircularImport, result);
}

test "import detects indirect circular dependency" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // A -> B -> C -> A (indirect cycle)
    const file_a = "@import \"b.jake\"\n\ntask a:\n    echo \"a\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "a.jake", .data = file_a });

    const file_b = "@import \"c.jake\"\n\ntask b:\n    echo \"b\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "b.jake", .data = file_b });

    const file_c = "@import \"a.jake\"\n\ntask c:\n    echo \"c\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "c.jake", .data = file_c });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_path = try tmp_dir.dir.realpath("a.jake", &path_buf);

    const source = try tmp_dir.dir.readFileAlloc(allocator, "a.jake", 1024 * 1024);
    defer allocator.free(source);

    var lex = Lexer.init(source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    const result = resolveImports(allocator, &jakefile, a_path);
    try std.testing.expectError(ImportError.CircularImport, result);
}

test "import handles missing file gracefully" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // File that imports a non-existent file
    const file_a = "@import \"nonexistent.jake\"\n\ntask a:\n    echo \"a\"\n";
    try tmp_dir.dir.writeFile(.{ .sub_path = "a.jake", .data = file_a });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_path = try tmp_dir.dir.realpath("a.jake", &path_buf);

    const source = try tmp_dir.dir.readFileAlloc(allocator, "a.jake", 1024 * 1024);
    defer allocator.free(source);

    var lex = Lexer.init(source);
    var p = Parser.init(allocator, &lex);
    var jakefile = try p.parseJakefile();
    defer jakefile.deinit(allocator);

    const result = resolveImports(allocator, &jakefile, a_path);
    try std.testing.expectError(ImportError.FileNotFound, result);
}

fn checkImportAllocationLifecycle(allocator: std.mem.Allocator, path: []const u8) !void {
    const source = "@import \"module.jake\" as module rooted\ntask root:\n    echo root\n";
    var lex = Lexer.init(source);
    var p = Parser.init(allocator, &lex);
    var ast = try p.parseJakefile();
    defer ast.deinit(allocator);
    var allocations = try resolveImports(allocator, &ast, path);
    defer allocations.deinit();
    const recipe = ast.getRecipe("module.build") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("module.prepare", recipe.dependencies[0]);
    try std.testing.expect(std.mem.endsWith(u8, recipe.origin.?.source_file.?, "module.jake"));
}

test "import construction and merging survive allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "Jakefile", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "module.jake", .data = "mode = \"debug\"\n@require HOME\ntask build: [prepare]\n    echo build\ntask prepare:\n    echo prepare\n" });
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, "Jakefile");
    defer std.testing.allocator.free(path);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkImportAllocationLifecycle, .{path});
}
