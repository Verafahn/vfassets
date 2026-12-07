# Build packaging

`AssetManager/build/Assets.zig` provides a build-script helper that packages an
asset directory and installs the result next to the executable.

```zig
const Assets = @import("src/AssetManager/build/Assets.zig");

const package_run = Assets.package(b, exe, b.path("examples/assets"), .{
    .ofmt = .zip,       // .dir, .zip, .tar, .tar_gz
    .name = "assets",   // defaults to exe.name
});
```

`Assets.package` compiles `src/pack.zig` for the host, runs it with the input
directory, and registers the output with the install step. The returned step
can be added as a dependency of a custom build step.

## Formats

- `dir`: copies the tree into `zig-out/bin/<name>/`.
- `zip`: deflate-compressed entries with CRC-32 and a classic zip index.
- `tar`: POSIX tar with reproducible timestamps.
- `tar.gz`: the tar output compressed with gzip.

Input files are sorted by archive path before writing, so archive ordering is
stable across builds. Symlinks and empty directories are not preserved.

## Packer command

The helper invokes:

```sh
zig build-exe src/pack.zig
vfassets-pack --format <format> --output <path> --input <dir>
```

The command can also be run manually by building `src/pack.zig` directly. The
output path for `dir` is a directory; for archive formats it is a file.

## Demo

All example content lives under `examples/`:

```sh
zig build run
zig build install
./zig-out/bin/vfassets-demo --locale en
```

With no `--assets` argument the demo searches the executable directory and
application data roots for `assets.tar.gz`, `assets.zip`, then `assets/` with
explicit container types. When specifying an asset name, also pass its type:

```sh
./zig-out/bin/vfassets-demo --assets assets --assets-type directory
./zig-out/bin/vfassets-demo --assets assets.zip --assets-type zip
```

Explicit paths are rejected by `mountAssets`; use the explicit mount APIs from
library code when a caller-provided path is required.
