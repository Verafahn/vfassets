//! Byte stream access layer.
//!
//! Sources only know how to read bytes. Asset names, parsing, and lifetimes
//! belong to higher layers.
/// Type-erased byte source interface.
pub const Source = @import("fs/Source.zig");
/// In-memory byte source.
pub const Memory = @import("fs/Memory.zig");
/// Directory-backed byte source using `std.Io`.
pub const Directory = @import("fs/Directory.zig");
/// Prefix-based source multiplexer.
pub const Vfs = @import("fs/Vfs.zig");
/// Zip archive reader.
pub const zip = @import("fs/archive/Zip.zig");
/// Gzip-compressed tar archive reader.
pub const tar_gz = @import("fs/archive/TarGz.zig");
/// Zip archive writer used by the build packer.
pub const zip_writer = @import("fs/archive/ZipWriter.zig");
/// Tar and tar.gz writers used by the build packer.
pub const tar_gz_writer = @import("fs/archive/TarGzWriter.zig");
