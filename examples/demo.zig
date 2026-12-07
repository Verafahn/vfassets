const std = @import("std");
const vfassets = @import("vfassets");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.@"vfassets:demo");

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
    const args = try init.minimal.args.toSlice(allocator);

    var assets_name: ?[]const u8 = null;
    var assets_container: ?vfassets.AssetManager.Container = null;
    var locale: []const u8 = "en";

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--assets")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            assets_name = args[index];
        } else if (std.mem.eql(u8, arg, "--assets-type")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            assets_container = vfassets.AssetManager.Container.parse(args[index]) orelse {
                log.err("unknown asset container '{s}'", .{args[index]});
                return error.InvalidArguments;
            };
        } else if (std.mem.eql(u8, arg, "--locale")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            locale = args[index];
        } else {
            log.err("unknown argument '{s}'", .{arg});
            return error.InvalidArguments;
        }
    }

    var manager: vfassets.AssetManager = .init(.{
        .allocator = allocator,
        .io = io,
    });
    defer manager.deinit();

    if (assets_name != null or assets_container != null) {
        const name = assets_name orelse return error.InvalidArguments;
        const container = assets_container orelse return error.InvalidArguments;
        try manager.mountAssets("", name, container);
    } else if (!try mountDefaultAssets(&manager)) {
        log.err("no assets directory or archive found in the executable or app data roots", .{});
        return error.AssetsNotFound;
    }

    var parser_context = TextParserContext{ .allocator = allocator };
    try manager.registerLoader(Text, .{
        .vptr = &parser_context,
        .vtable = &.{ .from = TextParserContext.parse },
    });
    try manager.setDatabase(&.{
        .{ .resource = "demo.message", .path = "texts/hello.txt" },
        .{ .resource = "locale.en", .path = "locales/en.txt" },
        .{ .resource = "locale.zh", .path = "locales/zh.txt" },
    });

    const scope = try manager.beginScope();
    defer manager.endScope(scope);

    const message = try manager.load(Text, "demo.message");

    var translator = try vfassets.i18n.Translator.init(&manager, .{ .fallback = "en" });
    defer translator.deinit();
    try translator.loadCatalog("en", "locale.en");
    try translator.loadCatalog("zh", "locale.zh");

    const greeting = try translator.translate(locale, "greeting", .{"Virtual File Assets"});
    defer allocator.free(greeting);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(Io.File.stdout(), io, &stdout_buffer);
    const writer = &stdout_writer.interface;
    try writer.print("asset: {s}\n", .{std.mem.trimEnd(u8, message.get().bytes, "\r\n")});
    try writer.print("i18n: {s}\n", .{greeting});
    try writer.flush();
}

fn mountDefaultAssets(manager: *vfassets.AssetManager) !bool {
    const Candidate = struct {
        name: []const u8,
        container: vfassets.AssetManager.Container,
    };
    const candidates = [_]Candidate{
        .{ .name = "assets.tar.gz", .container = .tar_gz },
        .{ .name = "assets.zip", .container = .zip },
        .{ .name = "assets", .container = .directory },
    };

    for (candidates) |candidate| {
        manager.mountAssets("", candidate.name, candidate.container) catch |err| switch (err) {
            error.AssetNotFound => continue,
            else => return err,
        };
        log.info("mounted asset container '{s}'", .{candidate.name});
        return true;
    }
    return false;
}
