//! Asset package formats shared by the build helper and the pack tool.
const std = @import("std");

pub const Format = enum {
    dir,
    zip,
    tar,
    tar_gz,

    pub fn parse(name: []const u8) ?Format {
        if (std.mem.eql(u8, name, "tar.gz")) return .tar_gz;
        return std.meta.stringToEnum(Format, name);
    }

    pub fn cliName(self: Format) []const u8 {
        return @tagName(self);
    }

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .dir => "",
            .zip => ".zip",
            .tar => ".tar",
            .tar_gz => ".tar.gz",
        };
    }
};
