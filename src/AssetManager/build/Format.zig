//! Asset package formats shared by the build helper and the pack tool.
const std = @import("std");

/// Supported package output formats.
pub const Format = enum {
    /// Plain directory tree.
    dir,
    /// Deflate-compressed zip archive.
    zip,
    /// Uncompressed POSIX tar archive.
    tar,
    /// Gzip-compressed POSIX tar archive.
    tar_gz,

    /// Parses a format name accepted on the command line.
    ///
    /// # Arguments
    /// - `name`: format name; `tar.gz` is accepted as an alias for `tar_gz`.
    ///
    /// # Return
    /// The matching format, or `null` for an unknown name.
    pub fn parse(name: []const u8) ?Format {
        if (std.mem.eql(u8, name, "tar.gz")) return .tar_gz;
        return std.meta.stringToEnum(Format, name);
    }

    /// Returns the format name used by the packer command line.
    pub fn cliName(self: Format) []const u8 {
        return @tagName(self);
    }

    /// Returns the output file extension, or an empty slice for directories.
    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .dir => "",
            .zip => ".zip",
            .tar => ".tar",
            .tar_gz => ".tar.gz",
        };
    }
};
