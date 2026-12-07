/// Byte stream sources and archive readers.
pub const fs = @import("fs.zig");
/// Typed asset parsers, registries, resources, scopes, and caches.
pub const AssetManager = @import("AssetManager.zig");
/// Translation catalogs and locale-aware message lookup.
pub const i18n = @import("i18n.zig");

test {
    _ = @import("fs/Source.zig");
    _ = @import("fs/Memory.zig");
    _ = @import("fs/Directory.zig");
    _ = @import("fs/Vfs.zig");
    _ = @import("fs/archive/Zip.zig");
    _ = @import("fs/archive/TarGz.zig");
    _ = @import("fs/archive/ZipWriter.zig");
    _ = @import("fs/archive/TarGzWriter.zig");
    _ = @import("AssetManager/Asset.zig");
    _ = @import("AssetManager/Registry.zig");
    _ = @import("AssetManager.zig");
    _ = @import("i18n/Catalog.zig");
    _ = @import("i18n/Locale.zig");
    _ = @import("i18n/Translator.zig");
}
