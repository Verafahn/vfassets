const std = @import("std");
const builtin = @import("builtin");
const vfassets = @import("vfassets");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Text = struct {
    allocator: Allocator,
    bytes: []u8,

    pub fn deinit(self: *Text) void {
        self.allocator.free(self.bytes);
    }
};

const TextParserContext = struct {
    allocator: Allocator,

    fn parse(ctx: *anyopaque, bytes: []const u8) Text {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return .{
            .allocator = self.allocator,
            .bytes = self.allocator.dupe(u8, bytes) catch @panic("out of memory"),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var manager = try initManager(allocator, io);
    defer manager.deinit();

    var parser_context = TextParserContext{ .allocator = allocator };
    try manager.registerLoader(Text, .{
        .vptr = &parser_context,
        .vtable = &.{ .from = TextParserContext.parse },
    });
    try manager.setDatabase(&.{
        .{ .resource = "demo.message", .path = "texts/hello.txt" },
    });

    const scope = try manager.beginScope();
    defer manager.endScope(scope);

    const message = try manager.load(Text, "demo.message");

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(Io.File.stdout(), io, &stdout_buffer);
    const writer = &stdout_writer.interface;
    try writer.print("asset: {s}\n", .{std.mem.trimEnd(u8, message.get().bytes, "\r\n")});
    try writer.flush();
}

fn initManager(allocator: Allocator, io: Io) !vfassets.AssetManager {
    const root: vfassets.AssetManager.Root = if (builtin.mode == .debug)
        .{ .filesystem = .{
            .path = "examples/assets",
            .container = .directory,
        } }
    else blk: {
        const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
        const archive_path = try std.fs.path.join(allocator, &.{ exe_dir, "assets.tar.gz" });
        break :blk .{ .filesystem = .{
            .path = archive_path,
            .container = .tar_gz,
        } };
    };

    return vfassets.AssetManager.init(.{
        .allocator = allocator,
        .io = io,
        .root = root,
    });
}
