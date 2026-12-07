# vfassets

`vfassets` is an asset pipeline and internationalization toolkit for Zig
0.17.1. Byte streams are read through `std.Io`, parsers are registered per
asset type, and translation catalogs are ordinary managed assets.

## Quick start

```zig
const std = @import("std");
const vfassets = @import("vfassets");

const Text = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    pub fn deinit(self: *Text) void {
        self.allocator.free(self.bytes);
    }
};

const Parser = struct {
    allocator: std.mem.Allocator,

    fn parse(ctx: *anyopaque, bytes: []const u8) Text {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return .{
            .allocator = self.allocator,
            .bytes = self.allocator.dupe(u8, bytes) catch @panic("OOM"),
        };
    }
};

fn loadMessage(gpa: std.mem.Allocator, io: std.Io) !void {
    var parser_context: Parser = .{ .allocator = gpa };
    var manager = try vfassets.AssetManager.init(.{
        .allocator = gpa,
        .io = io,
        // Applications choose the root from their build mode.
        .root = .{ .filesystem = .{
            .path = "assets",
            .container = .directory,
        } },
    });
    defer manager.deinit();

    try manager.setDatabase(&.{
        .{ .resource = "demo.message", .path = "texts/hello.txt" },
    });
    try manager.registerLoader(Text, .{
        .vptr = &parser_context,
        .vtable = &.{ .from = Parser.parse },
    });

    const message = try manager.load(Text, "demo.message");
    defer message.release();
    _ = message.get().bytes;
}
```

## Usage

- **Assets**: pass a typed root to `AssetManager.init`; map logical names
  through the registry; register `Asset(T)` parsers; release `Resource(T)`
  handles or let a scope release them.
- **Localization**: load catalogs as assets and translate with locale fallback.
- **Packaging**: call `Assets.package` from `build.zig` to install a packaged
  asset directory next to the executable.

Detailed guides:

- [Architecture](docs/architecture.md)
- [Asset management](docs/assets.md)
- [Internationalization](docs/i18n.md)
- [Build packaging](docs/packaging.md)

## Build

```sh
zig build test
zig build run
zig build package -Dassets-format=zip
```
