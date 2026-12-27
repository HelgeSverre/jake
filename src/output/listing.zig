//! CLI recipe listing, filtering, JSON output, and `--show` detail rendering.

const std = @import("std");
const compat = @import("../compat.zig");
const parser = @import("../frontend/parser.zig");
const JakefileIndex = @import("../frontend/jakefile_index.zig").JakefileIndex;
const glob_mod = @import("../util/glob.zig");
const color_mod = @import("color.zig");

const Jakefile = parser.Jakefile;
const Recipe = parser.Recipe;

pub const ListOptions = struct {
    show_all: bool = false,
    external_filter: ?[]const u8 = null,
    external_only: bool = false,
    hide_externals: bool = false,
    group: ?[]const u8 = null,
    name_filter: ?[]const u8 = null,
    recipe_type: ?[]const u8 = null,
};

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
pub fn hasGlobMeta(pattern: []const u8) bool {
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

fn matchesListOptions(recipe: *const Recipe, options: ListOptions) bool {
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

pub fn collectListedRecipes(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !std.ArrayListUnmanaged(*const Recipe) {
    var recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
    errdefer recipes.deinit(allocator);

    for (jakefile.recipes) |*recipe| {
        if (!matchesListOptions(recipe, options)) continue;
        try recipes.append(allocator, recipe);
    }

    return recipes;
}

fn collectGroupNames(allocator: std.mem.Allocator, recipes: []const *const Recipe) !std.ArrayListUnmanaged([]const u8) {
    var unique_groups = std.StringHashMap(void).init(allocator);
    defer unique_groups.deinit();

    for (recipes) |recipe| {
        if (recipe.group) |group_name| {
            try unique_groups.put(group_name, {});
        }
    }

    var group_names: std.ArrayListUnmanaged([]const u8) = .{};
    errdefer group_names.deinit(allocator);

    var it = unique_groups.keyIterator();
    while (it.next()) |key| {
        try group_names.append(allocator, key.*);
    }

    std.mem.sort([]const u8, group_names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    return group_names;
}

fn writeJsonValue(allocator: std.mem.Allocator, value: anytype) !void {
    const stdout = compat.getStdOut();
    var out: std.io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    try stdout.writeAll(out.written());
    try stdout.writeAll("\n");
}

fn appendRecipeLine(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), color: color_mod.Color, recipe: *const Recipe) !void {
    const name_len = recipe.name.len;
    const pad_target: usize = 16; // Column for descriptions
    const padding = if (name_len < pad_target) pad_target - name_len else 2;

    try out.appendSlice(allocator, "  ");
    try out.appendSlice(allocator, color.jakeRose());
    try out.appendSlice(allocator, recipe.name);
    try out.appendSlice(allocator, color.reset());

    var pad_buf: [32]u8 = undefined;
    const pad_slice = pad_buf[0..padding];
    @memset(pad_slice, ' ');
    try out.appendSlice(allocator, pad_slice);

    if (recipe.description) |desc| {
        try out.appendSlice(allocator, color.muted());
        try out.appendSlice(allocator, desc);
        try out.appendSlice(allocator, color.reset());
    }
    try out.append(allocator, '\n');
}

/// List all available recipes in the human-readable CLI format.
pub fn listRecipes(allocator: std.mem.Allocator, jakefile: *const Jakefile, color: color_mod.Color, options: ListOptions) !void {
    const stdout = compat.getStdOut();
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, filtered.items.len * 64 + 256);

    const external_type_only = if (options.recipe_type) |recipe_type|
        std.mem.eql(u8, recipe_type, "external")
    else
        false;

    if (!options.external_only and !external_type_only) {
        var recipe_count: usize = 0;
        var unique_groups = std.StringHashMap(void).init(allocator);
        defer unique_groups.deinit();

        for (filtered.items) |recipe| {
            if (getExternalKind(recipe) != null) continue;
            recipe_count += 1;
            if (recipe.group) |group_name| {
                try unique_groups.put(group_name, {});
            }
        }
        const group_count = unique_groups.count();

        try out.appendSlice(allocator, color.jakeRose());
        try out.appendSlice(allocator, color_mod.symbols.logo);
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, " ");
        try out.appendSlice(allocator, color.bold());
        try out.appendSlice(allocator, "jake");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, " ");
        try out.appendSlice(allocator, color.muted());
        var header_buf: [64]u8 = undefined;
        const header_msg = std.fmt.bufPrint(&header_buf, "{d} recipes", .{recipe_count}) catch "recipes";
        try out.appendSlice(allocator, header_msg);
        if (group_count > 0) {
            var group_buf: [32]u8 = undefined;
            const group_msg = std.fmt.bufPrint(&group_buf, " • {d} groups", .{group_count}) catch "";
            try out.appendSlice(allocator, group_msg);
        }
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "\n");
    }

    var make_recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
    defer make_recipes.deinit(allocator);
    var just_recipes: std.ArrayListUnmanaged(*const Recipe) = .{};
    defer just_recipes.deinit(allocator);
    var make_source_file: ?[]const u8 = null;
    var just_source_file: ?[]const u8 = null;

    var groups = std.StringHashMap(std.ArrayListUnmanaged(*const Recipe)).init(allocator);
    defer {
        var it = groups.valueIterator();
        while (it.next()) |list| {
            list.deinit(allocator);
        }
        groups.deinit();
    }

    var ungrouped: std.ArrayListUnmanaged(*const Recipe) = .{};
    defer ungrouped.deinit(allocator);

    var hidden: std.ArrayListUnmanaged(*const Recipe) = .{};
    defer hidden.deinit(allocator);

    for (filtered.items) |recipe| {
        if (getExternalKind(recipe)) |kind| {
            switch (kind) {
                .makefile => {
                    try make_recipes.append(allocator, recipe);
                    if (make_source_file == null and recipe.origin != null) {
                        make_source_file = recipe.origin.?.source_file;
                    }
                },
                .justfile => {
                    try just_recipes.append(allocator, recipe);
                    if (just_source_file == null and recipe.origin != null) {
                        just_source_file = recipe.origin.?.source_file;
                    }
                },
            }
            continue;
        }

        if (hiddenFromList(recipe, options)) {
            try hidden.append(allocator, recipe);
            continue;
        }

        if (recipe.group) |group_name| {
            const gop = try groups.getOrPut(group_name);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{};
            }
            try gop.value_ptr.append(allocator, recipe);
        } else {
            try ungrouped.append(allocator, recipe);
        }
    }

    var group_names = try collectGroupNames(allocator, filtered.items);
    defer group_names.deinit(allocator);

    for (group_names.items) |group_name| {
        if (groups.get(group_name)) |recipes| {
            try out.appendSlice(allocator, "\n");
            try out.appendSlice(allocator, color.bold());
            try out.appendSlice(allocator, group_name);
            try out.appendSlice(allocator, color.reset());
            try out.appendSlice(allocator, "\n");

            for (recipes.items) |recipe| {
                try appendRecipeLine(allocator, &out, color, recipe);
            }
        }
    }

    if (ungrouped.items.len > 0) {
        if (group_names.items.len > 0) {
            try out.appendSlice(allocator, "\n");
        }
        for (ungrouped.items) |recipe| {
            try appendRecipeLine(allocator, &out, color, recipe);
        }
    }

    if (hidden.items.len > 0) {
        try out.appendSlice(allocator, "\n");
        try out.appendSlice(allocator, color.muted());
        try out.appendSlice(allocator, "(hidden):");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "\n");
        for (hidden.items) |recipe| {
            try appendRecipeLine(allocator, &out, color, recipe);
        }
    }

    if (make_recipes.items.len > 0) {
        try out.appendSlice(allocator, "\n");
        try out.appendSlice(allocator, color.bold());
        try out.appendSlice(allocator, "make:");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "  ");
        try out.appendSlice(allocator, color.muted());
        try out.appendSlice(allocator, "Makefile targets from ./");
        try out.appendSlice(allocator, make_source_file orelse "Makefile");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "\n");
        for (make_recipes.items) |recipe| {
            try appendRecipeLine(allocator, &out, color, recipe);
        }
    }

    if (just_recipes.items.len > 0) {
        try out.appendSlice(allocator, "\n");
        try out.appendSlice(allocator, color.bold());
        try out.appendSlice(allocator, "just:");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "  ");
        try out.appendSlice(allocator, color.muted());
        try out.appendSlice(allocator, "Justfile recipes from ./");
        try out.appendSlice(allocator, just_source_file orelse "justfile");
        try out.appendSlice(allocator, color.reset());
        try out.appendSlice(allocator, "\n");
        for (just_recipes.items) |recipe| {
            try appendRecipeLine(allocator, &out, color, recipe);
        }
    }

    if (options.name_filter) |pattern| {
        if (filtered.items.len == 0 and !hasGlobMeta(pattern)) {
            try out.appendSlice(allocator, "\n");
            try out.appendSlice(allocator, color.muted());
            try out.appendSlice(allocator, "No recipe matched --filter '");
            try out.appendSlice(allocator, pattern);
            try out.appendSlice(allocator, "'.\n");
            try out.appendSlice(allocator, "  If you passed an unquoted glob (e.g. 'name*'), your shell may have\n");
            try out.appendSlice(allocator, "  expanded it before Jake ran. Quote the pattern to prevent that:\n");
            try out.appendSlice(allocator, "      jake --filter 'name*'\n");
            try out.appendSlice(allocator, color.reset());
        }
    }

    stdout.writeAll(out.items) catch {};
}

pub fn printShort(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
    const stdout = compat.getStdOut();
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, filtered.items.len * 20);

    for (filtered.items) |recipe| {
        try out.appendSlice(allocator, recipe.name);
        try out.append(allocator, '\n');
    }
    try stdout.writeAll(out.items);
}

/// Print space-separated recipe names (for shell completion/scripting).
pub fn printSummary(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
    const stdout = compat.getStdOut();
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, filtered.items.len * 20 + 1);

    for (filtered.items, 0..) |recipe, idx| {
        if (idx > 0) {
            try out.append(allocator, ' ');
        }
        try out.appendSlice(allocator, recipe.name);
    }
    try out.append(allocator, '\n');
    try stdout.writeAll(out.items);
}

pub fn printGroups(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
    const stdout = compat.getStdOut();
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var group_names = try collectGroupNames(allocator, filtered.items);
    defer group_names.deinit(allocator);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    for (group_names.items) |group_name| {
        try out.appendSlice(allocator, group_name);
        try out.append(allocator, '\n');
    }
    try stdout.writeAll(out.items);
}

pub fn printRecipeNamesJson(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var names: std.ArrayListUnmanaged([]const u8) = .{};
    defer names.deinit(allocator);

    for (filtered.items) |recipe| {
        try names.append(allocator, recipe.name);
    }

    try writeJsonValue(allocator, names.items);
}

pub fn printGroupsJson(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var group_names = try collectGroupNames(allocator, filtered.items);
    defer group_names.deinit(allocator);

    try writeJsonValue(allocator, group_names.items);
}

pub fn printRecipesJson(allocator: std.mem.Allocator, jakefile: *const Jakefile, options: ListOptions) !void {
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

    var filtered = try collectListedRecipes(allocator, jakefile, options);
    defer filtered.deinit(allocator);

    var recipes: std.ArrayListUnmanaged(JsonRecipe) = .{};
    defer recipes.deinit(allocator);

    for (filtered.items) |recipe| {
        const external_kind = if (getExternalKind(recipe)) |kind| externalKindName(kind) else null;
        const source_file = if (recipe.origin) |origin| origin.source_file else null;
        try recipes.append(allocator, .{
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

    try writeJsonValue(allocator, recipes.items);
}

/// Show detailed information about a specific recipe in a single buffered write.
pub fn showRecipe(allocator: std.mem.Allocator, index: *const JakefileIndex, color: color_mod.Color, name: []const u8) bool {
    const recipe = index.getRecipe(name) orelse return false;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    const w = out.writer(allocator);

    w.print("{s}Recipe:{s} {s}{s}{s}", .{
        color.muted(),
        color.reset(),
        color.jakeRose(),
        recipe.name,
        color.reset(),
    }) catch return true;
    if (recipe.isPrivate()) {
        w.print(" {s}(hidden){s}", .{ color.muted(), color.reset() }) catch {};
    }
    w.writeAll("\n") catch {};

    const kind_str = switch (recipe.kind) {
        .task => "task",
        .file => "file",
        .simple => "simple",
    };
    w.print("{s}Type:{s} {s}\n", .{ color.muted(), color.reset(), kind_str }) catch {};

    if (recipe.group) |group| {
        w.print("{s}Group:{s} {s}{s}{s}\n", .{
            color.muted(),
            color.reset(),
            color.jakeRose(),
            group,
            color.reset(),
        }) catch {};
    }

    if (recipe.description) |desc| {
        w.print("{s}Description:{s} {s}\n", .{ color.muted(), color.reset(), desc }) catch {};
    }

    if (recipe.doc_comment) |doc| {
        const should_show = if (recipe.description) |desc| !std.mem.eql(u8, doc, desc) else true;
        if (should_show) {
            w.print("{s}Doc:{s} {s}\n", .{ color.muted(), color.reset(), doc }) catch {};
        }
    }

    if (recipe.aliases.len > 0) {
        w.print("{s}Aliases:{s} ", .{ color.muted(), color.reset() }) catch {};
        for (recipe.aliases, 0..) |alias, i| {
            if (i > 0) w.writeAll(", ") catch {};
            w.print("{s}{s}{s}", .{ color.jakeRose(), alias, color.reset() }) catch {};
        }
        w.writeAll("\n") catch {};
    }

    if (recipe.is_default) {
        w.print("{s}Default:{s} yes\n", .{ color.muted(), color.reset() }) catch {};
    }

    if (recipe.dependencies.len > 0) {
        w.print("\n{s}Dependencies:{s} [", .{ color.muted(), color.reset() }) catch {};
        for (recipe.dependencies, 0..) |dep, i| {
            if (i > 0) w.writeAll(", ") catch {};
            w.print("{s}{s}{s}", .{ color.jakeRose(), dep, color.reset() }) catch {};
        }
        w.writeAll("]\n") catch {};
    }

    if (recipe.file_deps.len > 0) {
        w.print("\n{s}File dependencies:{s}\n", .{ color.muted(), color.reset() }) catch {};
        for (recipe.file_deps) |fd| {
            w.print("  {s}\n", .{fd}) catch {};
        }
    }

    if (recipe.output) |output| {
        w.print("\n{s}Output:{s} {s}\n", .{ color.muted(), color.reset(), output }) catch {};
    }

    if (recipe.params.len > 0) {
        w.print("\n{s}Parameters:{s}\n", .{ color.muted(), color.reset() }) catch {};
        for (recipe.params) |param| {
            if (param.default) |def| {
                w.print("  {s}{s} (default: \"{s}\"){s}\n", .{ param.name, color.muted(), def, color.reset() }) catch {};
            } else {
                w.print("  {s}{s} (required){s}\n", .{ param.name, color.muted(), color.reset() }) catch {};
            }
        }
    }

    if (recipe.commands.len > 0) {
        w.print("\n{s}Commands:{s}\n", .{ color.muted(), color.reset() }) catch {};
        for (recipe.commands) |cmd| {
            w.writeAll("  ") catch {};
            if (cmd.directive) |dir| {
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
                w.print("{s}@{s}{s} ", .{ color.warningYellow(), dir_name, color.reset() }) catch {};
            }
            w.print("{s}\n", .{cmd.line}) catch {};
        }
    }

    if (recipe.pre_hooks.len > 0 or recipe.post_hooks.len > 0 or recipe.on_error_hooks.len > 0) {
        w.print("\n{s}Hooks:{s}\n", .{ color.muted(), color.reset() }) catch {};
        for (recipe.pre_hooks) |hook| {
            w.print("  {s}@pre:{s} {s}\n", .{ color.successGreen(), color.reset(), hook.command }) catch {};
        }
        for (recipe.post_hooks) |hook| {
            w.print("  {s}@post:{s} {s}\n", .{ color.successGreen(), color.reset(), hook.command }) catch {};
        }
        for (recipe.on_error_hooks) |hook| {
            w.print("  {s}@on_error:{s} {s}\n", .{ color.errorRed(), color.reset(), hook.command }) catch {};
        }
    }

    if (recipe.needs.len > 0 or recipe.requires.len > 0) {
        w.print("\n{s}Requirements:{s}\n", .{ color.muted(), color.reset() }) catch {};
        for (recipe.needs) |need| {
            w.print("  {s}@needs{s} {s}", .{ color.warningYellow(), color.reset(), need.command }) catch {};
            if (need.hint) |hint| {
                w.print(" \"{s}\"", .{hint}) catch {};
            }
            w.writeAll("\n") catch {};
        }
        for (recipe.requires) |req| {
            w.print("  {s}@require{s} {s}\n", .{ color.warningYellow(), color.reset(), req }) catch {};
        }
    }

    if (recipe.only_os.len > 0) {
        w.print("\n{s}Platform:{s} ", .{ color.muted(), color.reset() }) catch {};
        for (recipe.only_os, 0..) |os, i| {
            if (i > 0) w.writeAll(", ") catch {};
            w.writeAll(os) catch {};
        }
        w.writeAll("\n") catch {};
    }

    if (recipe.working_dir) |wd| {
        w.print("{s}Working directory:{s} {s}\n", .{ color.muted(), color.reset(), wd }) catch {};
    }

    if (recipe.shell) |shell| {
        w.print("{s}Shell:{s} {s}\n", .{ color.muted(), color.reset(), shell }) catch {};
    }

    if (recipe.quiet) {
        w.print("{s}Quiet:{s} yes\n", .{ color.muted(), color.reset() }) catch {};
    }

    if (recipe.silent) {
        w.print("{s}Silent:{s} yes\n", .{ color.muted(), color.reset() }) catch {};
    }

    compat.getStdOut().writeAll(out.items) catch {};
    return true;
}
