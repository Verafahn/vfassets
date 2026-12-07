# vfassets

`vfassets` is a small asset pipeline and i18n toolkit for Zig 0.17.1. It is
split into layers so each piece can be replaced or tested independently.

## Layers

```
byte sources      src/fs.zig          std.Io directory / memory / VFS / zip / tar.gz
parsers           src/AssetManager    Asset(T), Registry, Resource(T), scopes, caches
localization      src/i18n.zig        Catalog, Locale, Translator
build packaging   src/AssetManager/build/Assets.zig + src/pack.zig
```

* Byte sources only produce owned byte buffers. Every file-system operation
  goes through `std.Io`.
* `Asset(T)` is the parser interface. Parsers are registered per type and can
  be replaced.
* `AssetManager` owns logical resources, reference counts, scopes, cached
  preloads, and fallback policies.
* `i18n.Translator` loads locale catalogs as ordinary assets through the
  manager, so catalogs work from directories, zip files, and tar.gz files.
* The build helper packages an asset directory into `dir`, `zip`, `tar`, or
  `tar.gz`.

## Quick start

```zig
const std = @import("std");
const vfassets = @import("vfassets");

const Texture = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: *Texture) void {
        self.allocator.free(self.pixels);
    }
};

const TextureParser = struct {
    allocator: std.mem.Allocator,

    fn parse(ctx: *anyopaque, bytes: []const u8) Texture {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        // Parse `bytes` into a Texture here.
        return .{
            .allocator = self.allocator,
            .width = 0,
            .height = 0,
            .pixels = self.allocator.dupe(u8, bytes) catch @panic("OOM"),
        };
    }
};

var manager = vfassets.AssetManager.init(.{
    .allocator = gpa,
    .io = io,
});
defer manager.deinit();

const asset_dir = try std.Io.Dir.cwd().openDir(io, "assets", .{});
try manager.mountDirectory("", asset_dir, true);

try manager.setDatabase(&.{
    .{ .resource = "player.texture", .path = "textures/player.png" },
});
try manager.registerLoader(Texture, .{
    .vptr = &parser_context,
    .vtable = &.{ .from = TextureParser.parse },
});

const texture = try manager.load(Texture, "player.texture");
defer texture.release();
```

`parse` context memory belongs to the caller and must outlive the manager.
`AssetManager` copies the `vptr`/`vtable` pair, not the pointed-to context.

### Fallbacks

Return `?T` from a parser to signal a parse failure. Missing, unreadable, and
rejected assets can be handled by a shared value or a factory:

```zig
const fallback = &default_texture;
try manager.setFallback(Texture, .{ .value = fallback });
try manager.setFallback(Texture, .{
    .factory = make_error_texture,
});
```

Fallback callbacks run while the manager lock is held; do not re-enter the
manager from a fallback factory.

### Scopes

Resources loaded while a scope is active are released when the scope ends.
Nested scopes release only their own acquisitions.

```zig
const scope = try manager.beginScope();
defer manager.endScope(scope);

const texture = try manager.load(Texture, "player.texture");
```

Do not use a scoped handle after its scope has ended. Handles stay valid only
while the manager and their scope are alive.

### Preloading

```zig
try manager.preload(Texture, "ui/background");
try manager.preloadMany(Texture, &.{ "ui/button", "ui/panel" });

var future = manager.loadAsync(Texture, "ui/icon");
const icon = try future.await(manager.io);
defer icon.release();
```

The cache keeps preloaded entries at zero references until `purge` or manager
deinit. `loadAsync` captures the current scope when it starts; if that scope
ends first, awaiting returns `error.ScopeClosed`.

## i18n

```zig
var translator = try vfassets.i18n.Translator.init(&manager, .{
    .fallback = "en",
    .missing = .key,
});
defer translator.deinit();

try translator.loadCatalog("en", "locale.en");
try translator.loadCatalog("zh", "locale.zh");

const text = try translator.translate("zh-Hans-CN", "greeting", .{"world"});
defer manager.allocator.free(text);
```

Catalog format:

```ini
# comments start with # or ;
greeting = Hello, {0}!
welcome = Welcome, {name}!
quoted = "escaped\nvalues"
```

Placeholders accept positional indexes (`{0}`), named struct fields (`{name}`),
and auto indexes (`{}`). `{{` and `}}` are literal braces. Locale tags are
compared case-insensitively and `_` is treated like `-`; parent tags and the
configured fallback locale are tried in order.

## Build packaging

In `build.zig`:

```zig
const Assets = @import("src/AssetManager/build/Assets.zig");

const package_run = Assets.package(b, exe, b.path("assets"), .{
    .ofmt = .zip,          // .dir, .zip, .tar, .tar_gz
    .name = "assets",      // defaults to exe.name
});
```

The packaged output is installed next to the executable in `zig-out/bin`.
The helper builds `src/pack.zig` for the host and invokes it with the input
directory; file ordering is deterministic.

This repository wires the helper into `zig build` and demonstrates runtime
loading from all supported containers:

```sh
zig build test
zig build run
zig build package -Dassets-format=zip
./zig-out/bin/vfassets-demo --assets zig-out/bin/assets.zip --locale en
```

## Logging

Every module uses a scoped logger alias, for example:

```zig
const log = std.log.scoped(.@"vfassets:fs:zip");
```

Zig 0.17.1 exposes scoped logging as `std.log.scoped`; the logger names include
`vfassets`, `vfassets:fs:*`, `vfassets:asset`, `vfassets:i18n:*`, and
`vfassets:pack`.
