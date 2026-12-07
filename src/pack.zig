//! Build-time asset packer.
//!
//! Usage:
//!   vfassets-pack --format <dir|zip|tar|tar_gz> --output <path> --input <dir>
//!
//! Input files are sorted by archive path so repeated builds are reproducible.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Format = @import("AssetManager/build/Format.zig").Format;
const Entry = @import("fs/archive/Input.zig").Entry;
const zip_writer = @import("fs/archive/ZipWriter.zig");
const tar_gz_writer = @import("fs/archive/TarGzWriter.zig");

const log = std.log.scoped(.@"vfassets:pack");

const usage =
    \\usage: vfassets-pack --format <dir|zip|tar|tar_gz> --output <path> --input <dir>
    \\
;

/// Runs the asset packer with command-line arguments from `init`.
///
/// # Arguments
/// - `init`: process arguments, arena allocator, and I/O implementation.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const options = parseArgs(args) catch |err| {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return err;
    } orelse {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return;
    };

    run(init.io, arena, options) catch |err| {
        log.err("packing failed: {s}", .{@errorName(err)});
        return err;
    };
}

const Options = struct {
    format: Format,
    input: []const u8,
    output: []const u8,
};

fn parseArgs(args: []const []const u8) error{InvalidArguments}!?Options {
    var format: ?Format = null;
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return null;

        if (std.mem.eql(u8, arg, "--format")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            format = Format.parse(args[index]) orelse {
                log.err("unknown package format '{s}'", .{args[index]});
                return error.InvalidArguments;
            };
        } else if (std.mem.eql(u8, arg, "--input")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            input = args[index];
        } else if (std.mem.eql(u8, arg, "--output")) {
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
            output = args[index];
        } else {
            log.err("unknown argument '{s}'", .{arg});
            return error.InvalidArguments;
        }
    }

    return .{
        .format = format orelse return error.InvalidArguments,
        .input = input orelse return error.InvalidArguments,
        .output = output orelse return error.InvalidArguments,
    };
}

fn run(io: Io, allocator: Allocator, options: Options) !void {
    const entries = try collectFiles(io, allocator, options.input);
    defer freeEntries(allocator, entries);

    switch (options.format) {
        .dir => try copyDirectory(io, allocator, options.output, entries),
        .zip => {
            const bytes = try zip_writer.write(allocator, entries);
            defer allocator.free(bytes);
            try writeFileAll(io, options.output, bytes);
        },
        .tar => {
            const bytes = try tar_gz_writer.tar(allocator, entries);
            defer allocator.free(bytes);
            try writeFileAll(io, options.output, bytes);
        },
        .tar_gz => {
            const bytes = try tar_gz_writer.tarGz(allocator, entries);
            defer allocator.free(bytes);
            try writeFileAll(io, options.output, bytes);
        },
    }

    log.info("packed {d} files as {s} into '{s}'", .{
        entries.len,
        @tagName(options.format),
        options.output,
    });
}

fn collectFiles(io: Io, allocator: Allocator, input_path: []const u8) ![]Entry {
    const dir = if (std.fs.path.isAbsolute(input_path))
        try Io.Dir.openDirAbsolute(io, input_path, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, input_path, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.data);
        }
        entries.deinit(allocator);
    }

    while (try walker.next(io)) |walk_entry| {
        if (walk_entry.kind != .file) continue;

        const data = try readFileAll(io, allocator, walk_entry.dir, walk_entry.basename);
        errdefer allocator.free(data);
        const path = try normalizeArchivePath(allocator, walk_entry.path);
        errdefer allocator.free(path);
        try entries.append(allocator, .{ .path = path, .data = data });
    }

    std.mem.sort(Entry, entries.items, {}, entryLessThan);
    return entries.toOwnedSlice(allocator);
}

fn copyDirectory(io: Io, allocator: Allocator, output_path: []const u8, entries: []const Entry) !void {
    try Io.Dir.cwd().deleteTree(io, output_path);
    try Io.Dir.cwd().createDirPath(io, output_path);
    const output_dir = try Io.Dir.cwd().openDir(io, output_path, .{});
    defer output_dir.close(io);

    for (entries) |entry| {
        const native_path = try nativePath(allocator, entry.path);
        defer allocator.free(native_path);
        if (std.fs.path.dirname(native_path)) |parent| {
            try output_dir.createDirPath(io, parent);
        }
        const file = try output_dir.createFile(io, native_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, entry.data);
    }
}

fn writeFileAll(io: Io, output_path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(output_path)) |parent| {
        try Io.Dir.cwd().createDirPath(io, parent);
    }
    const file = if (std.fs.path.isAbsolute(output_path))
        try Io.Dir.createFileAbsolute(io, output_path, .{})
    else
        try Io.Dir.cwd().createFile(io, output_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn readFileAll(io: Io, allocator: Allocator, dir: Io.Dir, name: []const u8) ![]u8 {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);

    const len = try file.length(io);
    if (len > std.math.maxInt(usize)) return error.FileTooBig;
    const bytes = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(bytes);
    const read_len = try file.readPositionalAll(io, bytes, 0);
    if (read_len != bytes.len) return error.Unexpected;
    return bytes;
}

fn normalizeArchivePath(allocator: Allocator, native_path: []const u8) ![]u8 {
    const result = try allocator.alloc(u8, native_path.len);
    for (native_path, 0..) |c, index| {
        result[index] = if (c == '\\') '/' else c;
    }
    return result;
}

fn nativePath(allocator: Allocator, archive_path: []const u8) ![]u8 {
    if (std.fs.path.sep == '/') return allocator.dupe(u8, archive_path);
    const result = try allocator.alloc(u8, archive_path.len);
    for (archive_path, 0..) |c, index| {
        result[index] = if (c == '/') std.fs.path.sep else c;
    }
    return result;
}

fn entryLessThan(_: void, left: Entry, right: Entry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

fn freeEntries(allocator: Allocator, entries: []Entry) void {
    for (entries) |entry| {
        allocator.free(entry.path);
        allocator.free(entry.data);
    }
    allocator.free(entries);
}
