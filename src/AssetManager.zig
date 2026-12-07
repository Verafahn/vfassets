//! Asset manager.
//!
//! The manager composes three lower-level pieces:
//!   * `fs.Vfs` turns resource paths into byte streams through `std.Io`.
//!   * `Registry` maps logical asset names to those paths.
//!   * `Asset(T)` parsers turn bytes into typed values.
//!
//! It adds reference counting, scoped lifetimes, cached preloading, and
//! configurable failure fallbacks on top. Relative asset paths resolve against
//! the executable directory by default.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const parser = @import("AssetManager/Asset.zig");
const fallback_mod = @import("AssetManager/Fallback.zig");
const Registry = @import("AssetManager/Registry.zig");

const log = std.log.scoped(.vfassets);
const AssetManager = @This();

/// Parser interface for asset type `T`.
pub const Asset = parser.Asset;
/// Reason a load used a fallback policy.
pub const Failure = fallback_mod.Failure;

/// Mapping entry accepted by `setDatabase`.
pub const RegistryMap = Registry.Map;

/// Errors reported by asset loading operations.
pub const LoadError = error{
    LoaderNotRegistered,
    AssetNotFound,
    AccessDenied,
    ArchiveCorrupt,
    UnsupportedFormat,
    ParseFailed,
    AssetInUse,
    ScopeClosed,
} || Allocator.Error || Io.Cancelable || Io.UnexpectedError;

/// Errors reported while configuring a fallback.
pub const FallbackError = Allocator.Error || error{LoaderNotRegistered};

/// Selects the directory used to resolve relative asset paths.
pub const Root = enum {
    /// Resolve paths relative to the directory containing the executable.
    executable_dir,
    /// Resolve paths relative to the process current working directory.
    cwd,
};

/// External container type of a named asset.
pub const Container = enum {
    /// A directory tree.
    directory,
    /// A zip archive.
    zip,
    /// A gzip-compressed tar archive.
    tar_gz,

    /// Parses a container name.
    ///
    /// # Arguments
    /// - `name`: `directory`/`dir`, `zip`, or `tar_gz`/`tar.gz`.
    ///
    /// # Return
    /// The matching container, or `null` for an unknown name.
    pub fn parse(name: []const u8) ?Container {
        if (std.mem.eql(u8, name, "dir")) return .directory;
        if (std.mem.eql(u8, name, "tar.gz")) return .tar_gz;
        return std.meta.stringToEnum(Container, name);
    }
};

/// Asset manager configuration.
pub const Config = struct {
    /// Allocator for entries, scopes, registries, and returned data.
    allocator: Allocator,
    /// I/O implementation used by all byte sources.
    io: Io,
    /// Root used to resolve explicit relative paths.
    root: Root = .executable_dir,
    /// Overrides the system application data directory used as the second
    /// search root for `mountAssets`. `null` selects the system default.
    app_data: ?[]const u8 = null,
};

/// Allocator for manager-owned state.
allocator: Allocator,
/// I/O implementation used by all byte sources.
io: Io,
/// Directory used to resolve relative asset paths.
base_dir: Io.Dir,
/// Whether deinit should close `base_dir`.
owns_base_dir: bool = false,
/// Owned executable directory path, when `.executable_dir` is active.
base_path: ?[]u8 = null,
/// System application data directory used as a secondary asset search root.
app_data_dir: ?Io.Dir = null,
/// Whether deinit should close `app_data_dir`.
owns_app_data_dir: bool = false,
/// Owned application data path, when resolved.
app_data_path: ?[]u8 = null,
/// Mounted byte sources.
vfs: fs.Vfs,
/// Logical name to source path registry.
registry: Registry,
/// Registered parsers keyed by type name.
loaders: std.StringHashMapUnmanaged(LoaderSlot) = .empty,
/// Loaded and cached resources.
entries: EntryMap = .empty,
/// Open asset scopes.
scopes: std.AutoHashMapUnmanaged(u64, ScopeRecord) = .empty,
/// Next scope identifier.
next_scope_id: u64 = 1,
/// Currently active scope, if any.
current_scope: ?u64 = null,
/// Guards all mutable manager state.
mutex: Io.Mutex = .init,

/// Creates a manager and resolves its asset root.
///
/// # Arguments
/// - `config`: allocator, I/O implementation, and root selection.
///
/// # Return
/// An empty manager with no mounted sources or loaders.
///
/// # Note
/// If the executable directory cannot be resolved, the manager logs a warning
/// and uses the current working directory.
pub fn init(config: Config) AssetManager {
    var self: AssetManager = .{
        .allocator = config.allocator,
        .io = config.io,
        .base_dir = Io.Dir.cwd(),
        .vfs = fs.Vfs.init(config.allocator),
        .registry = Registry.init(config.allocator),
    };

    switch (config.root) {
        .cwd => log.debug("asset root: current working directory", .{}),
        .executable_dir => {
            const path = std.process.executableDirPathAlloc(config.io, config.allocator) catch |err| {
                log.warn("unable to locate executable directory: {s}; using cwd", .{@errorName(err)});
                self.resolveAppData(config);
                return self;
            };
            const dir = Io.Dir.openDirAbsolute(config.io, path, .{}) catch |err| {
                log.warn("unable to open executable directory '{s}': {s}; using cwd", .{
                    path,
                    @errorName(err),
                });
                config.allocator.free(path);
                self.resolveAppData(config);
                return self;
            };
            self.base_dir = dir;
            self.owns_base_dir = true;
            self.base_path = path;
            log.info("asset root: executable directory '{s}'", .{path});
        },
    }
    self.resolveAppData(config);
    return self;
}

fn resolveAppData(self: *AssetManager, config: Config) void {
    const path = blk: {
        if (config.app_data) |override| {
            break :blk self.allocator.dupe(u8, override) catch |err| {
                log.warn("unable to copy app data path: {s}", .{@errorName(err)});
                return;
            };
        }
        break :blk resolveSystemDataPath(self.allocator) orelse return;
    };

    const dir = Io.Dir.openDirAbsolute(self.io, path, .{}) catch |err| {
        log.debug("unable to open app data directory '{s}': {s}", .{ path, @errorName(err) });
        self.allocator.free(path);
        return;
    };
    self.app_data_dir = dir;
    self.owns_app_data_dir = true;
    self.app_data_path = path;
    log.debug("asset fallback root: app data directory '{s}'", .{path});
}

fn resolveSystemDataPath(allocator: Allocator) ?[]u8 {
    if (getEnvironmentAlloc(allocator, "APPDATA")) |path| return path;

    return switch (builtin.os.tag) {
        .windows => null,
        .macos => joinHomeDirectory(allocator, "Library/Application Support"),
        else => blk: {
            if (getEnvironmentAlloc(allocator, "XDG_DATA_HOME")) |path| break :blk path;
            break :blk joinHomeDirectory(allocator, ".local/share");
        },
    };
}

fn getEnvironmentAlloc(allocator: Allocator, key: []const u8) ?[]u8 {
    const environ: std.process.Environ = .{ .block = .global };
    return environ.getAlloc(allocator, key) catch |err| switch (err) {
        error.OutOfMemory => {
            log.warn("unable to read environment variable '{s}': {s}", .{ key, @errorName(err) });
            return null;
        },
        else => null,
    };
}

fn joinHomeDirectory(allocator: Allocator, sub_path: []const u8) ?[]u8 {
    const home = getEnvironmentAlloc(allocator, "HOME") orelse return null;
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, sub_path }) catch null;
}

/// Releases all resources, loaders, scopes, mounts, and the asset root.
pub fn deinit(self: *AssetManager) void {
    var entry_it = self.entries.valueIterator();
    while (entry_it.next()) |entry| self.destroyEntryContents(entry.*);
    self.entries.deinit(self.allocator);

    var scope_it = self.scopes.valueIterator();
    while (scope_it.next()) |record| {
        for (record.acquisitions.items) |acquisition| self.allocator.destroy(acquisition);
        record.acquisitions.deinit(self.allocator);
        record.children.deinit(self.allocator);
    }
    self.scopes.deinit(self.allocator);

    var loader_it = self.loaders.valueIterator();
    while (loader_it.next()) |slot| slot.deinit(self.allocator);
    self.loaders.deinit(self.allocator);

    self.registry.deinit();
    self.vfs.deinit(self.io);
    if (self.owns_base_dir) self.base_dir.close(self.io);
    if (self.base_path) |path| self.allocator.free(path);
    if (self.owns_app_data_dir) self.app_data_dir.?.close(self.io);
    if (self.app_data_path) |path| self.allocator.free(path);
    self.* = undefined;
}

/// Opens a directory relative to the manager's configured asset root.
///
/// # Arguments
/// - `path`: absolute path or path relative to the asset root.
///
/// # Return
/// An open directory handle owned by the caller.
pub fn openAssetDir(self: *AssetManager, path: []const u8) !Io.Dir {
    if (std.fs.path.isAbsolute(path)) return Io.Dir.openDirAbsolute(self.io, path, .{});
    return self.base_dir.openDir(self.io, path, .{});
}

/// Mounts a directory resolved against the manager's configured asset root.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `path`: absolute path or path relative to the asset root.
///
/// # Note
/// The manager takes ownership of the opened directory.
pub fn mountAssetDirectory(self: *AssetManager, prefix: []const u8, path: []const u8) !void {
    const dir = try self.openAssetDir(path);
    errdefer dir.close(self.io);
    try self.mountDirectory(prefix, dir, true);
}

/// Mounts an external asset container by name.
///
/// Search order:
/// 1. The configured primary root (the executable directory by default).
/// 2. The system application data directory (`APPDATA` on Windows).
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `name`: plain file or directory name; explicit paths are rejected.
/// - `container`: explicit container type; suffixes are not interpreted.
///
/// # Return
/// Nothing; the mounted source is owned by the manager.
///
/// # Note
/// Use the explicit `mountZip`, `mountTarGz`, or `mountAssetDirectory` APIs
/// when a path is intentional.
pub fn mountAssets(
    self: *AssetManager,
    prefix: []const u8,
    name: []const u8,
    container: Container,
) !void {
    try validateAssetName(name);

    if (try self.mountAssetsInDir(self.base_dir, prefix, name, container)) return;
    if (self.app_data_dir) |dir| {
        if (try self.mountAssetsInDir(dir, prefix, name, container)) return;
    }

    log.warn("asset container '{s}' not found in the executable or app data roots", .{name});
    return error.AssetNotFound;
}

fn mountAssetsInDir(
    self: *AssetManager,
    base: Io.Dir,
    prefix: []const u8,
    name: []const u8,
    container: Container,
) !bool {
    switch (container) {
        .directory => {
            const dir = base.openDir(self.io, name, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return false,
                else => return err,
            };
            errdefer dir.close(self.io);
            try self.mountDirectory(prefix, dir, true);
        },
        .zip => {
            const source = fs.zip.openFromDir(self.io, self.allocator, base, name) catch |err| switch (err) {
                error.AssetNotFound => return false,
                else => return err,
            };
            errdefer source.deinit(self.io, self.allocator);
            try self.vfs.mount(prefix, source);
        },
        .tar_gz => {
            const source = fs.tar_gz.openFromDir(self.io, self.allocator, base, name) catch |err| switch (err) {
                error.AssetNotFound => return false,
                else => return err,
            };
            errdefer source.deinit(self.io, self.allocator);
            try self.vfs.mount(prefix, source);
        },
    }
    log.info("mounted {s} asset '{s}'", .{ @tagName(container), name });
    return true;
}

fn validateAssetName(name: []const u8) error{ExplicitPathNotAllowed}!void {
    if (name.len == 0) return error.ExplicitPathNotAllowed;
    if (std.fs.path.isAbsolute(name)) return error.ExplicitPathNotAllowed;
    if (std.mem.findAny(u8, name, "/\\") != null) return error.ExplicitPathNotAllowed;
    if (builtin.os.tag == .windows and std.mem.findScalar(u8, name, ':') != null)
        return error.ExplicitPathNotAllowed;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
        return error.ExplicitPathNotAllowed;
}

/// Mounts a raw byte source at a VFS prefix.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `source`: byte source to mount.
///
/// # Note
/// The manager takes ownership of `source` on success.
pub fn mount(self: *AssetManager, prefix: []const u8, source: fs.Source) Allocator.Error!void {
    try self.vfs.mount(prefix, source);
}

/// Mounts an in-memory source copied from `entries`.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `entries`: embedded files served by the source.
pub fn mountMemory(
    self: *AssetManager,
    prefix: []const u8,
    entries: []const fs.Memory.Entry,
) (Allocator.Error || error{ InvalidPath, DuplicatePath })!void {
    const source = try fs.Memory.create(self.allocator, entries);
    errdefer source.deinit(self.io, self.allocator);
    try self.vfs.mount(prefix, source);
}

/// Mounts an already-open directory handle.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `dir`: directory handle used for reads.
/// - `close_dir`: whether manager deinit closes `dir`.
///
/// # Note
/// Ownership of `dir` transfers only when this function succeeds.
pub fn mountDirectory(
    self: *AssetManager,
    prefix: []const u8,
    dir: Io.Dir,
    close_dir: bool,
) Allocator.Error!void {
    const source = try fs.Directory.create(self.allocator, dir, close_dir);
    errdefer source.deinit(self.io, self.allocator);
    try self.vfs.mount(prefix, source);
}

/// Mounts a zip archive resolved against the asset root.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `path`: absolute path or path relative to the asset root.
pub fn mountZip(self: *AssetManager, prefix: []const u8, path: []const u8) !void {
    const source = try fs.zip.openFromDir(self.io, self.allocator, self.base_dir, path);
    errdefer source.deinit(self.io, self.allocator);
    try self.vfs.mount(prefix, source);
}

/// Mounts a tar.gz archive resolved against the asset root.
///
/// # Arguments
/// - `prefix`: VFS prefix; empty means the root.
/// - `path`: absolute path or path relative to the asset root.
pub fn mountTarGz(self: *AssetManager, prefix: []const u8, path: []const u8) !void {
    const source = try fs.tar_gz.openFromDir(self.io, self.allocator, self.base_dir, path);
    errdefer source.deinit(self.io, self.allocator);
    try self.vfs.mount(prefix, source);
}

/// Registers or replaces the parser for `T`.
///
/// # Arguments
/// - `T`: asset type produced by `loader`.
/// - `loader`: parser context and vtable.
///
/// # Note
/// The manager copies the `vptr`/`vtable` pair. The object behind `vptr` must
/// outlive the manager or the next replacement of this loader.
pub fn registerLoader(self: *AssetManager, comptime T: type, loader: Asset(T)) Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const type_name = @typeName(T);
    const context = try self.allocator.create(Asset(T));
    errdefer self.allocator.destroy(context);
    context.* = loader;

    const new_slot: LoaderSlot = .{
        .type_name = type_name,
        .ctx = context,
        .parse = Adapter(T).parse,
        .destroy = Adapter(T).destroy,
        .destroy_ctx = Adapter(T).destroyContext,
    };

    const result = try self.loaders.getOrPut(self.allocator, type_name);
    if (result.found_existing) {
        result.value_ptr.deinit(self.allocator);
        log.info("replaced loader for {s}", .{type_name});
    } else {
        log.info("registered loader for {s}", .{type_name});
    }
    result.value_ptr.* = new_slot;
}

/// Registers a fallback policy for a type that already has a loader.
///
/// # Arguments
/// - `T`: asset type protected by the fallback.
/// - `fallback`: shared value, factory, or `none`.
///
/// # Note
/// A `value` fallback points at caller-owned memory and must outlive every
/// failed load that uses it. A `factory` fallback is invoked per failure and
/// the returned value is owned by the manager.
pub fn setFallback(self: *AssetManager, comptime T: type, fallback: fallback_mod.Fallback(T)) FallbackError!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const slot = self.loaders.getPtr(@typeName(T)) orelse return error.LoaderNotRegistered;

    switch (fallback) {
        .none => {
            slot.clearFallback(self.allocator);
        },
        .value => |value| {
            slot.clearFallback(self.allocator);
            slot.fallback = .{ .value = @constCast(value) };
        },
        .factory => |factory| {
            const storage = try self.allocator.create(Adapter(T).FallbackStorage);
            storage.* = .{ .factory = factory };
            slot.clearFallback(self.allocator);
            slot.fallback = .{ .factory = .{
                .ctx = storage,
                .invoke = Adapter(T).invokeFallback,
            } };
            slot.fallback_ctx = storage;
            slot.fallback_ctx_destroy = Adapter(T).destroyFallbackContext;
        },
    }
    log.debug("configured fallback for {s}", .{@typeName(T)});
}

/// Replaces the logical-name registry.
///
/// # Arguments
/// - `maps`: logical resource names and their source paths.
///
/// # Note
/// The previous database remains active when this function returns an error.
pub fn setDatabase(self: *AssetManager, maps: []const Registry.Map) Registry.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.registry.setDatabase(maps);
}

/// Loads an asset and returns a reference-counted handle.
///
/// # Arguments
/// - `T`: registered asset type.
/// - `resource`: logical name resolved through the registry.
///
/// # Return
/// A handle that the caller releases with `release`.
///
/// # Note
/// Resources loaded while a scope is active are released automatically when
/// that scope ends. Do not use a scoped handle after its scope ends.
pub fn load(self: *AssetManager, comptime T: type, resource: []const u8) LoadError!Resource(T) {
    self.mutex.lock(self.io) catch |err| return err;
    defer self.mutex.unlock(self.io);
    return self.loadLocked(T, resource, self.current_scope);
}

fn loadLocked(
    self: *AssetManager,
    comptime T: type,
    resource: []const u8,
    scope_id: ?u64,
) LoadError!Resource(T) {
    if (scope_id) |id| {
        if (!self.scopes.contains(id)) return error.ScopeClosed;
    }

    const slot = self.loaders.getPtr(@typeName(T)) orelse {
        log.err("no loader registered for {s}", .{@typeName(T)});
        return error.LoaderNotRegistered;
    };
    const loaded = try self.getOrLoadLocked(T, slot, resource);
    const acquisition = self.acquireLocked(loaded, scope_id) catch |err| {
        if (loaded.created and loaded.entry.refs == 0 and !loaded.entry.cached)
            self.destroyEntryLocked(loaded.entry);
        return err;
    };
    return .{
        .manager = self,
        .acquisition = acquisition,
    };
}

fn loadWithScope(
    self: *AssetManager,
    comptime T: type,
    resource: []const u8,
    scope_id: ?u64,
) LoadError!Resource(T) {
    self.mutex.lock(self.io) catch |err| return err;
    defer self.mutex.unlock(self.io);
    return self.loadLocked(T, resource, scope_id);
}

/// Loads without creating a user handle and caches the value.
///
/// # Arguments
/// - `T`: registered asset type.
/// - `resource`: logical name resolved through the registry.
///
/// # Note
/// The entry stays cached at zero references until `purge` or manager deinit.
pub fn preload(self: *AssetManager, comptime T: type, resource: []const u8) LoadError!void {
    self.mutex.lock(self.io) catch |err| return err;
    defer self.mutex.unlock(self.io);

    const slot = self.loaders.getPtr(@typeName(T)) orelse return error.LoaderNotRegistered;
    const key: EntryKey = .{ .type_name = @typeName(T), .resource = resource };
    if (self.entries.get(key)) |entry| {
        entry.cached = true;
        log.debug("preload hit for '{s}'", .{resource});
        return;
    }

    const loaded = try self.getOrLoadLocked(T, slot, resource);
    loaded.entry.cached = true;
    log.debug("preloaded '{s}' into the cache", .{resource});
}

/// Preloads each resource in `resources`.
///
/// # Arguments
/// - `T`: registered asset type.
/// - `resources`: logical names to cache.
pub fn preloadMany(self: *AssetManager, comptime T: type, resources: []const []const u8) LoadError!void {
    for (resources) |resource| try self.preload(T, resource);
}

/// Removes a cached entry that has no outstanding references.
///
/// # Arguments
/// - `T`: asset type of the cached entry.
/// - `resource`: logical name to remove.
///
/// # Note
/// Returns `error.AssetInUse` when a handle still references the entry.
pub fn purge(self: *AssetManager, comptime T: type, resource: []const u8) LoadError!void {
    self.mutex.lock(self.io) catch |err| return err;
    defer self.mutex.unlock(self.io);

    const key: EntryKey = .{ .type_name = @typeName(T), .resource = resource };
    const entry = self.entries.get(key) orelse return;
    if (entry.refs != 0) return error.AssetInUse;
    self.destroyEntryLocked(entry);
    log.debug("purged cached asset '{s}'", .{resource});
}

/// Starts an asynchronous load.
///
/// # Arguments
/// - `T`: registered asset type.
/// - `resource`: logical name; must stay alive until the future completes.
///
/// # Return
/// A future resolving to a resource handle.
///
/// # Note
/// The current scope is captured at call time. If that scope ends before the
/// task runs, awaiting yields `error.ScopeClosed`.
pub fn loadAsync(
    self: *AssetManager,
    comptime T: type,
    resource: []const u8,
) Io.Future(LoadError!Resource(T)) {
    self.mutex.lockUncancelable(self.io);
    const scope_id = self.current_scope;
    self.mutex.unlock(self.io);
    return self.io.async(AsyncTask(T).load, .{.{
        .manager = self,
        .resource = resource,
        .scope_id = scope_id,
    }});
}

/// Starts an asynchronous preload.
///
/// # Arguments
/// - `T`: registered asset type.
/// - `resource`: logical name; must stay alive until the future completes.
///
/// # Return
/// A future that caches the loaded entry.
pub fn preloadAsync(
    self: *AssetManager,
    comptime T: type,
    resource: []const u8,
) Io.Future(LoadError!void) {
    return self.io.async(AsyncTask(T).preload, .{.{
        .manager = self,
        .resource = resource,
        .scope_id = null,
    }});
}

/// Identifies an asset scope.
pub const Scope = struct {
    /// Unique scope identifier.
    id: u64,
};

/// Starts a nested scope and makes it current.
///
/// # Return
/// A scope identifier for `endScope`.
///
/// # Note
/// Resources loaded while this scope is current are owned by the scope.
pub fn beginScope(self: *AssetManager) Allocator.Error!Scope {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const id = self.next_scope_id;
    self.next_scope_id +%= 1;
    if (self.next_scope_id == 0) self.next_scope_id = 1;

    const parent = self.current_scope;
    try self.scopes.put(self.allocator, id, .{ .parent = parent });
    errdefer _ = self.scopes.remove(id);

    if (parent) |parent_id| {
        if (self.scopes.getPtr(parent_id)) |record| {
            try record.children.append(self.allocator, id);
        }
    }
    self.current_scope = id;
    log.info("entered asset scope {d}", .{id});
    return .{ .id = id };
}

/// Ends a scope, its child scopes, and all still-active acquisitions.
///
/// # Arguments
/// - `scope`: scope returned by `beginScope`.
///
/// # Note
/// Scoped resource handles become invalid after this call.
pub fn endScope(self: *AssetManager, scope: Scope) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const parent = if (self.scopes.get(scope.id)) |record| record.parent else null;
    self.endScopeRecordLocked(scope.id);
    if (self.current_scope) |current| {
        if (!self.scopes.contains(current)) self.current_scope = parent;
    }
    log.info("left asset scope {d}", .{scope.id});
}

/// Returns the number of loaded or cached entries.
pub inline fn entryCount(self: *AssetManager) usize {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.entries.count();
}

/// Returns whether a parser is registered for `T`.
///
/// # Arguments
/// - `T`: asset type to query.
pub inline fn hasLoader(self: *AssetManager, comptime T: type) bool {
    return self.loaders.contains(@typeName(T));
}

/// A reference-counted asset handle.
///
/// # Arguments
/// - `T`: asset type stored by the handle.
///
/// # Return
/// A handle exposing immutable access and release.
///
/// # Note
/// A handle is not copy-safe: call `release` exactly once per successful
/// `load`. Handles acquired in a scope must not be used after that scope
/// ends.
pub fn Resource(comptime T: type) type {
    return struct {
        /// Manager that owns the referenced entry.
        manager: *AssetManager,
        /// Acquisition record tracking this handle.
        acquisition: *Acquisition,

        /// Returns the managed asset value.
        ///
        /// # Return
        /// A pointer valid until the last handle is released or its scope ends.
        pub inline fn get(self: @This()) *const T {
            return @ptrCast(@alignCast(self.acquisition.entry.data));
        }

        /// Returns whether this value came from a fallback policy.
        pub inline fn isFallback(self: @This()) bool {
            return self.acquisition.entry.fallback;
        }

        /// Releases this handle's reference.
        ///
        /// # Note
        /// Call exactly once per successful `load`. Scoped handles are
        /// released by their scope instead.
        pub inline fn release(self: @This()) void {
            self.manager.releaseAcquisition(self.acquisition);
        }
    };
}

const Acquisition = struct {
    entry: *Entry,
    scope_id: ?u64,
    active: bool = true,
};

const Entry = struct {
    resource: []u8,
    type_name: []const u8,
    data: *anyopaque,
    owned: bool,
    destroy: *const fn (*anyopaque, Allocator) void,
    refs: usize = 0,
    cached: bool = false,
    fallback: bool = false,
};

const Loaded = struct {
    entry: *Entry,
    created: bool,
};

const EntryKey = struct {
    type_name: []const u8,
    resource: []const u8,
};

const EntryContext = struct {
    /// Hash function for entry map keys.
    pub fn hash(_: EntryContext, key: EntryKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.type_name);
        hasher.update(&.{0});
        hasher.update(key.resource);
        return hasher.final();
    }

    /// Equality function for entry map keys.
    pub fn eql(_: EntryContext, a: EntryKey, b: EntryKey) bool {
        return std.mem.eql(u8, a.type_name, b.type_name) and
            std.mem.eql(u8, a.resource, b.resource);
    }
};

const EntryMap = std.HashMapUnmanaged(EntryKey, *Entry, EntryContext, 80);

const ErasedFallback = union(enum) {
    none,
    value: *anyopaque,
    factory: struct {
        ctx: *anyopaque,
        invoke: *const fn (
            ctx: *anyopaque,
            allocator: Allocator,
            resource: []const u8,
            failure: Failure,
        ) Allocator.Error!*anyopaque,
    },
};

const LoaderSlot = struct {
    type_name: []const u8,
    ctx: *anyopaque,
    parse: *const fn (*anyopaque, Allocator, []const u8) Allocator.Error!?*anyopaque,
    destroy: *const fn (*anyopaque, Allocator) void,
    destroy_ctx: *const fn (*anyopaque, Allocator) void,
    fallback: ErasedFallback = .none,
    fallback_ctx: ?*anyopaque = null,
    fallback_ctx_destroy: ?*const fn (*anyopaque, Allocator) void = null,

    fn deinit(self: *LoaderSlot, allocator: Allocator) void {
        self.clearFallback(allocator);
        self.destroy_ctx(self.ctx, allocator);
    }

    fn clearFallback(self: *LoaderSlot, allocator: Allocator) void {
        if (self.fallback_ctx) |ctx| {
            if (self.fallback_ctx_destroy) |destroy| destroy(ctx, allocator);
        }
        self.fallback = .none;
        self.fallback_ctx = null;
        self.fallback_ctx_destroy = null;
    }
};

const ScopeRecord = struct {
    parent: ?u64 = null,
    children: std.ArrayListUnmanaged(u64) = .empty,
    acquisitions: std.ArrayListUnmanaged(*Acquisition) = .empty,
};
fn Adapter(comptime T: type) type {
    return struct {
        fn parse(ctx: *anyopaque, allocator: Allocator, bytes: []const u8) Allocator.Error!?*anyopaque {
            const asset: *const Asset(T) = @ptrCast(@alignCast(ctx));
            const value = asset.from(bytes);
            if (comptime isOptional(T)) {
                if (value == null) return null;
            }
            const data = try allocator.create(T);
            data.* = value;
            return data;
        }

        fn destroy(data: *anyopaque, allocator: Allocator) void {
            const value: *T = @ptrCast(@alignCast(data));
            if (comptime isOptional(T)) {
                if (value.*) |*payload| {
                    destroyPayload(@TypeOf(payload.*), payload);
                }
            } else {
                destroyPayload(T, value);
            }
            allocator.destroy(value);
        }

        fn destroyContext(ctx: *anyopaque, allocator: Allocator) void {
            const asset: *Asset(T) = @ptrCast(@alignCast(ctx));
            allocator.destroy(asset);
        }

        fn invokeFallback(
            ctx: *anyopaque,
            allocator: Allocator,
            resource: []const u8,
            failure: Failure,
        ) Allocator.Error!*anyopaque {
            const storage: *const FallbackStorage = @ptrCast(@alignCast(ctx));
            const value = try storage.factory(allocator, resource, failure);
            const data = try allocator.create(T);
            data.* = value;
            return data;
        }

        fn destroyFallbackContext(ctx: *anyopaque, allocator: Allocator) void {
            const storage: *FallbackStorage = @ptrCast(@alignCast(ctx));
            allocator.destroy(storage);
        }

        const FallbackStorage = struct {
            factory: fallback_mod.Fallback(T).Factory,
        };
    };
}

fn isOptional(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => true,
        else => false,
    };
}

fn hasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"opaque" => @hasDecl(T, "deinit"),
        else => false,
    };
}

fn destroyPayload(comptime T: type, value: *T) void {
    if (comptime hasDeinit(T)) value.deinit();
}

fn getOrLoadLocked(
    self: *AssetManager,
    comptime T: type,
    slot: *LoaderSlot,
    resource: []const u8,
) LoadError!Loaded {
    const key: EntryKey = .{ .type_name = @typeName(T), .resource = resource };
    if (self.entries.get(key)) |entry| return .{ .entry = entry, .created = false };

    const path = self.registry.resolve(resource);
    const bytes = self.vfs.read(self.io, self.allocator, path) catch |err| {
        log.warn("failed to read '{s}' from '{s}': {s}", .{
            resource,
            path,
            @errorName(err),
        });
        const failure: Failure = switch (err) {
            error.AssetNotFound => .not_found,
            else => .read_failed,
        };
        const entry = (try self.fallbackLocked(slot, resource, failure)) orelse return err;
        return .{ .entry = entry, .created = true };
    };
    defer self.allocator.free(bytes);

    const maybe_data = Adapter(T).parse(slot.ctx, self.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    const data = maybe_data orelse {
        log.warn("parser rejected asset '{s}'", .{resource});
        const entry = (try self.fallbackLocked(slot, resource, .parse_failed)) orelse
            return error.ParseFailed;
        return .{ .entry = entry, .created = true };
    };
    errdefer Adapter(T).destroy(data, self.allocator);

    const entry = try self.insertEntryLocked(slot, resource, data, true, false);
    return .{ .entry = entry, .created = true };
}

fn fallbackLocked(
    self: *AssetManager,
    slot: *LoaderSlot,
    resource: []const u8,
    failure: Failure,
) LoadError!?*Entry {
    switch (slot.fallback) {
        .none => {
            log.warn("asset '{s}' failed ({s}) and no fallback is configured", .{
                resource,
                @tagName(failure),
            });
            return null;
        },
        .value => |value| {
            log.warn("using fallback value for asset '{s}' ({s})", .{
                resource,
                @tagName(failure),
            });
            const entry = try self.insertEntryLocked(slot, resource, value, false, false);
            entry.fallback = true;
            return entry;
        },
        .factory => |factory| {
            const data = try factory.invoke(factory.ctx, self.allocator, resource, failure);
            errdefer slot.destroy(data, self.allocator);
            log.warn("using generated fallback for asset '{s}' ({s})", .{
                resource,
                @tagName(failure),
            });
            const entry = try self.insertEntryLocked(slot, resource, data, true, false);
            entry.fallback = true;
            return entry;
        },
    }
}

fn insertEntryLocked(
    self: *AssetManager,
    slot: *LoaderSlot,
    resource: []const u8,
    data: *anyopaque,
    owned: bool,
    cached: bool,
) Allocator.Error!*Entry {
    const name = try self.allocator.dupe(u8, resource);
    errdefer self.allocator.free(name);

    const entry = try self.allocator.create(Entry);
    errdefer self.allocator.destroy(entry);
    entry.* = .{
        .resource = name,
        .type_name = slot.type_name,
        .data = data,
        .owned = owned,
        .destroy = slot.destroy,
        .cached = cached,
    };

    const key: EntryKey = .{ .type_name = slot.type_name, .resource = name };
    try self.entries.put(self.allocator, key, entry);
    return entry;
}

fn acquireLocked(self: *AssetManager, loaded: Loaded, scope_id: ?u64) LoadError!*Acquisition {
    const acquisition = try self.allocator.create(Acquisition);
    errdefer self.allocator.destroy(acquisition);
    acquisition.* = .{
        .entry = loaded.entry,
        .scope_id = scope_id,
    };

    if (scope_id) |id| {
        if (self.scopes.getPtr(id)) |record| {
            try record.acquisitions.append(self.allocator, acquisition);
        } else {
            return error.ScopeClosed;
        }
    }

    loaded.entry.refs += 1;
    return acquisition;
}

fn releaseAcquisition(self: *AssetManager, acquisition: *Acquisition) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    if (!acquisition.active) {
        log.warn("attempted to release an already released asset handle", .{});
        return;
    }
    acquisition.active = false;
    self.releaseEntryLocked(acquisition.entry);
    if (acquisition.scope_id == null) self.allocator.destroy(acquisition);
}

fn releaseEntryLocked(self: *AssetManager, entry: *Entry) void {
    if (entry.refs == 0) {
        log.warn("asset '{s}' released with zero references", .{entry.resource});
        return;
    }
    entry.refs -= 1;
    if (entry.refs != 0 or entry.cached) return;
    self.destroyEntryLocked(entry);
}

fn destroyEntryLocked(self: *AssetManager, entry: *Entry) void {
    const key: EntryKey = .{ .type_name = entry.type_name, .resource = entry.resource };
    _ = self.entries.remove(key);
    self.destroyEntryContents(entry);
}

fn destroyEntryContents(self: *AssetManager, entry: *Entry) void {
    if (entry.owned) entry.destroy(entry.data, self.allocator);
    self.allocator.free(entry.resource);
    self.allocator.destroy(entry);
}

fn endScopeRecordLocked(self: *AssetManager, id: u64) void {
    const record = self.scopes.getPtr(id) orelse return;

    while (record.children.pop()) |child| self.endScopeRecordLocked(child);

    for (record.acquisitions.items) |acquisition| {
        if (acquisition.active) {
            acquisition.active = false;
            self.releaseEntryLocked(acquisition.entry);
        }
        self.allocator.destroy(acquisition);
    }
    record.acquisitions.deinit(self.allocator);
    record.children.deinit(self.allocator);
    _ = self.scopes.remove(id);
}

fn AsyncTask(comptime T: type) type {
    return struct {
        const Args = struct {
            manager: *AssetManager,
            resource: []const u8,
            scope_id: ?u64,
        };

        fn load(args: Args) LoadError!Resource(T) {
            return args.manager.loadWithScope(T, args.resource, args.scope_id);
        }

        fn preload(args: Args) LoadError!void {
            return args.manager.preload(T, args.resource);
        }
    };
}

test "manager loads, shares, and releases assets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "texts/hello.txt", .bytes = "hello" },
    });
    try manager.setDatabase(&.{
        .{ .resource = "greeting", .path = "texts/hello.txt" },
    });
    try manager.registerLoader(Text, textLoader());

    const first = try manager.load(Text, "greeting");
    defer first.release();
    try std.testing.expectEqualStrings("hello", first.get().bytes);

    const second = try manager.load(Text, "greeting");
    defer second.release();
    try std.testing.expect(first.get() == second.get());
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());
}

test "manager reports missing assets without a fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{});
    try manager.registerLoader(Text, textLoader());

    try std.testing.expectError(error.AssetNotFound, manager.load(Text, "missing"));
}

test "manager uses a static fallback value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{});
    try manager.registerLoader(Text, textLoader());

    var fallback = Text{ .bytes = @constCast("fallback") };
    try manager.setFallback(Text, .{ .value = &fallback });

    const resource = try manager.load(Text, "missing");
    defer resource.release();
    try std.testing.expect(resource.isFallback());
    try std.testing.expectEqualStrings("fallback", resource.get().bytes);
}

test "manager uses a fallback factory for parse failures" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const OptionalNumber = ?u32;
    const Context = struct {
        fn parse(_: *anyopaque, bytes: []const u8) OptionalNumber {
            if (std.mem.eql(u8, bytes, "bad")) return null;
            return @intCast(bytes.len);
        }
    };

    var context: Context = .{};
    const loader = Asset(OptionalNumber){
        .vptr = &context,
        .vtable = &.{ .from = Context.parse },
    };

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "bad.txt", .bytes = "bad" },
    });
    try manager.registerLoader(OptionalNumber, loader);
    try manager.setFallback(OptionalNumber, .{ .factory = makeFallbackNumber });

    const resource = try manager.load(OptionalNumber, "bad.txt");
    defer resource.release();
    try std.testing.expect(resource.isFallback());
    try std.testing.expectEqual(@as(u32, 42), resource.get().*.?);
}

test "manager keeps shared entries until the last release" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "shared.txt", .bytes = "shared" },
    });
    try manager.registerLoader(Text, textLoader());

    const first = try manager.load(Text, "shared.txt");
    const second = try manager.load(Text, "shared.txt");
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    first.release();
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());
    second.release();
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

test "mountAssets rejects explicit paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try std.testing.expectError(
        error.ExplicitPathNotAllowed,
        manager.mountAssets("", "nested/assets", .directory),
    );
    try std.testing.expectError(
        error.ExplicitPathNotAllowed,
        manager.mountAssets("", "/assets", .zip),
    );
    try std.testing.expectError(
        error.ExplicitPathNotAllowed,
        manager.mountAssets("", "..", .directory),
    );
}

test "mountAssets searches app data after the primary root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_root = try tmp.parent_dir.realPathFileAlloc(io, &tmp.sub_path, allocator);
    defer allocator.free(data_root);

    try tmp.dir.createDirPath(io, "vfassets-test-assets");
    const file = try tmp.dir.createFile(io, "vfassets-test-assets/hello.txt", .{});
    try file.writeStreamingAll(io, "from app data");
    file.close(io);

    var manager: AssetManager = .init(.{
        .allocator = allocator,
        .io = io,
        .root = .cwd,
        .app_data = data_root,
    });
    defer manager.deinit();

    try manager.registerLoader(Text, textLoader());
    try manager.mountAssets("", "vfassets-test-assets", .directory);

    const resource = try manager.load(Text, "hello.txt");
    defer resource.release();
    try std.testing.expectEqualStrings("from app data", resource.get().bytes);
}

test "manager scopes release assets automatically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "a.txt", .bytes = "a" },
        .{ .path = "b.txt", .bytes = "b" },
    });
    try manager.registerLoader(Text, textLoader());

    const scope = try manager.beginScope();
    _ = try manager.load(Text, "a.txt");
    _ = try manager.load(Text, "b.txt");
    try std.testing.expectEqual(@as(usize, 2), manager.entryCount());

    manager.endScope(scope);
    // The handles are invalid after their scope ends.
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

test "nested scopes release only their own assets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "a.txt", .bytes = "a" },
        .{ .path = "b.txt", .bytes = "b" },
    });
    try manager.registerLoader(Text, textLoader());

    const outer = try manager.beginScope();
    _ = try manager.load(Text, "a.txt");

    const inner = try manager.beginScope();
    _ = try manager.load(Text, "b.txt");
    try std.testing.expectEqual(@as(usize, 2), manager.entryCount());

    manager.endScope(inner);
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    manager.endScope(outer);
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

test "manager caches preloaded assets until purged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "cached.txt", .bytes = "cached" },
    });
    try manager.registerLoader(Text, textLoader());

    try manager.preload(Text, "cached.txt");
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    const resource = try manager.load(Text, "cached.txt");
    resource.release();
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    try manager.purge(Text, "cached.txt");
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

test "manager loads asynchronously through std.Io" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "async.txt", .bytes = "async value" },
    });
    try manager.registerLoader(Text, textLoader());

    var future = manager.loadAsync(Text, "async.txt");
    const resource = try future.await(io);
    defer resource.release();
    try std.testing.expectEqualStrings("async value", resource.get().bytes);
}

test "async loads retain the scope they were started in" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var manager: AssetManager = .init(.{ .allocator = allocator, .io = io });
    defer manager.deinit();

    try manager.mountMemory("", &.{
        .{ .path = "async.txt", .bytes = "async value" },
    });
    try manager.registerLoader(Text, textLoader());

    const scope = try manager.beginScope();
    var future = manager.loadAsync(Text, "async.txt");
    _ = try future.await(io);
    try std.testing.expectEqual(@as(usize, 1), manager.entryCount());

    manager.endScope(scope);
    try std.testing.expectEqual(@as(usize, 0), manager.entryCount());
}

const Text = struct {
    bytes: []u8,

    pub fn deinit(self: *Text) void {
        // The fallback static value is never destroyed, but test values use
        // the testing allocator. Only free heap-owned slices.
        if (self.bytes.len != 0) std.testing.allocator.free(self.bytes);
    }
};

fn textLoader() Asset(Text) {
    const Context = struct {
        fn parse(_: *anyopaque, bytes: []const u8) Text {
            return .{ .bytes = std.testing.allocator.dupe(u8, bytes) catch unreachable };
        }
    };
    const Holder = struct {
        var context: Context = .{};
    };
    return .{
        .vptr = &Holder.context,
        .vtable = &.{ .from = Context.parse },
    };
}

fn makeFallbackNumber(allocator: Allocator, resource: []const u8, failure: Failure) Allocator.Error!?u32 {
    _ = allocator;
    _ = resource;
    _ = failure;
    return 42;
}
