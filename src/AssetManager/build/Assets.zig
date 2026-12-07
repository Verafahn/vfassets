//! Build-script helper for packaging an asset directory.
const std = @import("std");
/// Archive or directory format produced by the packer.
pub const Format = @import("Format.zig").Format;

/// Packaging configuration.
pub const Config = struct {
    /// Output format.
    ofmt: Format,
    /// Base name for the packaged output. Defaults to the executable name.
    name: ?[]const u8 = null,
};

/// Adds a run step that packs `lazy_path` and installs the result next to the
/// executable in the build's `bin` directory.
///
/// # Arguments
/// - `b`: build graph.
/// - `exe`: executable whose name seeds the default output name.
/// - `lazy_path`: source asset directory to package.
/// - `cfg`: output format and optional base name.
///
/// # Return
/// The packer run step, suitable as a custom-step dependency.
///
/// # Note
/// The output is registered with the default install step automatically.
pub fn package(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    lazy_path: std.Build.LazyPath,
    cfg: Config,
) *std.Build.Step {
    const base_name = cfg.name orelse exe.name;

    const pack_module = b.createModule(.{
        .root_source_file = b.path("src/pack.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    const pack_exe = b.addExecutable(.{
        .name = "vfassets-pack",
        .root_module = pack_module,
    });

    const run = b.addRunArtifact(pack_exe);
    run.addArg("--format");
    run.addArg(cfg.ofmt.cliName());
    run.addArg("--output");

    if (cfg.ofmt == .dir) {
        const output = run.addOutputDirectoryArg(base_name);
        const install = b.addInstallDirectory(.{
            .source_dir = output,
            .install_dir = .bin,
            .install_subdir = base_name,
        });
        b.getInstallStep().dependOn(&install.step);
    } else {
        const file_name = b.fmt("{s}{s}", .{ base_name, cfg.ofmt.extension() });
        const output = run.addOutputFileArg(file_name);
        const install = b.addInstallFileWithDir(output, .bin, file_name);
        b.getInstallStep().dependOn(&install.step);
    }

    run.addArg("--input");
    run.addDirectoryArg(lazy_path);
    run.step.dependOn(&exe.step);
    return &run.step;
}
