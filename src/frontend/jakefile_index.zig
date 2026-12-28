const std = @import("std");
const parser = @import("parser.zig");

const DirectiveSlices = std.EnumArray(parser.Directive.Kind, []const *const parser.Directive);
const DirectiveListArray = std.EnumArray(parser.Directive.Kind, std.ArrayListUnmanaged(*const parser.Directive));
const directive_kinds = std.enums.values(parser.Directive.Kind);

pub const JakefileIndex = struct {
    allocator: std.mem.Allocator,
    /// Borrowed heap slice from `Jakefile.recipes` (never a pointer to the
    /// `Jakefile` struct itself, so moving `LoadedJakefile` by value cannot
    /// dangle `getRecipeByOutput`).
    recipe_list: []const parser.Recipe,
    recipes: std.StringHashMap(*const parser.Recipe),
    variables: std.StringHashMap([]const u8),
    directives: DirectiveSlices,
    default_recipe: ?*const parser.Recipe,

    pub fn build(allocator: std.mem.Allocator, jakefile: *const parser.Jakefile) !JakefileIndex {
        var index = JakefileIndex{
            .allocator = allocator,
            .recipe_list = jakefile.recipes,
            .recipes = std.StringHashMap(*const parser.Recipe).init(allocator),
            .variables = std.StringHashMap([]const u8).init(allocator),
            .directives = DirectiveSlices.initFill(&.{}),
            .default_recipe = null,
        };
        errdefer index.deinit();

        try index.populate(jakefile);
        return index;
    }

    fn populate(self: *JakefileIndex, jakefile: *const parser.Jakefile) !void {
        try self.populateRecipes();
        try self.populateVariables(jakefile.variables);
        try self.populateDirectives(jakefile.directives);
    }

    fn populateRecipes(self: *JakefileIndex) !void {
        for (self.recipe_list) |*recipe| {
            try self.insertRecipeName(recipe.name, recipe);
            for (recipe.aliases) |alias| {
                try self.insertRecipeName(alias, recipe);
            }

            if (recipe.is_default and self.default_recipe == null) {
                self.default_recipe = recipe;
            }
        }

        if (self.default_recipe == null and self.recipe_list.len > 0) {
            self.default_recipe = &self.recipe_list[0];
        }
    }

    fn insertRecipeName(self: *JakefileIndex, name: []const u8, recipe: *const parser.Recipe) !void {
        if (self.recipes.get(name) != null) {
            // First definition wins - matches make's behavior for duplicate targets.
            return;
        }
        try self.recipes.put(name, recipe);
    }

    fn populateVariables(self: *JakefileIndex, variables: []const parser.Variable) !void {
        for (variables) |variable| {
            if (self.variables.contains(variable.name)) continue;
            try self.variables.put(variable.name, variable.value);
        }
    }

    fn populateDirectives(self: *JakefileIndex, directives: []const parser.Directive) !void {
        var lists = DirectiveListArray.initFill(std.ArrayListUnmanaged(*const parser.Directive).empty);
        errdefer {
            inline for (directive_kinds) |kind| {
                lists.getPtr(kind).deinit(self.allocator);
            }
        }

        for (directives) |*directive| {
            lists.getPtr(directive.kind).append(self.allocator, directive) catch return error.OutOfMemory;
        }

        inline for (directive_kinds) |kind| {
            const slice = try lists.getPtr(kind).toOwnedSlice(self.allocator);
            self.directives.set(kind, slice);
        }
    }

    pub fn deinit(self: *JakefileIndex) void {
        self.recipes.deinit();
        self.variables.deinit();
        inline for (directive_kinds) |kind| {
            const slice = self.directives.get(kind);
            if (slice.len > 0) {
                self.allocator.free(slice);
            }
        }
    }

    pub fn getRecipe(self: *const JakefileIndex, name: []const u8) ?*const parser.Recipe {
        return self.recipes.get(name);
    }

    /// Find the first recipe declared to produce `output`.
    ///
    /// Output recipes are intentionally scanned in source order. That matches
    /// the old executor lookup behavior, including its first-definition-wins
    /// result when malformed input declares the same output twice.
    pub fn getRecipeByOutput(self: *const JakefileIndex, output: []const u8) ?*const parser.Recipe {
        for (self.recipe_list) |*recipe| {
            if (recipe.output) |recipe_output| {
                if (std.mem.eql(u8, recipe_output, output)) return recipe;
            }
        }
        return null;
    }

    pub fn getVariable(self: *const JakefileIndex, name: []const u8) ?[]const u8 {
        return self.variables.get(name);
    }

    pub fn getDefaultRecipe(self: *const JakefileIndex) ?*const parser.Recipe {
        return self.default_recipe;
    }

    pub fn getDirectives(self: *const JakefileIndex, kind: parser.Directive.Kind) []const *const parser.Directive {
        return self.directives.get(kind);
    }

    pub fn variablesIterator(self: *const JakefileIndex) std.StringHashMap([]const u8).Iterator {
        return self.variables.iterator();
    }
};

test "output lookup returns the first source-order producer" {
    const source =
        \\task first:
        \\task second:
    ;
    var lexer = @import("lexer.zig").Lexer.init(source);
    var parser_instance = parser.Parser.init(std.testing.allocator, &lexer);
    var jakefile = try parser_instance.parseJakefile();
    defer jakefile.deinit(std.testing.allocator);

    var recipes = @constCast(jakefile.recipes);
    recipes[0].output = "shared.out";
    recipes[1].output = "shared.out";

    var index = try JakefileIndex.build(std.testing.allocator, &jakefile);
    defer index.deinit();

    try std.testing.expectEqualStrings("first", index.getRecipeByOutput("shared.out").?.name);
    try std.testing.expect(index.getRecipeByOutput("missing.out") == null);
}

test "JakefileIndex stays valid after Jakefile is moved by value" {
    const Bundle = struct {
        jakefile: parser.Jakefile,
        index: JakefileIndex,
    };
    const buildMoved = struct {
        fn run(allocator: std.mem.Allocator) !Bundle {
            const source =
                \\file dist/app.bin: src/main.zig
                \\    echo build
            ;
            var lex = @import("lexer.zig").Lexer.init(source);
            var p = parser.Parser.init(allocator, &lex);
            var jf = try p.parseJakefile();
            errdefer jf.deinit(allocator);
            const idx = try JakefileIndex.build(allocator, &jf);
            return .{ .jakefile = jf, .index = idx };
        }
    }.run;

    var bundle = try buildMoved(std.testing.allocator);
    defer {
        bundle.index.deinit();
        bundle.jakefile.deinit(std.testing.allocator);
    }

    // Overwrite stack space left behind by buildMoved before querying the index.
    var clobber: [1024]u8 = @splat(0xaa);
    std.mem.doNotOptimizeAway(&clobber);

    const found = bundle.index.getRecipeByOutput("dist/app.bin") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dist/app.bin", found.name);
}
