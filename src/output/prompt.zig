//! User confirmation prompts (@confirm handling).

const std = @import("std");
const compat = @import("../compat.zig");
const color_mod = @import("color.zig");

/// Result from a confirmation prompt
pub const ConfirmResult = enum {
    yes,
    no,
};

/// A confirmation prompt handler
pub const Prompt = struct {
    auto_yes: bool = false,
    dry_run: bool = false,

    pub fn init() Prompt {
        return .{};
    }

    /// Ask for confirmation with a message
    /// Returns .yes if user confirms, .no if user denies
    pub fn confirm(self: *Prompt, message: []const u8) !ConfirmResult {
        const stdout = compat.getStdOut();
        const stdin = compat.getStdIn();
        const color = color_mod.init();

        // In dry-run mode, show message but don't prompt
        if (self.dry_run) {
            compat.writeFmt(stdout, "  [dry-run] Would prompt: {s} [y/N] \n", .{message});
            return .yes; // Continue execution in dry-run
        }

        // Auto-yes mode: skip prompt and return yes
        if (self.auto_yes) {
            compat.writeFmt(stdout, "   {s}auto-confirmed: {s}{s}\n", .{
                color.muted(),
                message,
                color.reset(),
            });
            return .yes;
        }

        // Actually prompt the user
        compat.writeFmt(stdout, "\n   {s}{s}{s} {s} {s}[y/N]{s} ", .{
            color.warningYellow(),
            color_mod.symbols.prompt_symbol,
            color.reset(),
            message,
            color.muted(),
            color.reset(),
        });

        var line_buf: [256]u8 = undefined;
        var total_read: usize = 0;
        while (total_read < line_buf.len) {
            const bytes_read = stdin.read(line_buf[total_read..]) catch return .no;
            if (bytes_read == 0) {
                break;
            }
            total_read += bytes_read;
            // Check if we hit a newline
            if (std.mem.indexOfScalar(u8, line_buf[0..total_read], '\n')) |idx| {
                return parseResponse(line_buf[0..idx]);
            }
        }
        return parseResponse(line_buf[0..total_read]);
    }

    /// Parse user response string into ConfirmResult
    pub fn parseResponse(response: []const u8) ConfirmResult {
        const trimmed = std.mem.trim(u8, response, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes")) {
            return .yes;
        }
        return .no;
    }
};

// Tests

test "@confirm returns true for 'y' input" {
    const result = Prompt.parseResponse("y");
    try std.testing.expectEqual(ConfirmResult.yes, result);
}

test "@confirm returns true for 'Y' input" {
    const result = Prompt.parseResponse("Y");
    try std.testing.expectEqual(ConfirmResult.yes, result);
}

test "@confirm returns true for 'yes' input" {
    const result = Prompt.parseResponse("yes");
    try std.testing.expectEqual(ConfirmResult.yes, result);
}

test "@confirm returns true for 'YES' input" {
    const result = Prompt.parseResponse("YES");
    try std.testing.expectEqual(ConfirmResult.yes, result);
}

test "@confirm returns false for 'n' input" {
    const result = Prompt.parseResponse("n");
    try std.testing.expectEqual(ConfirmResult.no, result);
}

test "@confirm returns false for 'no' input" {
    const result = Prompt.parseResponse("no");
    try std.testing.expectEqual(ConfirmResult.no, result);
}

test "@confirm returns false for empty input" {
    const result = Prompt.parseResponse("");
    try std.testing.expectEqual(ConfirmResult.no, result);
}

test "@confirm returns false for whitespace-only input" {
    const result = Prompt.parseResponse("   \t  ");
    try std.testing.expectEqual(ConfirmResult.no, result);
}
