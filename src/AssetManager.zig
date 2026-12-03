const Io = @import("std").Io;
const Future = @import("std").Io.Future;
const AssetManager = @This();
const Assets = @import("AssetManager/build/Assets.zig");

pub const Config = struct {
    io: Io,
    root: [:0]const u8,
    ifmt: Assets.Config.Format,
};

pub fn init(cfg: Config) AssetManager {
    _ = cfg;
}

pub fn deinit(self: *AssetManager) void {
    _ = self;
}

pub fn registerBackend(self: *AssetManager) void {
    _ = self;
}

pub fn Loader(comptime Asset: type) type {
    return struct {
        ctx: *anyopaque,
        loader: *const fn (*anyopaque, data: []const u8) Asset,
    };
}

pub fn registerLoader(
    self: *AssetManager,
    comptime Asset: type,
    loader: Loader(Asset),
) void {
    _ = self;
    _ = loader;
}

pub const Map = struct {
    resource: [:0]const u8,
    path: [:0]const u8,
};

pub fn setDatabase(self: *AssetManager, db: []const Map) void {
    _ = self;
    _ = db;
}

pub fn Resource(comptime Asset: type) type {
    _ = Asset;
    return struct {
        const Self = @This();
        // TODO
        manager: *AssetManager,

        pub fn release(self: Self) void {
            _ = self;
        }
    };
}

pub fn load(
    self: *AssetManager,
    comptime Asset: type,
    resource: [:0]const u8,
) Resource(Asset) {
    _ = self;
    _ = resource;
}

pub fn loadAsync(
    self: *AssetManager,
    comptime Asset: type,
    resource: [:0]const u8,
) Future(Resource(Asset)) {
    _ = self;
    _ = resource;
}
