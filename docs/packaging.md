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

All example content lives under `examples/`. The demo selects its asset root
from `builtin.mode`:

- Debug: mounts `examples/assets` as a directory relative to the build working
  directory.
- Release modes: mount `assets.tar.gz` next to the executable.

```sh
zig build run
zig build run -Doptimize=ReleaseFast
zig build install -Doptimize=ReleaseFast
./zig-out/bin/vfassets-demo --locale en
```

Release demo runs expect the default `tar_gz` package format installed beside
the executable. The demo does not accept asset paths; the application chooses
and passes a typed root to `AssetManager.init`.
