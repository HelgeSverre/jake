//! File modification tracking for file-target recipes.

const std = @import("std");
const glob_mod = @import("../util/glob.zig");

pub const Cache = struct {
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    hashes: std.StringHashMap(Hash),
    tracks_changes: bool = false,

    pub const Hash = struct {
        content_hash: [32]u8,
        mtime: i128,
        dirty: bool = false,
    };

    /// The consumer that owns a cached input acknowledgement. Callers supply
    /// semantic identity; cache owns its persistent key encoding.
    pub const Scope = union(enum) {
        recipe: []const u8,
        block: struct {
            recipe: []const u8,
            index: usize,
        },

        fn matchesEncoded(self: Scope, encoded: []const u8) bool {
            return switch (self) {
                .recipe => |recipe| std.mem.startsWith(u8, encoded, recipe_scope_prefix) and
                    std.mem.eql(u8, encoded[recipe_scope_prefix.len..], recipe),
                .block => |block| blk: {
                    if (!std.mem.startsWith(u8, encoded, block_scope_prefix)) break :blk false;
                    const remaining = encoded[block_scope_prefix.len..];
                    if (!std.mem.startsWith(u8, remaining, block.recipe)) break :blk false;
                    const suffix = remaining[block.recipe.len..];
                    if (suffix.len < 2 or suffix[0] != scope_separator) break :blk false;
                    const index = std.fmt.parseInt(usize, suffix[1..], 10) catch break :blk false;
                    break :blk index == block.index;
                },
            };
        }

        fn encode(self: Scope, allocator: std.mem.Allocator) ![]u8 {
            return switch (self) {
                .recipe => |recipe| std.mem.concat(allocator, u8, &.{ recipe_scope_prefix, recipe }),
                .block => |block| std.fmt.allocPrint(allocator, "{s}{s}{c}{d}", .{
                    block_scope_prefix,
                    block.recipe,
                    scope_separator,
                    block.index,
                }),
            };
        }
    };

    // Stored alongside ordinary file entries; an absent aggregate is stale.
    const glob_key_prefix = "\x01jake-glob:";
    const scoped_key_prefix = "\x01jake-scope:";
    const recipe_scope_prefix = "r:";
    const block_scope_prefix = "b:";
    const scope_separator = '\x1e';
    // Scoped/aggregate fingerprints use 0 for usable and -1 for unavailable.
    const unavailable_mtime: i128 = -1;

    fn fingerprintsMatch(a: Hash, b: Hash) bool {
        return a.mtime != unavailable_mtime and b.mtime != unavailable_mtime and
            std.mem.eql(u8, &a.content_hash, &b.content_hash);
    }

    fn globKey(allocator: std.mem.Allocator, pattern: []const u8) ![]u8 {
        return std.mem.concat(allocator, u8, &.{ glob_key_prefix, pattern });
    }

    fn globFingerprint(allocator: std.mem.Allocator, pattern: []const u8) !Hash {
        const files = try glob_mod.expandGlob(allocator, pattern);
        defer {
            for (files) |file| allocator.free(file);
            allocator.free(files);
        }
        std.mem.sort([]const u8, files, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(pattern);
        hasher.update("\x00");
        for (files) |path| {
            const file = try std.fs.cwd().openFile(path, .{});
            defer file.close();
            const digest = try hashFile(file);
            hasher.update(path);
            hasher.update("\x00");
            hasher.update(&digest);
            hasher.update("\x00");
        }
        return .{ .content_hash = hasher.finalResult(), .mtime = if (files.len == 0) unavailable_mtime else 0 };
    }

    fn patternFingerprint(self: *Cache, pattern: []const u8) !Hash {
        if (glob_mod.isGlobPattern(pattern)) return globFingerprint(self.allocator, pattern);
        const file = try std.fs.cwd().openFile(pattern, .{});
        defer file.close();
        return .{ .content_hash = try hashFile(file), .mtime = 0 };
    }

    fn scopedKey(allocator: std.mem.Allocator, scope: Scope, pattern: []const u8) ![]u8 {
        const encoded_scope = try scope.encode(allocator);
        defer allocator.free(encoded_scope);
        return std.mem.concat(allocator, u8, &.{ scoped_key_prefix, encoded_scope, "\x1f", pattern });
    }

    pub fn isScopedPatternStale(self: *Cache, scope: Scope, pattern: []const u8) !bool {
        const key = try scopedKey(self.allocator, scope, pattern);
        defer self.allocator.free(key);
        const cached = self.hashes.get(key) orelse return true;
        const current = self.patternFingerprint(pattern) catch return true;
        return !fingerprintsMatch(cached, current);
    }

    pub fn updateScopedPattern(self: *Cache, scope: Scope, pattern: []const u8) !void {
        const key = try scopedKey(self.allocator, scope, pattern);
        defer self.allocator.free(key);
        const fingerprint = self.patternFingerprint(pattern) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => Hash{ .content_hash = @splat(0), .mtime = unavailable_mtime },
        };
        try self.putHash(key, fingerprint);
    }

    fn encodedScope(key: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, key, scoped_key_prefix)) return null;
        const scope_start = scoped_key_prefix.len;
        const end = std.mem.indexOfScalarPos(u8, key, scope_start, '\x1f') orelse return null;
        return key[scope_start..end];
    }

    fn markUnavailable(self: *Cache, value: *Hash) void {
        value.* = .{ .content_hash = @splat(0), .mtime = unavailable_mtime, .dirty = self.tracks_changes };
    }

    pub fn invalidateScope(self: *Cache, scope: Scope) void {
        var iter = self.hashes.iterator();
        while (iter.next()) |entry| {
            const candidate = encodedScope(entry.key_ptr.*) orelse continue;
            if (scope.matchesEncoded(candidate)) self.markUnavailable(entry.value_ptr);
        }
    }

    pub fn invalidateRecipe(self: *Cache, recipe: []const u8) void {
        var iter = self.hashes.iterator();
        while (iter.next()) |entry| {
            const scope = encodedScope(entry.key_ptr.*) orelse continue;
            if ((std.mem.startsWith(u8, scope, recipe_scope_prefix) and
                std.mem.eql(u8, scope[recipe_scope_prefix.len..], recipe)) or
                (std.mem.startsWith(u8, scope, block_scope_prefix) and
                    std.mem.startsWith(u8, scope[block_scope_prefix.len..], recipe) and
                    scope.len > block_scope_prefix.len + recipe.len and
                    scope[block_scope_prefix.len + recipe.len] == scope_separator))
                self.markUnavailable(entry.value_ptr);
        }
    }

    pub fn invalidateChangedScopes(self: *Cache) void {
        var iter = self.hashes.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.dirty and encodedScope(entry.key_ptr.*) != null)
                self.markUnavailable(entry.value_ptr);
        }
    }

    /// An attempted build may mutate artifacts even if it fails or exits before
    /// deinitialization. Remove the old persisted certificates before work so a
    /// later process cannot revive them after a failed or interrupted attempt.
    pub fn invalidatePersisted(self: *const Cache) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.cache_dir, "cache" });
        defer self.allocator.free(path);
        std.fs.cwd().deleteFile(path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{
            .allocator = allocator,
            .cache_dir = ".jake",
            .hashes = std.StringHashMap(Hash).init(allocator),
        };
    }

    pub fn clone(self: *const Cache, allocator: std.mem.Allocator) !Cache {
        var copy = Cache.init(allocator);
        errdefer copy.deinit();

        var iter = self.hashes.iterator();
        while (iter.next()) |entry| {
            const key = try allocator.dupe(u8, entry.key_ptr.*);
            errdefer allocator.free(key);
            var value = entry.value_ptr.*;
            value.dirty = false;
            try copy.hashes.put(key, value);
        }

        return copy;
    }

    pub fn fork(self: *const Cache, allocator: std.mem.Allocator) !Cache {
        var copy = try self.clone(allocator);
        copy.tracks_changes = true;
        return copy;
    }

    pub fn mergeChangesFrom(self: *Cache, forked: *const Cache) !void {
        if (!forked.tracks_changes) return;
        var iter = forked.hashes.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.dirty) try self.putHash(entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    pub fn mergeFrom(self: *Cache, other: *const Cache) !void {
        var iter = other.hashes.iterator();
        while (iter.next()) |entry| try self.putHash(entry.key_ptr.*, entry.value_ptr.*);
    }

    pub fn deinit(self: *Cache) void {
        var iter = self.hashes.keyIterator();
        while (iter.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.hashes.deinit();
    }

    fn putHash(self: *Cache, key: []const u8, value: Hash) !void {
        var stored = value;
        stored.dirty = self.tracks_changes;
        if (self.hashes.getPtr(key)) |existing| {
            existing.* = stored;
        } else {
            const owned = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned);
            try self.hashes.put(owned, stored);
        }
    }

    /// Check if a file has changed since its hash was last recorded.
    ///
    /// A file's mtime is metadata, not a content version: copies and source
    /// checkouts can restore it, and some filesystems coalesce rapid writes.
    /// Compare the content hash on every cached lookup so a same-mtime edit
    /// cannot cause a file target to be falsely treated as fresh.
    pub fn isStale(self: *Cache, path: []const u8) !bool {
        const file = std.fs.cwd().openFile(path, .{}) catch |err| {
            if (err == error.FileNotFound) return true;
            return err;
        };
        defer file.close();

        if (self.hashes.get(path)) |cached| {
            const current_hash = try hashFile(file);
            return !std.mem.eql(u8, &cached.content_hash, &current_hash);
        }

        // No cached hash, file is stale (needs building)
        return true;
    }

    /// Check if any file matching glob pattern has changed
    pub fn isGlobStale(self: *Cache, pattern: []const u8) !bool {
        if (glob_mod.isGlobPattern(pattern)) {
            const key = try globKey(self.allocator, pattern);
            defer self.allocator.free(key);
            const cached = self.hashes.get(key) orelse return true;
            const current = globFingerprint(self.allocator, pattern) catch return true;
            return !fingerprintsMatch(cached, current);
        }
        return self.isStale(pattern);
    }

    /// Update the cached hash for a file
    pub fn update(self: *Cache, path: []const u8) !void {
        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();

        const stat = try file.stat();
        const hash = try hashFile(file);

        const hash_entry = Hash{
            .content_hash = hash,
            .mtime = stat.mtime,
        };

        try self.putHash(path, hash_entry);
    }

    /// Update one or more cache entries from a literal path or glob pattern.
    /// Expands the glob and hashes each matching file once, computing both
    /// individual entries and the aggregate glob fingerprint in a single pass.
    pub fn updatePattern(self: *Cache, pattern: []const u8) !void {
        if (!glob_mod.isGlobPattern(pattern)) {
            return self.update(pattern);
        }

        const files = try glob_mod.expandGlob(self.allocator, pattern);
        defer {
            for (files) |file| {
                self.allocator.free(file);
            }
            self.allocator.free(files);
        }

        std.mem.sort([]const u8, files, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(pattern);
        hasher.update("\x00");

        for (files) |path| {
            const file = try std.fs.cwd().openFile(path, .{});
            defer file.close();
            const stat = try file.stat();
            const digest = try hashFile(file);

            try self.putHash(path, .{
                .content_hash = digest,
                .mtime = stat.mtime,
            });

            hasher.update(path);
            hasher.update("\x00");
            hasher.update(&digest);
            hasher.update("\x00");
        }

        const key = try globKey(self.allocator, pattern);
        defer self.allocator.free(key);
        try self.putHash(key, .{
            .content_hash = hasher.finalResult(),
            .mtime = if (files.len == 0) unavailable_mtime else 0,
        });
    }

    fn hashFile(file: std.fs.File) ![32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});

        var buffer: [8192]u8 = undefined;
        while (true) {
            const bytes_read = try file.read(&buffer);
            if (bytes_read == 0) break;
            hasher.update(buffer[0..bytes_read]);
        }

        return hasher.finalResult();
    }

    /// Load cache from disk
    pub fn load(self: *Cache) !void {
        const cache_path = try std.fs.path.join(self.allocator, &.{ self.cache_dir, "cache" });
        defer self.allocator.free(cache_path);

        const cache_file = std.fs.cwd().openFile(cache_path, .{}) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer cache_file.close();

        // Simple format: path\0hash\0mtime\n repeated
        const content = try cache_file.readToEndAlloc(self.allocator, 1024 * 1024);
        defer self.allocator.free(content);

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parts = std.mem.splitScalar(u8, line, '\x00');
            const path = parts.next() orelse continue;
            const hash_hex = parts.next() orelse continue;
            const mtime_str = parts.next() orelse continue;

            // Require exact 64 hex chars (32 bytes) so no bytes stay undefined.
            if (hash_hex.len != 64) continue;
            var hash: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&hash, hash_hex) catch continue;
            const mtime = std.fmt.parseInt(i128, mtime_str, 10) catch continue;

            const hash_entry = Hash{
                .content_hash = hash,
                .mtime = mtime,
            };

            if (self.hashes.getPtr(path)) |value_ptr| {
                value_ptr.* = hash_entry;
            } else {
                const key = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(key);
                try self.hashes.put(key, hash_entry);
            }
        }
    }

    /// Save cache to disk in a single buffered write
    pub fn save(self: *Cache) !void {
        std.fs.cwd().makePath(self.cache_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        const cache_path = try std.fs.path.join(self.allocator, &.{ self.cache_dir, "cache" });
        defer self.allocator.free(cache_path);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, self.hashes.count() * 96);

        const hex_chars = "0123456789abcdef";
        var iter = self.hashes.iterator();
        while (iter.next()) |entry| {
            try out.appendSlice(self.allocator, entry.key_ptr.*);
            try out.append(self.allocator, '\x00');

            var hex_buf: [64]u8 = undefined;
            for (entry.value_ptr.content_hash, 0..) |byte, i| {
                hex_buf[i * 2] = hex_chars[byte >> 4];
                hex_buf[i * 2 + 1] = hex_chars[byte & 0x0f];
            }
            try out.appendSlice(self.allocator, &hex_buf);
            try out.append(self.allocator, '\x00');

            var mtime_buf: [48]u8 = undefined;
            const mtime = std.fmt.bufPrint(&mtime_buf, "{d}\n", .{entry.value_ptr.mtime}) catch continue;
            try out.appendSlice(self.allocator, mtime);
        }

        // Write to a temporary file and atomically rename into place so a crash
        // or concurrent reader never sees a truncated cache file.
        var nonce: [8]u8 = undefined;
        std.crypto.random.bytes(&nonce);
        var tmp_name_buf: [32]u8 = undefined;
        const tmp_name = std.fmt.bufPrint(&tmp_name_buf, "cache.tmp.{x}", .{nonce}) catch "cache.tmp";
        const tmp_path = try std.fs.path.join(self.allocator, &.{ self.cache_dir, tmp_name });
        defer self.allocator.free(tmp_path);

        var committed = false;
        errdefer if (!committed) std.fs.cwd().deleteFile(tmp_path) catch {};

        {
            const tmp_file = try std.fs.cwd().createFile(tmp_path, .{});
            defer tmp_file.close();
            try tmp_file.writeAll(out.items);
        }

        try std.fs.cwd().rename(tmp_path, cache_path);
        committed = true;
    }
};

test "cache basic" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Test with non-existent file
    const stale = cache.isStale("nonexistent.txt") catch true;
    try std.testing.expect(stale);
}

// ============================================================================
// COMPREHENSIVE CACHE TESTS
// ============================================================================

// --- Hash Computation ---

test "cache init creates empty hash map" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    try std.testing.expectEqual(@as(usize, 0), cache.hashes.count());
}

test "cache uses .jake as default cache dir" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    try std.testing.expectEqualStrings(".jake", cache.cache_dir);
}

// --- Stale Detection ---

test "cache isStale returns true for missing file" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    const result = cache.isStale("definitely_does_not_exist_12345.txt");
    // Either returns true or an error - both are valid for a missing file
    if (result) |stale| {
        try std.testing.expect(stale);
    } else |_| {
        // Error is also acceptable
    }
}

test "cache isStale returns true for file not in cache" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create a temporary file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file = try tmp_dir.dir.createFile("test.txt", .{});
    try file.writeAll("test content");
    file.close();

    // Should be stale because not in cache
    const cwd = std.fs.cwd();
    const abs_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, "test.txt");
    defer std.testing.allocator.free(abs_path);

    // Change to tmp dir to test
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    const stale = try cache.isStale("test.txt");
    try std.testing.expect(stale);
}

// --- Cache Update ---

test "cache update stores file hash" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create a temporary file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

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

    // Update cache
    try cache.update("test.txt");

    // Verify hash is stored
    try std.testing.expectEqual(@as(usize, 1), cache.hashes.count());
    try std.testing.expect(cache.hashes.contains("test.txt"));
}

test "cache isStale returns false after update" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create a temporary file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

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

    // Update cache
    try cache.update("test.txt");

    // Should not be stale now
    const stale = try cache.isStale("test.txt");
    try std.testing.expect(!stale);
}

test "cache update can be called multiple times" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create a temporary file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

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

    // Update cache multiple times
    try cache.update("test.txt");
    try cache.update("test.txt");
    try cache.update("test.txt");

    // Should still have only one entry
    try std.testing.expectEqual(@as(usize, 1), cache.hashes.count());
}

test "cache updatePattern expands glob matches" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    {
        const file = try std.fs.cwd().createFile("a.txt", .{});
        try file.writeAll("a");
        file.close();
    }
    {
        const file = try std.fs.cwd().createFile("b.txt", .{});
        try file.writeAll("b");
        file.close();
    }
    {
        const file = try std.fs.cwd().createFile("c.md", .{});
        try file.writeAll("c");
        file.close();
    }

    try cache.updatePattern("*.txt");

    try std.testing.expect(cache.hashes.contains("a.txt"));
    try std.testing.expect(cache.hashes.contains("b.txt"));
    try std.testing.expect(!cache.hashes.contains("*.txt"));
}

test "cache glob fingerprint detects membership changes" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);
    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};
    try std.fs.cwd().writeFile(.{ .sub_path = "a.txt", .data = "a" });
    try std.fs.cwd().writeFile(.{ .sub_path = "b.txt", .data = "b" });
    try cache.updatePattern("*.txt");
    try std.testing.expect(!try cache.isGlobStale("*.txt"));
    try std.fs.cwd().deleteFile("b.txt");
    try std.testing.expect(try cache.isGlobStale("*.txt"));
    try std.fs.cwd().writeFile(.{ .sub_path = "c.txt", .data = "c" });
    try std.testing.expect(try cache.isGlobStale("*.txt"));
}

test "cache clone and merge preserve entries" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    {
        const file = try std.fs.cwd().createFile("test.txt", .{});
        try file.writeAll("test");
        file.close();
    }

    try cache.update("test.txt");

    var copy = try cache.clone(std.testing.allocator);
    defer copy.deinit();

    try std.testing.expect(copy.hashes.contains("test.txt"));

    {
        const file = try std.fs.cwd().createFile("other.txt", .{});
        try file.writeAll("other");
        file.close();
    }
    try copy.update("other.txt");
    try cache.mergeFrom(&copy);

    try std.testing.expect(cache.hashes.contains("test.txt"));
    try std.testing.expect(cache.hashes.contains("other.txt"));
}

// --- Load/Save Persistence ---

test "cache save creates cache directory" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create a temporary directory
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Save (should create .jake directory)
    try cache.save();

    // Verify .jake directory exists
    var dir = try std.fs.cwd().openDir(".jake", .{});
    dir.close();
}

test "cache save and load roundtrip" {
    // Create temporary directory
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Create test file
    const file = try std.fs.cwd().createFile("test.txt", .{});
    try file.writeAll("test content");
    file.close();

    // Create and save cache
    {
        var cache = Cache.init(std.testing.allocator);
        defer cache.deinit();

        try cache.update("test.txt");
        try cache.save();
    }

    // Load cache in new instance
    {
        var cache2 = Cache.init(std.testing.allocator);
        defer cache2.deinit();

        try cache2.load();

        // Verify entry was loaded
        try std.testing.expectEqual(@as(usize, 1), cache2.hashes.count());
        try std.testing.expect(cache2.hashes.contains("test.txt"));

        // File should not be stale
        const stale = try cache2.isStale("test.txt");
        try std.testing.expect(!stale);
    }
}

test "cache load handles missing cache file" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create temporary directory (no cache file)
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Load should succeed (just return empty)
    try cache.load();
    try std.testing.expectEqual(@as(usize, 0), cache.hashes.count());
}

// --- Content-based Hashing ---

test "cache detects content change after its mtime is restored" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create temporary directory
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Create and cache file
    {
        const file = try std.fs.cwd().createFile("test.txt", .{});
        try file.writeAll("original content");
        file.close();
    }

    try cache.update("test.txt");

    // Verify not stale initially
    {
        const stale = try cache.isStale("test.txt");
        try std.testing.expect(!stale);
    }

    const original_times = try std.fs.cwd().openFile("test.txt", .{});
    const original_stat = try original_times.stat();
    original_times.close();

    // Rewrite with the same length, then restore the original timestamps. This
    // models source restoration and coarse-mtime filesystems without a sleep.
    {
        const file = try std.fs.cwd().createFile("test.txt", .{});
        try file.writeAll("changed! content");
        try file.updateTimes(original_stat.atime, original_stat.mtime);
        file.close();
    }

    // Should now be stale
    {
        const stale = try cache.isStale("test.txt");
        try std.testing.expect(stale);
    }
}

// --- Hash Structure ---

test "cache Hash stores content hash and mtime" {
    const hash = Cache.Hash{
        .content_hash = [_]u8{0} ** 32,
        .mtime = 12345,
    };

    try std.testing.expectEqual(@as(i128, 12345), hash.mtime);
    try std.testing.expectEqual(@as(usize, 32), hash.content_hash.len);
}

// --- Glob Stale Detection ---

test "cache isGlobStale returns true for non-glob missing file" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    const result = cache.isGlobStale("nonexistent_file.txt");
    if (result) |stale| {
        try std.testing.expect(stale);
    } else |_| {
        // Error is also acceptable for missing file
    }
}

// --- Deinit ---

test "cache deinit frees allocated keys" {
    var cache = Cache.init(std.testing.allocator);

    // Create temporary directory
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Create test files
    {
        const file = try std.fs.cwd().createFile("test1.txt", .{});
        try file.writeAll("content1");
        file.close();
    }
    {
        const file = try std.fs.cwd().createFile("test2.txt", .{});
        try file.writeAll("content2");
        file.close();
    }

    try cache.update("test1.txt");
    try cache.update("test2.txt");

    // deinit should free all allocated keys without leaking
    cache.deinit();
}

// --- Multiple Files ---

test "cache handles multiple files" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();

    // Create temporary directory
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Change to tmp dir
    const cwd = std.fs.cwd();
    const old_cwd = try cwd.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(old_cwd);

    const tmp_path = try tmp_dir.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    try std.posix.chdir(tmp_path);
    defer std.posix.chdir(old_cwd) catch {};

    // Create multiple test files
    const files = [_][]const u8{ "a.txt", "b.txt", "c.txt" };
    for (files) |filename| {
        const file = try std.fs.cwd().createFile(filename, .{});
        try file.writeAll(filename);
        file.close();
    }

    // Update all files
    for (files) |filename| {
        try cache.update(filename);
    }

    // Verify all are cached
    try std.testing.expectEqual(@as(usize, 3), cache.hashes.count());
    for (files) |filename| {
        try std.testing.expect(cache.hashes.contains(filename));
        const stale = try cache.isStale(filename);
        try std.testing.expect(!stale);
    }
}

test "cache fork merges only its writes and preserves a newer sibling fingerprint" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "old" });
    try tmp.dir.writeFile(.{ .sub_path = "other", .data = "other" });
    const input = try tmp.dir.realpathAlloc(allocator, "input");
    defer allocator.free(input);
    const other = try tmp.dir.realpathAlloc(allocator, "other");
    defer allocator.free(other);
    var committed = Cache.init(allocator);
    defer committed.deinit();
    try committed.update(input);
    var earlier = try committed.fork(allocator);
    defer earlier.deinit();
    var newer = try committed.fork(allocator);
    defer newer.deinit();
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "new" });
    var staged = Cache.init(allocator);
    defer staged.deinit();
    try staged.update(input);
    // Recipe publication uses mergeFrom on a worker view: it must track writes.
    try newer.mergeFrom(&staged);
    try committed.mergeChangesFrom(&newer);
    try earlier.update(other);
    try committed.mergeChangesFrom(&earlier);
    try std.testing.expect(!try committed.isStale(input));
    // Restoring old content must invalidate the newer record, not resurrect it.
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "old" });
    try std.testing.expect(try committed.isStale(input));
}

fn checkForkAllocations(allocator: std.mem.Allocator, path: []const u8) !void {
    var cache = Cache.init(allocator);
    defer cache.deinit();
    try cache.update(path);
    var forked = try cache.fork(allocator);
    defer forked.deinit();
    try forked.updateScopedPattern(.{ .recipe = "consumer" }, path);
    try cache.mergeChangesFrom(&forked);
    try cache.updatePattern(path);
}

test "cache fork and scoped publication release all allocation-failure state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "input" });
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, "input");
    defer std.testing.allocator.free(path);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkForkAllocations, .{path});
}

test "persisted unavailable inputs replace an older live certificate" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
    defer allocator.free(old_cwd);
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);
    try std.posix.chdir(path);
    defer std.posix.chdir(old_cwd) catch {};
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "old" });
    var old_view = Cache.init(allocator);
    defer old_view.deinit();
    try old_view.updateScopedPattern(.{ .recipe = "consumer" }, "input");
    try tmp.dir.deleteFile("input");
    var unavailable_view = Cache.init(allocator);
    defer unavailable_view.deinit();
    try unavailable_view.updateScopedPattern(.{ .recipe = "consumer" }, "input");
    try unavailable_view.save();
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "old" });
    try old_view.load();
    try std.testing.expect(try old_view.isScopedPatternStale(.{ .recipe = "consumer" }, "input"));
}

test "typed scopes isolate blocks and recipe invalidation reaches every consumer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try std.fs.cwd().realpathAlloc(allocator, ".");
    defer allocator.free(old_cwd);
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);
    try std.posix.chdir(path);
    defer std.posix.chdir(old_cwd) catch {};
    try tmp.dir.writeFile(.{ .sub_path = "input", .data = "old" });

    var cache = Cache.init(allocator);
    defer cache.deinit();
    const recipe: Cache.Scope = .{ .recipe = "consumer" };
    const first_block: Cache.Scope = .{ .block = .{ .recipe = "consumer", .index = 1 } };
    const second_block: Cache.Scope = .{ .block = .{ .recipe = "consumer", .index = 2 } };
    try cache.updateScopedPattern(recipe, "input");
    try cache.updateScopedPattern(first_block, "input");
    try cache.updateScopedPattern(second_block, "input");

    cache.invalidateScope(first_block);
    try std.testing.expect(!try cache.isScopedPatternStale(recipe, "input"));
    try std.testing.expect(try cache.isScopedPatternStale(first_block, "input"));
    try std.testing.expect(!try cache.isScopedPatternStale(second_block, "input"));

    cache.invalidateRecipe("consumer");
    try std.testing.expect(try cache.isScopedPatternStale(recipe, "input"));
    try std.testing.expect(try cache.isScopedPatternStale(second_block, "input"));
}

test "cached empty glob remains stale through the low-level API" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);
    const pattern = try std.fs.path.join(allocator, &.{ path, "*.txt" });
    defer allocator.free(pattern);
    var cache = Cache.init(allocator);
    defer cache.deinit();
    try cache.updatePattern(pattern);
    try std.testing.expect(try cache.isGlobStale(pattern));
}
