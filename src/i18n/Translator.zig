//! Locale-aware message lookup layered on top of the asset manager.
//!
//! Catalogs are ordinary assets: the translator registers a `?Catalog` parser
//! with the manager, loads catalogs through the asset registry, and releases
//! them when the translator is deinitialized. This means locale files benefit
//! from the same registry, archive sources, caching, and scopes as other
//! assets.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const AssetManager = @import("../AssetManager.zig");
const fs = @import("../fs.zig");
const Catalog = @import("Catalog.zig");
const locale_mod = @import("Locale.zig");

const log = std.log.scoped(.@"vfassets:i18n");
/// Loads catalogs and resolves locale-aware messages.
const Translator = @This();

/// Asset type used for translation catalogs.
pub const CatalogAsset = ?Catalog;

/// Behavior when no catalog supplies a message key.
pub const Missing = enum {
    /// Emit the requested key.
    key,
    /// Emit an empty string.
    empty,
    /// Return `error.MissingKey`.
    err,
};

/// Translator configuration.
pub const Config = struct {
    /// Locale used after the requested locale and its parent tags.
    fallback: ?[]const u8 = null,
    /// Behavior when a key is missing from every candidate catalog.
    missing: Missing = .key,
};

/// Errors reported while initializing or loading catalogs.
pub const LoadError = AssetManager.LoadError || error{InvalidLocale};

/// Errors reported while formatting a message.
pub const TranslateError = error{
    MissingKey,
    MissingArgument,
    InvalidPlaceholder,
} || Io.Writer.Error;

/// Errors reported by allocating translation APIs.
pub const AllocError = Allocator.Error || error{
    MissingKey,
    MissingArgument,
    InvalidPlaceholder,
};

/// Asset manager used to load catalogs.
manager: *AssetManager,
/// Allocator used for locale keys, fallback tags, and translated output.
allocator: Allocator,
/// Guards catalog map access.
mutex: Io.Mutex = .init,
/// Loaded catalogs keyed by canonical locale tag.
catalogs: std.StringHashMapUnmanaged(AssetManager.Resource(CatalogAsset)) = .empty,
/// Canonical fallback locale, if configured.
fallback: ?[]u8 = null,
/// Missing-message behavior.
missing: Missing = .key,

/// Creates a translator and registers the catalog parser with `manager`.
///
/// # Arguments
/// - `manager`: asset manager that owns catalog resources.
/// - `config`: fallback locale and missing-message policy.
///
/// # Return
/// A translator that must be deinitialized before `manager`.
pub fn init(manager: *AssetManager, config: Config) LoadError!Translator {
    var fallback: ?[]u8 = null;
    if (config.fallback) |tag| {
        fallback = locale_mod.canonicalize(manager.allocator, tag) catch |err| switch (err) {
            error.InvalidLocale => return error.InvalidLocale,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    errdefer if (fallback) |tag| manager.allocator.free(tag);

    const self: Translator = .{
        .manager = manager,
        .allocator = manager.allocator,
        .fallback = fallback,
        .missing = config.missing,
    };

    try manager.registerLoader(CatalogAsset, .{
        .vptr = manager,
        .vtable = &.{ .from = parseCatalog },
    });
    return self;
}

/// Releases every loaded catalog and fallback storage.
pub fn deinit(self: *Translator) void {
    var it = self.catalogs.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        entry.value_ptr.release();
    }
    self.catalogs.deinit(self.allocator);
    if (self.fallback) |tag| self.allocator.free(tag);
    self.* = undefined;
}

/// Loads a catalog asset and associates it with `locale`.
///
/// # Arguments
/// - `locale`: locale tag served by the catalog.
/// - `resource`: asset resource name resolved through the manager.
///
/// # Note
/// If an asset scope is active, the translator retains a scoped catalog
/// handle. Deinitialize the translator before that scope ends.
pub fn loadCatalog(self: *Translator, locale: []const u8, resource: []const u8) LoadError!void {
    const canonical = locale_mod.canonicalize(self.allocator, locale) catch |err| switch (err) {
        error.InvalidLocale => return error.InvalidLocale,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer self.allocator.free(canonical);

    const catalog_resource = try self.manager.load(CatalogAsset, resource);
    errdefer catalog_resource.release();
    _ = catalog_resource.get().* orelse return error.ParseFailed;

    self.mutex.lockUncancelable(self.manager.io);
    defer self.mutex.unlock(self.manager.io);

    const result = try self.catalogs.getOrPut(self.allocator, canonical);
    if (result.found_existing) {
        result.value_ptr.release();
        result.value_ptr.* = catalog_resource;
        self.allocator.free(canonical);
        log.debug("replaced catalog for locale '{s}'", .{canonical});
    } else {
        result.value_ptr.* = catalog_resource;
        log.info("loaded catalog for locale '{s}' from '{s}'", .{ canonical, resource });
    }
}

/// Releases the catalog associated with `locale`.
///
/// # Arguments
/// - `locale`: locale tag to unload; comparison is case-insensitive.
pub fn unloadCatalog(self: *Translator, locale: []const u8) void {
    self.mutex.lockUncancelable(self.manager.io);
    defer self.mutex.unlock(self.manager.io);

    var it = self.catalogs.iterator();
    while (it.next()) |entry| {
        if (!locale_mod.eql(entry.key_ptr.*, locale)) continue;
        const key = entry.key_ptr.*;
        const removed = self.catalogs.fetchRemove(key).?;
        self.allocator.free(removed.key);
        removed.value.release();
        log.info("unloaded catalog for locale '{s}'", .{key});
        return;
    }
}

/// Writes a translated message into `writer`.
///
/// # Arguments
/// - `writer`: destination writer.
/// - `locale`: requested locale tag.
/// - `key`: catalog key.
/// - `args`: tuple or anonymous struct supplying placeholder values.
///
/// # Note
/// Placeholders use `{0}`, `{name}`, and `{}` syntax. `{{` and `}}` emit
/// literal braces.
///
/// # CompileError
/// `args` must be a tuple or anonymous struct.
pub fn translateTo(
    self: *Translator,
    writer: *Io.Writer,
    locale: []const u8,
    key: []const u8,
    args: anytype,
) TranslateError!void {
    self.mutex.lockUncancelable(self.manager.io);
    defer self.mutex.unlock(self.manager.io);

    if (self.findMessage(locale, key)) |message| {
        return formatMessage(writer, message, args);
    }

    log.warn("missing translation '{s}' for locale '{s}'", .{ key, locale });
    switch (self.missing) {
        .key => try writer.writeAll(key),
        .empty => {},
        .err => return error.MissingKey,
    }
}

/// Allocates a translated message using the manager allocator.
///
/// # Arguments
/// - `locale`: requested locale tag.
/// - `key`: catalog key.
/// - `args`: tuple or anonymous struct supplying placeholder values.
///
/// # Return
/// An owned message buffer.
///
/// # Note
/// The caller frees the result with `self.manager.allocator`.
///
/// # CompileError
/// `args` must be a tuple or anonymous struct.
pub fn translate(
    self: *Translator,
    locale: []const u8,
    key: []const u8,
    args: anytype,
) AllocError![]u8 {
    var output: Io.Writer.Allocating = .init(self.allocator);
    errdefer output.deinit();

    self.translateTo(&output.writer, locale, key, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.MissingKey => return error.MissingKey,
        error.MissingArgument => return error.MissingArgument,
        error.InvalidPlaceholder => return error.InvalidPlaceholder,
    };
    return output.toOwnedSlice();
}

fn parseCatalog(ctx: *anyopaque, bytes: []const u8) CatalogAsset {
    const manager: *AssetManager = @ptrCast(@alignCast(ctx));
    return Catalog.parse(manager.allocator, bytes) catch |err| {
        log.warn("failed to parse translation catalog: {s}", .{@errorName(err)});
        return null;
    };
}

fn findMessage(self: *Translator, requested: []const u8, key: []const u8) ?[]const u8 {
    if (self.lookupChain(requested, key)) |message| return message;
    if (self.fallback) |fallback| return self.lookupChain(fallback, key);
    return null;
}

fn lookupChain(self: *Translator, tag: []const u8, key: []const u8) ?[]const u8 {
    var current: ?[]const u8 = tag;
    while (current) |candidate| {
        if (self.findCatalog(candidate)) |catalog| {
            if (catalog.get(key)) |message| return message;
        }
        current = locale_mod.parent(candidate);
    }
    return null;
}

fn findCatalog(self: *Translator, tag: []const u8) ?*const Catalog {
    var it = self.catalogs.iterator();
    while (it.next()) |entry| {
        if (!locale_mod.eql(entry.key_ptr.*, tag)) continue;
        const catalog = entry.value_ptr.get();
        if (catalog.*) |*payload| return payload;
    }
    return null;
}

fn formatMessage(writer: *Io.Writer, template: []const u8, args: anytype) TranslateError!void {
    var index: usize = 0;
    var auto_index: usize = 0;

    while (index < template.len) {
        const c = template[index];
        if (c == '{') {
            if (index + 1 < template.len and template[index + 1] == '{') {
                try writer.writeByte('{');
                index += 2;
                continue;
            }
            const close = std.mem.findScalarPos(u8, template, index + 1, '}') orelse
                return error.InvalidPlaceholder;
            const name = std.mem.trim(u8, template[index + 1 .. close], " \t");
            if (std.mem.findScalar(u8, name, ':') != null) return error.InvalidPlaceholder;
            try writeArgument(writer, args, name, &auto_index);
            index = close + 1;
        } else if (c == '}') {
            if (index + 1 < template.len and template[index + 1] == '}') {
                try writer.writeByte('}');
                index += 2;
                continue;
            }
            return error.InvalidPlaceholder;
        } else {
            var end = index;
            while (end < template.len and template[end] != '{' and template[end] != '}') end += 1;
            try writer.writeAll(template[index..end]);
            index = end;
        }
    }
}

fn writeArgument(
    writer: *Io.Writer,
    args: anytype,
    name: []const u8,
    auto_index: *usize,
) TranslateError!void {
    const Args = @TypeOf(args);
    switch (@typeInfo(Args)) {
        .@"struct" => |info| {
            if (info.is_tuple) {
                if (name.len == 0) {
                    const index = auto_index.*;
                    auto_index.* += 1;
                    inline for (info.field_names, 0..) |field_name, field_index| {
                        if (field_index == index) {
                            return writeArgumentValue(writer, @field(args, field_name));
                        }
                    }
                    return error.MissingArgument;
                }
                inline for (info.field_names) |field_name| {
                    if (std.mem.eql(u8, field_name, name)) {
                        return writeArgumentValue(writer, @field(args, field_name));
                    }
                }
                return error.MissingArgument;
            }

            if (name.len == 0) return error.MissingArgument;
            inline for (info.field_names) |field_name| {
                if (std.mem.eql(u8, field_name, name)) {
                    return writeArgumentValue(writer, @field(args, field_name));
                }
            }
            return error.MissingArgument;
        },
        .void => return error.MissingArgument,
        else => @compileError("translation arguments must be a tuple or anonymous struct"),
    }
}

fn writeArgumentValue(writer: *Io.Writer, value: anytype) Io.Writer.Error!void {
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => |pointer| {
            if (pointer.size == .slice and pointer.child == u8)
                return writer.writeAll(value);
            if (pointer.size == .one) {
                switch (@typeInfo(pointer.child)) {
                    .array => |array| if (array.child == u8) return writer.writeAll(value[0..]),
                    else => {},
                }
            }
            return writer.print("{any}", .{value});
        },
        .array => |array| {
            if (array.child == u8) return writer.writeAll(value[0..]);
            return writer.print("{any}", .{value});
        },
        .optional => {
            if (value) |payload| return writeArgumentValue(writer, payload);
            return writer.writeAll("null");
        },
        .int, .float, .comptime_int, .comptime_float, .bool, .@"enum" => {
            return writer.print("{}", .{value});
        },
        else => return writer.print("{any}", .{value}),
    }
}

fn testManager(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: []const fs.Memory.Entry,
) !AssetManager {
    return AssetManager.init(.{
        .allocator = allocator,
        .io = io,
        .root = .{ .source = try fs.Memory.create(allocator, entries) },
    });
}

test "translator resolves locale chains and formats messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager = try testManager(allocator, io, &.{
        .{ .path = "locales/zh.txt", .bytes =
        \\greeting = 你好，{0}！
        \\welcome = 欢迎，{name}！
        \\literal = {{braces}}
        },
        .{ .path = "locales/en.txt", .bytes =
        \\greeting = Hello, {0}!
        \\button.ok = OK
        },
    });
    defer manager.deinit();

    try manager.setDatabase(&.{
        .{ .resource = "locale.zh", .path = "locales/zh.txt" },
        .{ .resource = "locale.en", .path = "locales/en.txt" },
    });

    var translator = try Translator.init(&manager, .{ .fallback = "en" });
    defer translator.deinit();

    try translator.loadCatalog("zh", "locale.zh");
    try translator.loadCatalog("en", "locale.en");

    const greeting = try translator.translate("zh-Hans-CN", "greeting", .{"世界"});
    defer allocator.free(greeting);
    try std.testing.expectEqualStrings("你好，世界！", greeting);

    const welcome = try translator.translate("zh", "welcome", .{ .name = "Zig" });
    defer allocator.free(welcome);
    try std.testing.expectEqualStrings("欢迎，Zig！", welcome);

    const braces = try translator.translate("zh", "literal", .{});
    defer allocator.free(braces);
    try std.testing.expectEqualStrings("{braces}", braces);

    const fallback = try translator.translate("zh", "button.ok", .{});
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings("OK", fallback);
}

test "translator supports missing policies and errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager = try testManager(allocator, io, &.{
        .{ .path = "catalog.txt", .bytes =
        \\needs_arg = Hi {name}
        \\bad_placeholder = Oops {
        },
    });
    defer manager.deinit();

    try manager.registerLoader(CatalogAsset, .{
        .vptr = &manager,
        .vtable = &.{ .from = parseCatalog },
    });
    const resource = try manager.load(CatalogAsset, "catalog.txt");
    defer resource.release();
    try std.testing.expect(resource.get().* != null);

    var translator = try Translator.init(&manager, .{ .missing = .key });
    defer translator.deinit();
    try translator.loadCatalog("en", "catalog.txt");

    const missing = try translator.translate("en", "not.there", .{});
    defer allocator.free(missing);
    try std.testing.expectEqualStrings("not.there", missing);

    try std.testing.expectError(
        error.MissingArgument,
        translator.translate("en", "needs_arg", .{}),
    );
    try std.testing.expectError(
        error.InvalidPlaceholder,
        translator.translate("en", "bad_placeholder", .{}),
    );
}

test "catalogs are reference-counted assets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager = try testManager(allocator, io, &.{
        .{ .path = "catalog.txt", .bytes = "key = value\n" },
    });
    defer manager.deinit();

    var translator = try Translator.init(&manager, .{});
    try translator.loadCatalog("en", "catalog.txt");
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    translator.deinit();
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

test "unloading catalogs restores the missing policy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager = try testManager(allocator, io, &.{
        .{ .path = "catalog.txt", .bytes = "key = value\n" },
    });
    defer manager.deinit();

    var translator = try Translator.init(&manager, .{ .missing = .empty });
    defer translator.deinit();
    try translator.loadCatalog("en", "catalog.txt");

    const before = try translator.translate("en", "key", .{});
    defer allocator.free(before);
    try std.testing.expectEqualStrings("value", before);

    translator.unloadCatalog("EN");
    const after = try translator.translate("en", "key", .{});
    defer allocator.free(after);
    try std.testing.expectEqualStrings("", after);
}
