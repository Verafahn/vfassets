# Asset management

## Asset root

`AssetManager.Config.root` is required. The root is either:

- `filesystem`: a path plus an explicit `Container` type.
- `source`: an already-created byte source, useful for embedded content and
  tests.

A typical application chooses the root from its build mode:

```zig
const root: vfassets.AssetManager.Root = if (builtin.mode == .debug)
    .{ .filesystem = .{ .path = "assets", .container = .directory } }
else
    .{ .filesystem = .{ .path = "assets.tar.gz", .container = .tar_gz } };

var manager = try vfassets.AssetManager.init(.{
    .allocator = allocator,
    .io = io,
    .root = root,
});
defer manager.deinit();
```

Relative filesystem paths resolve against the current working directory;
absolute paths are used directly. The container is explicit, so suffixes are
never interpreted. `init` mounts the root at the empty VFS prefix.

Additional sources can be mounted with `mount`, `mountMemory`,
`mountDirectory`, `mountZip`, `mountTarGz`, or `mountAssetDirectory`. The
path-based helpers resolve relative paths against the current working
directory.

## Sources

A source returns owned bytes for a path. The manager ships with:

- `fs.Directory`: reads files through `std.Io` from an open directory.
- `fs.Memory`: owns copies of embedded entries.
- `fs.zip`: reads stored or deflated zip entries, verifies CRC-32, and rejects
  unsafe entry names.
- `fs.tar_gz`: decompresses a gzip stream and indexes tar files.
- `fs.Vfs`: mounts sources at prefixes and resolves the longest matching
  prefix.

Mounting transfers source ownership to the manager. `init` mounts the root at
the empty prefix; `mountDirectory` accepts an already-open `Io.Dir`, while
`mountAssetDirectory` opens a path against the current working directory.

## Registry

`AssetManager.Registry` maps logical resource names to byte source paths:

```zig
try manager.setDatabase(&.{
    .{ .resource = "player.texture", .path = "textures/player.png" },
    .{ .resource = "ui.font", .path = "fonts/ui.ttf" },
});
```

Unmapped names resolve to themselves. `setDatabase` replaces the database
atomically; `register` updates a single mapping. The registry is intentionally
separate from VFS mount prefixes: the registry names assets for callers, while
VFS prefixes select the byte source.

## Parsers

Register one parser per asset type:

```zig
try manager.registerLoader(Texture, .{
    .vptr = &parser_context,
    .vtable = &.{ .from = parseTexture },
});
```

The manager copies the `vptr`/`vtable` pair. The object behind `vptr` is owned
by the caller and must outlive the manager or the next replacement of that
loader. A parser returns `T`; if `T` is an optional type, returning `null`
signals a parse failure and enables fallback handling.

The manager calls `T.deinit()` when an owned value is destroyed, if `T`
declares that method. Fallback values supplied by pointer are not destroyed by
the manager.

## Resources and scopes

`load(T, name)` returns `Resource(T)`. Call `release` exactly once per handle;
handles are not copy-safe. Resources loaded while a scope is active belong to
that scope:

```zig
const scope = try manager.beginScope();
defer manager.endScope(scope);

const texture = try manager.load(Texture, "player.texture");
```

Ending a nested scope releases only its own acquisitions. The scope owns
scoped handles, so do not release a scoped handle manually and do not use it
after the scope ends.

## Preloading and asynchronous loads

`preload` stores an entry at zero user references. It remains cached until
`purge` or manager deinit. `preloadMany` preloads a list, and `preloadAsync`
runs a preload on the `std.Io` executor.

`loadAsync` captures the current scope when it is started. The future must be
awaited or canceled. If the captured scope ends first, awaiting returns
`error.ScopeClosed`.

## Fallbacks

Fallbacks are configured per type:

```zig
try manager.setFallback(Texture, .{ .value = &missing_texture });
try manager.setFallback(Texture, .{ .factory = makeErrorTexture });
```

- `value` points at a shared caller-owned instance. It must outlive failed
  loads that use it.
- `factory` runs for each failure and returns a manager-owned value.
- Failures identify `not_found`, `read_failed`, or `parse_failed`.

Fallback callbacks run while the manager lock is held. Do not call back into
the same manager from a fallback callback.

## Lifetimes

- The manager must outlive resources, scopes, and translators created from it.
- A translator's catalogs may be scoped; deinitialize the translator before the
  scope ends in that case.
- `AssetManager.deinit` invalidates all outstanding handles.
