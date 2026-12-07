//! Asset registry: maps logical resource names (such as `player.texture`) to
//! byte stream paths (such as `textures/player.png`).
//!
//! Resource names are deliberately not file system paths. A database can be
//! replaced at startup, and unmapped names resolve to themselves so small
//! projects do not need a database at all.
const std = @import("std");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.@"vfassets:registry");

const Registry = @This();

allocator: Allocator,
entries: std.StringHashMapUnmanaged([]u8) = .empty,

pub const Map = struct {
    resource: []const u8,
    path: []const u8,
};

pub const Error = Allocator.Error || error{DuplicateResource};

pub fn init(allocator: Allocator) Registry {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Registry) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// Replaces the database atomically with copies of `maps`.
pub fn setDatabase(self: *Registry, maps: []const Map) Error!void {
    var next: Registry = .init(self.allocator);
    errdefer next.deinit();

    for (maps) |map| {
        if (next.entries.contains(map.resource)) {
            log.warn("duplicate resource mapping '{s}'", .{map.resource});
            return error.DuplicateResource;
        }
        const resource = try self.allocator.dupe(u8, map.resource);
        errdefer self.allocator.free(resource);
        const path = try self.allocator.dupe(u8, map.path);
        errdefer self.allocator.free(path);
        try next.entries.put(self.allocator, resource, path);
        log.debug("registered '{s}' -> '{s}'", .{ resource, path });
    }

    self.deinit();
    self.* = next;
}

/// Adds or replaces a single mapping.
pub fn register(self: *Registry, resource: []const u8, path: []const u8) Allocator.Error!void {
    const result = try self.entries.getOrPut(self.allocator, resource);
    if (result.found_existing) {
        const copy = try self.allocator.dupe(u8, path);
        self.allocator.free(result.value_ptr.*);
        result.value_ptr.* = copy;
        return;
    }

    const key = try self.allocator.dupe(u8, resource);
    errdefer {
        _ = self.entries.remove(resource);
        self.allocator.free(key);
    }
    result.key_ptr.* = key;
    result.value_ptr.* = try self.allocator.dupe(u8, path);
}

/// Returns the path for `resource`, or `resource` itself when unmapped.
pub inline fn resolve(self: *const Registry, resource: []const u8) []const u8 {
    return self.entries.get(resource) orelse resource;
}

pub inline fn count(self: *const Registry) usize {
    return self.entries.count();
}

test "registry maps and falls back to identity" {
    const allocator = std.testing.allocator;
    var registry = Registry.init(allocator);
    defer registry.deinit();

    try registry.setDatabase(&.{
        .{ .resource = "player.texture", .path = "textures/player.png" },
        .{ .resource = "ui.font", .path = "fonts/ui.ttf" },
    });

    try std.testing.expectEqualStrings("textures/player.png", registry.resolve("player.texture"));
    try std.testing.expectEqualStrings("unknown.asset", registry.resolve("unknown.asset"));
    try std.testing.expectEqual(@as(usize, 2), registry.count());
}

test "registry rejects duplicate mappings" {
    const allocator = std.testing.allocator;
    var registry = Registry.init(allocator);
    defer registry.deinit();

    try std.testing.expectError(error.DuplicateResource, registry.setDatabase(&.{
        .{ .resource = "same", .path = "a" },
        .{ .resource = "same", .path = "b" },
    }));
}
