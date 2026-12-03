const std = @import("std");

pub const Config = struct {
    ofmt: Format,

    pub const Format = enum {
        dir,
        zip,
        tar_gz,
        tar_xz,
        // ...
    };
};

pub fn package(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    lazy_path: std.Build.LazyPath,
    cfg: Config,
) *std.Build.Step {
    const target = exe.getEmittedBinDirectory();
    _ = .{ b, lazy_path, cfg, target };
}
