const std = @import("std");
const Assets = @import("src/AssetManager/build/Assets.zig");
/// Packs an asset directory next to an executable.
pub const package = Assets.package;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vfassets = b.addModule("vfassets", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.isRoot()) {
        const test_vfassets = b.addTest(.{ .root_module = vfassets });
        const run_test = b.addRunArtifact(test_vfassets);
        const run_test_step = b.step("test", "");
        run_test_step.dependOn(&run_test.step);

        const demo_module = b.createModule(.{
            .root_source_file = b.path("examples/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{
                .name = "vfassets",
                .module = vfassets,
            }},
        });
        const demo = b.addExecutable(.{
            .name = "vfassets-demo",
            .root_module = demo_module,
        });
        b.installArtifact(demo);

        const run_demo = b.addRunArtifact(demo);
        run_demo.addArg("--assets");
        run_demo.addDirectoryArg2(b.path("examples/assets"), .{ .make_absolute = true });
        const run_demo_step = b.step("run", "Run the asset manager demo");
        run_demo_step.dependOn(&run_demo.step);
        run_demo.step.dependOn(b.getInstallStep());

        const format_name = b.option(
            []const u8,
            "assets-format",
            "Demo asset package format: dir, zip, tar, tar_gz",
        ) orelse "tar_gz";
        const assets_format = Assets.Format.parse(format_name) orelse
            @panic("invalid -Dassets-format; expected dir, zip, tar, or tar_gz");

        const package_run = Assets.package(b, demo, b.path("examples/assets"), .{
            .ofmt = assets_format,
            .name = "assets",
        });
        const package_step = b.step("package", "Package the demo asset directory");
        package_step.dependOn(package_run);
        package_step.dependOn(b.getInstallStep());
    }
}
