# Architecture

`vfassets` is organized bottom-up. Higher layers depend on lower layers only;
the root module re-exports the three public module trees.

```
src/root.zig
├── src/fs.zig
│   ├── fs/Source.zig          type-erased byte source
│   ├── fs/Memory.zig          in-memory source
│   ├── fs/Directory.zig       std.Io directory source
│   ├── fs/Vfs.zig             prefix-based source multiplexer
│   └── fs/archive/            zip and tar.gz readers/writers
├── src/AssetManager.zig
│   ├── AssetManager/Asset.zig     parser vtable
│   ├── AssetManager/Registry.zig  logical name -> path map
│   ├── AssetManager/Fallback.zig  per-type fallback policies
│   └── AssetManager/build/        build-script packaging helper
└── src/i18n.zig
    ├── i18n/Catalog.zig       translation catalog parser
    ├── i18n/Locale.zig        locale tag helpers
    └── i18n/Translator.zig    catalog asset loader and message formatter
```

## Layers

1. **Byte sources** (`fs`): open a path and return an owned byte buffer. All
   file system calls use `std.Io`. Sources do not parse asset data and do not
   know about resource names or reference counts.
2. **Parsers** (`AssetManager/Asset.zig`): `Asset(T)` receives bytes and
   returns a `T`. The manager stores the returned value and calls `deinit` on
   it when the resource is destroyed.
3. **Management** (`AssetManager.zig`): maps logical names to source paths,
   registers parsers, keeps reference counts and scopes, caches preloads, and
   applies fallback policies.
4. **Localization** (`i18n`): uses the asset manager to load translation
   catalogs, then resolves messages through a locale fallback chain.
5. **Packaging** (`pack.zig` and `AssetManager/build`): build-time tools write
   a source directory into `dir`, `zip`, `tar`, or `tar.gz` containers.

## Boundaries

- `AssetManager` may import `fs`; `fs` never imports `AssetManager`.
- `i18n` may import `AssetManager`; `AssetManager` never imports `i18n`.
- The packer imports lower-level writers but is not imported by the library
  modules.
- Parsers are registered by callers; the library does not depend on concrete
  asset formats.

## Logging

Each module defines a scoped logger alias and uses it throughout the file:

```zig
const log = std.log.scoped(.@"vfassets:fs:zip");
```

Scopes use the `vfassets` prefix, followed by `fs`, `asset`, `i18n`, or
`pack` components. Zig 0.17.1 exposes scoped logging as `std.log.scoped`.
