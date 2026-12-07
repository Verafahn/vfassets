pub const fs = @import("fs.zig");
pub const AssetManager = @import("AssetManager.zig");

test {
    _ = @import("fs/Source.zig");
    _ = @import("fs/Memory.zig");
    _ = @import("fs/Directory.zig");
    _ = @import("fs/Vfs.zig");
    _ = @import("fs/archive/Zip.zig");
    _ = @import("fs/archive/TarGz.zig");
    _ = @import("AssetManager/Asset.zig");
    _ = @import("AssetManager/Registry.zig");
    _ = @import("AssetManager.zig");
}
