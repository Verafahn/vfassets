//! Byte stream access layer.
//!
//! Sources only know how to read bytes. Asset names, parsing, and lifetimes
//! belong to higher layers.
pub const Source = @import("fs/Source.zig");
pub const Memory = @import("fs/Memory.zig");
pub const Directory = @import("fs/Directory.zig");
pub const Vfs = @import("fs/Vfs.zig");
pub const zip = @import("fs/archive/Zip.zig");
pub const tar_gz = @import("fs/archive/TarGz.zig");
pub const zip_writer = @import("fs/archive/ZipWriter.zig");
pub const tar_gz_writer = @import("fs/archive/TarGzWriter.zig");
