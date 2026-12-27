// Jake Init - Scaffolding functionality
//
// Creates a new Jakefile from templates.

const std = @import("std");

pub const ProjectType = enum {
    node,
    rust,
    go,
    python,
    zig_lang,
    unknown,

    pub fn name(self: ProjectType) []const u8 {
        return switch (self) {
            .node => "Node.js",
            .rust => "Rust",
            .go => "Go",
            .python => "Python",
            .zig_lang => "Zig",
            .unknown => "unknown",
        };
    }
};

pub const Template = enum {
    starter,
    blank,
    node,
    go,
    rust,
    python,
    zig_lang,
};

pub const Options = struct {
    template: ?Template = null,
    force: bool = false,
    path: ?[]const u8 = null,
    yes: bool = false,
    help: bool = false,
};

pub const ParseError = union(enum) {
    unknown_template: []const u8,
    missing_template_value,
    missing_path_value,
    unknown_option: []const u8,
    unexpected_argument: []const u8,
};

pub const ParseResult = union(enum) {
    ok: Options,
    err: ParseError,
};

pub fn parseTemplate(value: []const u8) ?Template {
    if (std.mem.eql(u8, value, "blank")) return .blank;
    if (std.mem.eql(u8, value, "starter")) return .starter;
    if (std.mem.eql(u8, value, "node")) return .node;
    if (std.mem.eql(u8, value, "go")) return .go;
    if (std.mem.eql(u8, value, "rust")) return .rust;
    if (std.mem.eql(u8, value, "python")) return .python;
    if (std.mem.eql(u8, value, "zig")) return .zig_lang;
    return null;
}

/// Parse arguments passed after `jake init`. Supports both space-separated
/// (`-t starter`, `--template starter`, `-p build.jake`) and `=` forms
/// (`--template=starter`, `-t=starter`, `--path=build.jake`).
pub fn parseArgs(args: []const []const u8) ParseResult {
    var options = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            options.force = true;
        } else if (std.mem.eql(u8, arg, "-y") or std.mem.eql(u8, arg, "--yes")) {
            options.yes = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            options.help = true;
            return .{ .ok = options };
        } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--template")) {
            if (i + 1 >= args.len) return .{ .err = .missing_template_value };
            i += 1;
            const value = args[i];
            options.template = parseTemplate(value) orelse return .{ .err = .{ .unknown_template = value } };
        } else if (std.mem.startsWith(u8, arg, "--template=")) {
            const value = arg["--template=".len..];
            if (value.len == 0) return .{ .err = .missing_template_value };
            options.template = parseTemplate(value) orelse return .{ .err = .{ .unknown_template = value } };
        } else if (std.mem.startsWith(u8, arg, "-t=")) {
            const value = arg["-t=".len..];
            if (value.len == 0) return .{ .err = .missing_template_value };
            options.template = parseTemplate(value) orelse return .{ .err = .{ .unknown_template = value } };
        } else if (std.mem.startsWith(u8, arg, "-t") and arg.len > 2) {
            const value = arg[2..];
            options.template = parseTemplate(value) orelse return .{ .err = .{ .unknown_template = value } };
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--path")) {
            if (i + 1 >= args.len or args[i + 1].len == 0) return .{ .err = .missing_path_value };
            i += 1;
            options.path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--path=")) {
            const value = arg["--path=".len..];
            if (value.len == 0) return .{ .err = .missing_path_value };
            options.path = value;
        } else if (std.mem.startsWith(u8, arg, "-p=")) {
            const value = arg["-p=".len..];
            if (value.len == 0) return .{ .err = .missing_path_value };
            options.path = value;
        } else if (std.mem.startsWith(u8, arg, "-p") and arg.len > 2) {
            options.path = arg[2..];
        } else if (arg.len > 0 and arg[0] == '-') {
            return .{ .err = .{ .unknown_option = arg } };
        } else {
            return .{ .err = .{ .unexpected_argument = arg } };
        }
    }
    return .{ .ok = options };
}

const starter_template = @embedFile("templates/starter.jake");
const blank_template = @embedFile("templates/blank.jake");
const node_template = @embedFile("templates/node.jake");
const go_template = @embedFile("templates/go.jake");
const rust_template = @embedFile("templates/rust.jake");
const python_template = @embedFile("templates/python.jake");
const zig_template = @embedFile("templates/zig.jake");

pub fn detectProjectType(dir: std.fs.Dir) ProjectType {
    if (dir.access("package.json", .{})) |_| return .node else |_| {}
    if (dir.access("Cargo.toml", .{})) |_| return .rust else |_| {}
    if (dir.access("go.mod", .{})) |_| return .go else |_| {}
    if (dir.access("pyproject.toml", .{})) |_| return .python else |_| {}
    if (dir.access("requirements.txt", .{})) |_| return .python else |_| {}
    if (dir.access("build.zig", .{})) |_| return .zig_lang else |_| {}
    return .unknown;
}

fn templateForProjectType(pt: ProjectType) Template {
    return switch (pt) {
        .node => .node,
        .rust => .rust,
        .go => .go,
        .python => .python,
        .zig_lang => .zig_lang,
        .unknown => .starter,
    };
}

fn getTemplateContent(template: Template) []const u8 {
    return switch (template) {
        .starter => starter_template,
        .blank => blank_template,
        .node => node_template,
        .go => go_template,
        .rust => rust_template,
        .python => python_template,
        .zig_lang => zig_template,
    };
}

fn getTemplateName(template: Template) []const u8 {
    return switch (template) {
        .starter => "starter",
        .blank => "blank",
        .node => "node",
        .go => "go",
        .rust => "rust",
        .python => "python",
        .zig_lang => "zig",
    };
}

pub fn run(
    allocator: std.mem.Allocator,
    options: Options,
    writer: anytype,
) !void {
    return runInDir(allocator, options, writer, std.fs.cwd());
}

fn runInDir(
    allocator: std.mem.Allocator,
    options: Options,
    writer: anytype,
    dir: std.fs.Dir,
) !void {
    _ = allocator;

    const template = if (options.template) |t| t else blk: {
        const project_type = detectProjectType(dir);
        const detected_template = templateForProjectType(project_type);
        if (project_type != .unknown) {
            try writer.print("Detected {s} project, using '{s}' template.\n", .{ project_type.name(), getTemplateName(detected_template) });
        }
        break :blk detected_template;
    };

    const content = getTemplateContent(template);
    const template_name = getTemplateName(template);

    const file_path = if (options.path) |p|
        p
    else
        "Jakefile";

    // Check if file exists (unless force is true)
    if (!options.force) {
        const file = dir.openFile(file_path, .{}) catch null;
        if (file) |f| {
            defer f.close();
            return error.FileExists;
        }
    }

    // Write the Jakefile
    dir.writeFile(.{
        .sub_path = file_path,
        .data = content,
    }) catch |err| {
        if (err == error.PathAlreadyExists) {
            return error.FileExists;
        }
        return error.FileSystemError;
    };

    try writer.print("Created '{s}' using the '{s}' template.\n", .{ file_path, template_name });
    try writer.writeAll("\nRun 'jake' to execute the default task.\n");
    try writer.writeAll("Run 'jake --list' to see all available tasks.\n");
}

pub fn printHelp(writer: anytype) !void {
    try writer.writeAll(
        \\USAGE:
        \\    jake init [OPTIONS]
        \\
        \\DESCRIPTION:
        \\    Create a new Jakefile from a template. Auto-detects project type
        \\    if no template is specified.
        \\
        \\OPTIONS:
        \\    -t, --template <NAME>    Template to use (see TEMPLATES below)
        \\    -f, --force              Overwrite existing Jakefile
        \\    -p, --path <PATH>        Path for the Jakefile (default: ./Jakefile)
        \\    -y, --yes                Accept defaults, skip prompts
        \\    -h, --help               Show this help message
        \\
        \\TEMPLATES:
        \\    starter    A comprehensive starting template with common tasks
        \\    blank      A minimal template with just a default task
        \\    node       Node.js/npm project template
        \\    go         Go project template
        \\    rust       Rust/Cargo project template
        \\    python     Python project template
        \\    zig        Zig project template
        \\
        \\AUTO-DETECTION:
        \\    If no template is specified, Jake detects the project type:
        \\    - package.json     → node template
        \\    - Cargo.toml       → rust template
        \\    - go.mod           → go template
        \\    - pyproject.toml   → python template
        \\    - build.zig        → zig template
        \\
        \\EXAMPLES:
        \\    jake init                      Auto-detect project and create Jakefile
        \\    jake init --template=blank     Create minimal Jakefile
        \\    jake init --template=node      Create Node.js Jakefile
        \\    jake init --force              Overwrite existing Jakefile
        \\    jake init --path=build.jake    Create Jakefile with custom name
    );
}

test "Template enum values" {
    try std.testing.expectEqual(@as(usize, 0), @intFromEnum(Template.starter));
    try std.testing.expectEqual(@as(usize, 1), @intFromEnum(Template.blank));
    try std.testing.expectEqual(@as(usize, 2), @intFromEnum(Template.node));
    try std.testing.expectEqual(@as(usize, 3), @intFromEnum(Template.go));
    try std.testing.expectEqual(@as(usize, 4), @intFromEnum(Template.rust));
    try std.testing.expectEqual(@as(usize, 5), @intFromEnum(Template.python));
    try std.testing.expectEqual(@as(usize, 6), @intFromEnum(Template.zig_lang));
}

test "parseArgs supports space-separated and equals forms for template and path" {
    const space_res = parseArgs(&.{ "-t", "node", "-p", "custom.jake", "--force" });
    switch (space_res) {
        .ok => |opts| {
            try std.testing.expectEqual(Template.node, opts.template.?);
            try std.testing.expectEqualStrings("custom.jake", opts.path.?);
            try std.testing.expect(opts.force);
        },
        .err => return error.TestUnexpectedResult,
    }

    const long_space = parseArgs(&.{ "--template", "zig", "--path", "sub/Jakefile" });
    switch (long_space) {
        .ok => |opts| {
            try std.testing.expectEqual(Template.zig_lang, opts.template.?);
            try std.testing.expectEqualStrings("sub/Jakefile", opts.path.?);
        },
        .err => return error.TestUnexpectedResult,
    }

    const eq_res = parseArgs(&.{ "--template=rust", "--path=build.jake", "-t=blank", "-p=out.jake" });
    switch (eq_res) {
        .ok => |opts| {
            try std.testing.expectEqual(Template.blank, opts.template.?);
            try std.testing.expectEqualStrings("out.jake", opts.path.?);
        },
        .err => return error.TestUnexpectedResult,
    }

    const attached = parseArgs(&.{ "-tgo", "-pbuild.jake" });
    switch (attached) {
        .ok => |opts| {
            try std.testing.expectEqual(Template.go, opts.template.?);
            try std.testing.expectEqualStrings("build.jake", opts.path.?);
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "parseArgs rejects malformed and missing values" {
    switch (parseArgs(&.{"--pathfoo"})) {
        .err => |e| switch (e) {
            .unknown_option => |opt| try std.testing.expectEqualStrings("--pathfoo", opt),
            else => return error.TestUnexpectedResult,
        },
        .ok => return error.TestUnexpectedResult,
    }
    switch (parseArgs(&.{"-t"})) {
        .err => |e| try std.testing.expect(e == .missing_template_value),
        .ok => return error.TestUnexpectedResult,
    }
    switch (parseArgs(&.{"--path"})) {
        .err => |e| try std.testing.expect(e == .missing_path_value),
        .ok => return error.TestUnexpectedResult,
    }
    switch (parseArgs(&.{ "-t", "bogus" })) {
        .err => |e| switch (e) {
            .unknown_template => |t| try std.testing.expectEqualStrings("bogus", t),
            else => return error.TestUnexpectedResult,
        },
        .ok => return error.TestUnexpectedResult,
    }
}

test "ProjectType enum values" {
    try std.testing.expectEqual(@as(usize, 0), @intFromEnum(ProjectType.node));
    try std.testing.expectEqual(@as(usize, 1), @intFromEnum(ProjectType.rust));
    try std.testing.expectEqual(@as(usize, 2), @intFromEnum(ProjectType.go));
    try std.testing.expectEqual(@as(usize, 3), @intFromEnum(ProjectType.python));
    try std.testing.expectEqual(@as(usize, 4), @intFromEnum(ProjectType.zig_lang));
    try std.testing.expectEqual(@as(usize, 5), @intFromEnum(ProjectType.unknown));
}

test "ProjectType.name returns correct names" {
    try std.testing.expectEqualStrings("Node.js", ProjectType.node.name());
    try std.testing.expectEqualStrings("Rust", ProjectType.rust.name());
    try std.testing.expectEqualStrings("Go", ProjectType.go.name());
    try std.testing.expectEqualStrings("Python", ProjectType.python.name());
    try std.testing.expectEqualStrings("Zig", ProjectType.zig_lang.name());
    try std.testing.expectEqualStrings("unknown", ProjectType.unknown.name());
}

test "getTemplateContent returns non-empty for starter" {
    const content = getTemplateContent(.starter);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "@dotenv") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "task build:") != null);
}

test "getTemplateContent returns non-empty for blank" {
    const content = getTemplateContent(.blank);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "task default:") != null);
}

test "getTemplateContent returns non-empty for node" {
    const content = getTemplateContent(.node);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "npm") != null);
}

test "getTemplateContent returns non-empty for go" {
    const content = getTemplateContent(.go);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "go build") != null);
}

test "getTemplateContent returns non-empty for rust" {
    const content = getTemplateContent(.rust);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "cargo") != null);
}

test "getTemplateContent returns non-empty for python" {
    const content = getTemplateContent(.python);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "pytest") != null);
}

test "getTemplateContent returns non-empty for zig_lang" {
    const content = getTemplateContent(.zig_lang);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "zig build") != null);
}

test "getTemplateName returns correct names" {
    try std.testing.expectEqualStrings("starter", getTemplateName(.starter));
    try std.testing.expectEqualStrings("blank", getTemplateName(.blank));
    try std.testing.expectEqualStrings("node", getTemplateName(.node));
    try std.testing.expectEqualStrings("go", getTemplateName(.go));
    try std.testing.expectEqualStrings("rust", getTemplateName(.rust));
    try std.testing.expectEqualStrings("python", getTemplateName(.python));
    try std.testing.expectEqualStrings("zig", getTemplateName(.zig_lang));
}

test "templateForProjectType returns correct mappings" {
    try std.testing.expectEqual(Template.node, templateForProjectType(.node));
    try std.testing.expectEqual(Template.rust, templateForProjectType(.rust));
    try std.testing.expectEqual(Template.go, templateForProjectType(.go));
    try std.testing.expectEqual(Template.python, templateForProjectType(.python));
    try std.testing.expectEqual(Template.zig_lang, templateForProjectType(.zig_lang));
    try std.testing.expectEqual(Template.starter, templateForProjectType(.unknown));
}

test "Options has correct defaults" {
    const opts = Options{};
    try std.testing.expectEqual(@as(?Template, null), opts.template);
    try std.testing.expectEqual(false, opts.force);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.path);
    try std.testing.expectEqual(false, opts.yes);
}

test "run creates Jakefile with starter template" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{}, stream.writer(), tmp_dir.dir);

    // Verify file was created with correct content
    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "@dotenv") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "task build:") != null);

    // Verify output message
    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "Created 'Jakefile'") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "'starter' template") != null);
}

test "run creates Jakefile with blank template" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{ .template = .blank }, stream.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "task default:") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Hello from jake!") != null);

    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "'blank' template") != null);
}

test "run with custom path creates file at specified location" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{ .path = "custom.jake" }, stream.writer(), tmp_dir.dir);

    // Verify custom file was created
    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "custom.jake", 1024 * 1024);
    defer std.testing.allocator.free(content);
    try std.testing.expect(content.len > 0);

    // Verify output mentions custom path
    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "Created 'custom.jake'") != null);
}

test "run returns FileExists when file exists and force is false" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create existing file
    try tmp_dir.dir.writeFile(.{ .sub_path = "Jakefile", .data = "existing content" });

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    const result = runInDir(std.testing.allocator, .{}, stream.writer(), tmp_dir.dir);
    try std.testing.expectError(error.FileExists, result);
}

test "run overwrites file when force is true" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create existing file with different content
    try tmp_dir.dir.writeFile(.{ .sub_path = "Jakefile", .data = "old content" });

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{ .force = true }, stream.writer(), tmp_dir.dir);

    // Verify file was overwritten with template content
    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "@dotenv") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "old content") == null);
}

test "printHelp outputs usage information" {
    var buf: [8192]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try printHelp(stream.writer());

    // Verify key sections are present
    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "USAGE:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "jake init") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "OPTIONS:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--template") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--force") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--path") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "TEMPLATES:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "starter") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "blank") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "node") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "rust") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "python") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "AUTO-DETECTION:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "EXAMPLES:") != null);
}

test "detectProjectType detects Node.js project" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "package.json", .data = "{}" });
    try std.testing.expectEqual(ProjectType.node, detectProjectType(tmp_dir.dir));
}

test "detectProjectType detects Rust project" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "Cargo.toml", .data = "" });
    try std.testing.expectEqual(ProjectType.rust, detectProjectType(tmp_dir.dir));
}

test "detectProjectType detects Go project" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "go.mod", .data = "" });
    try std.testing.expectEqual(ProjectType.go, detectProjectType(tmp_dir.dir));
}

test "detectProjectType detects Python project with pyproject.toml" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "pyproject.toml", .data = "" });
    try std.testing.expectEqual(ProjectType.python, detectProjectType(tmp_dir.dir));
}

test "detectProjectType detects Python project with requirements.txt" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "requirements.txt", .data = "" });
    try std.testing.expectEqual(ProjectType.python, detectProjectType(tmp_dir.dir));
}

test "detectProjectType detects Zig project" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "build.zig", .data = "" });
    try std.testing.expectEqual(ProjectType.zig_lang, detectProjectType(tmp_dir.dir));
}

test "detectProjectType returns unknown for empty directory" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try std.testing.expectEqual(ProjectType.unknown, detectProjectType(tmp_dir.dir));
}

test "run auto-detects Node.js project" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "package.json", .data = "{}" });

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{}, stream.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "npm") != null);

    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "Detected Node.js project") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "'node' template") != null);
}

test "run uses starter template for unknown project type" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{}, stream.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "task build:") != null);

    const output = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, output, "Detected") == null);
}

test "run creates all language templates" {
    const templates = [_]struct { template: Template, marker: []const u8 }{
        .{ .template = .node, .marker = "npm" },
        .{ .template = .go, .marker = "go build" },
        .{ .template = .rust, .marker = "cargo" },
        .{ .template = .python, .marker = "pytest" },
        .{ .template = .zig_lang, .marker = "zig build" },
    };

    for (templates) |t| {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();

        var buf: [4096]u8 = undefined;
        var stream = std.io.fixedBufferStream(&buf);

        try runInDir(std.testing.allocator, .{ .template = t.template }, stream.writer(), tmp_dir.dir);

        const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
        defer std.testing.allocator.free(content);

        try std.testing.expect(std.mem.indexOf(u8, content, t.marker) != null);
    }
}

test "run with yes flag does not change behavior" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{ .template = .blank, .yes = true }, stream.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "Hello from jake!") != null);
}

test "run returns FileSystemError for nonexistent parent directory" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    const result = runInDir(std.testing.allocator, .{
        .template = .blank,
        .path = "nonexistent/subdir/Jakefile",
    }, stream.writer(), tmp_dir.dir);

    try std.testing.expectError(error.FileSystemError, result);
}

test "force overwrites file with different template" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;

    // Create a starter Jakefile first
    var stream1 = std.io.fixedBufferStream(&buf);
    try runInDir(std.testing.allocator, .{ .template = .starter }, stream1.writer(), tmp_dir.dir);

    // Overwrite with node template using force
    var stream2 = std.io.fixedBufferStream(&buf);
    try runInDir(std.testing.allocator, .{ .template = .node, .force = true }, stream2.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "Jakefile", 1024 * 1024);
    defer std.testing.allocator.free(content);

    // Should now be the node template
    try std.testing.expect(std.mem.indexOf(u8, content, "npm") != null);
}

test "run with custom path creates correct file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    try runInDir(std.testing.allocator, .{
        .template = .rust,
        .path = "build.jake",
    }, stream.writer(), tmp_dir.dir);

    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "build.jake", 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "cargo") != null);

    // Verify default "Jakefile" was NOT created
    const default_file = tmp_dir.dir.openFile("Jakefile", .{}) catch null;
    try std.testing.expect(default_file == null);
}

test "FileExists error with custom path" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(.{ .sub_path = "custom.jake", .data = "existing" });

    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    const result = runInDir(std.testing.allocator, .{
        .template = .blank,
        .path = "custom.jake",
    }, stream.writer(), tmp_dir.dir);

    try std.testing.expectError(error.FileExists, result);

    // Original content should be unchanged
    const content = try tmp_dir.dir.readFileAlloc(std.testing.allocator, "custom.jake", 1024 * 1024);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("existing", content);
}
