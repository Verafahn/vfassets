# Asset management

## Asset root

`AssetManager.mountAssets` loads a named external container in this order:

1. The executable directory (default primary root).
2. The system application data directory.

`Config.root = .cwd` changes the primary root; the application data root is
still searched second. The application data root can be overridden with
`Config.app_data`; otherwise it is resolved from `APPDATA` on Windows,
`XDG_DATA_HOME` or `~/.local/share` on Linux, and
`~/Library/Application Support` on macOS.

`mountAssets` rejects explicit paths. Pass a plain file or directory name and
an explicit `Container` value:

```zig
// The container type is explicit; the suffix is not inspected.
try manager.mountAssets("", "assets.tar.gz", .tar_gz);
try manager.mountAssets("", "assets", .directory);
```

Use `mountDirectory` with an opened directory, or `mountZip` / `mountTarGz`
with an explicit path, when the path is intentionally supplied by the caller.
These explicit APIs still resolve relative paths against the primary root.

## Sources

A source returns owned bytes for a path. The manager ships with:

- `fs.Directory`: reads files through `std.Io` from an open directory.
- `fs.Memory`: owns copies of embedded entries.
- `fs.zip`: reads stored or deflated zip entries, verifies CRC-32, and rejects
  unsafe entry names.
- `fs.tar_gz`: decompresses a gzip stream and indexes tar files.
- `fs.Vfs`: mounts sources at prefixes and resolves the longest matching
  prefix.

Mounting transfers source ownership to the manager. `mountDirectory` accepts an
already-open `Io.Dir`; `mountAssetDirectory` opens a path against the primary
root. `mountAssets` searches the primary and application data roots by name.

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
