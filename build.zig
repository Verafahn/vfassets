const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vfassets = b.addModule("vfassets", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_vfassets = b.addTest(.{ .root_module = vfassets });
    const run_test = b.addRunArtifact(test_vfassets);
    const run_test_step = b.step("test", "");
    run_test_step.dependOn(&run_test.step);
}
