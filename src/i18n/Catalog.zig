//! A locale-specific translation catalog.
//!
//! Catalogs use a deliberately small line-oriented format:
//!
//!     # comment
//!     greeting = Hello, {0}!
//!     welcome = Welcome, {name}!
//!     quoted = "line one\nline two"
//!
//! Placeholders are expanded by `i18n.Translator`. Values may be quoted to
//! enable escape sequences; unquoted values are kept verbatim after trimming.
const std = @import("std");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.@"vfassets:i18n:catalog");

/// Parsed key/value translation catalog for one locale.
const Catalog = @This();

/// Allocator for parsed keys and values.
allocator: Allocator,
/// Parsed key/value pairs.
entries: std.StringHashMapUnmanaged([]u8) = .empty,

/// Errors reported while parsing catalog text.
pub const ParseError = Allocator.Error || error{
    InvalidLine,
    EmptyKey,
    DuplicateKey,
    UnterminatedString,
};

/// Creates an empty catalog.
///
/// # Arguments
/// - `allocator`: allocator for parsed keys and values.
pub fn init(allocator: Allocator) Catalog {
    return .{ .allocator = allocator };
}

/// Releases all parsed keys and values.
pub fn deinit(self: *Catalog) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// Parses line-oriented catalog text.
///
/// # Arguments
/// - `allocator`: allocator for parsed keys and values.
/// - `source`: complete UTF-8 catalog text.
///
/// # Return
/// A catalog owning copies of every key and value.
///
/// # Note
/// Malformed input returns without leaving a partially initialized catalog.
pub fn parse(allocator: Allocator, source: []const u8) ParseError!Catalog {
    var self: Catalog = .init(allocator);
    errdefer self.deinit();

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_number: usize = 0;
    var first_line = true;

    while (lines.next()) |raw_line| {
        line_number += 1;
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (first_line) {
            first_line = false;
            if (std.mem.startsWith(u8, line, "\xEF\xBB\xBF")) line = line[3..];
        }
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;

        const equals = std.mem.findScalar(u8, line, '=') orelse {
            log.warn("catalog line {d} has no '='", .{line_number});
            return error.InvalidLine;
        };
        const key = std.mem.trim(u8, line[0..equals], " \t");
        if (key.len == 0) return error.EmptyKey;

        const value = try parseValue(allocator, std.mem.trim(u8, line[equals + 1 ..], " \t"));
        errdefer allocator.free(value);

        if (self.entries.contains(key)) {
            log.warn("duplicate catalog key '{s}' on line {d}", .{ key, line_number });
            return error.DuplicateKey;
        }

        const key_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(key_copy);
        try self.entries.put(allocator, key_copy, value);
    }

    log.debug("parsed {d} catalog entries", .{self.entries.count()});
    return self;
}

/// Looks up a translated message.
///
/// # Arguments
/// - `key`: catalog key.
///
/// # Return
/// The message slice owned by the catalog, or `null` when absent.
pub inline fn get(self: *const Catalog, key: []const u8) ?[]const u8 {
    return self.entries.get(key);
}

/// Returns the number of catalog entries.
pub inline fn count(self: *const Catalog) usize {
    return self.entries.count();
}

fn parseValue(allocator: Allocator, raw: []const u8) ParseError![]u8 {
    if (raw.len == 0) return allocator.dupe(u8, "");
    if (raw[0] != '"' and raw[0] != '\'') return allocator.dupe(u8, raw);

    const quote = raw[0];
    if (raw.len < 2 or raw[raw.len - 1] != quote) return error.UnterminatedString;

    const inner = raw[1 .. raw.len - 1];
    const result = try allocator.alloc(u8, inner.len);
    errdefer allocator.free(result);

    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < inner.len) {
        const c = inner[read_index];
        if (c != '\\') {
            result[write_index] = c;
            write_index += 1;
            read_index += 1;
            continue;
        }

        read_index += 1;
        if (read_index == inner.len) return error.UnterminatedString;
        result[write_index] = switch (inner[read_index]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '"' => '"',
            '\'' => '\'',
            else => inner[read_index],
        };
        write_index += 1;
        read_index += 1;
    }

    if (write_index == result.len) return result;
    return allocator.realloc(result, write_index);
}

test "catalog parses comments, values, and escapes" {
    const allocator = std.testing.allocator;
    var catalog = try Catalog.parse(allocator,
        \\# comment
        \\greeting = Hello, {0}!
        \\quoted = "line one\nline two"
        \\single = 'it\'s fine'
        \\empty =
        \\
    );
    defer catalog.deinit();

    try std.testing.expectEqualStrings("Hello, {0}!", catalog.get("greeting").?);
    try std.testing.expectEqualStrings("line one\nline two", catalog.get("quoted").?);
    try std.testing.expectEqualStrings("it's fine", catalog.get("single").?);
    try std.testing.expectEqualStrings("", catalog.get("empty").?);
    try std.testing.expectEqual(@as(usize, 4), catalog.count());
}

test "catalog rejects malformed input" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.InvalidLine, Catalog.parse(allocator, "no equals sign"));
    try std.testing.expectError(error.EmptyKey, Catalog.parse(allocator, " = value"));
    try std.testing.expectError(
        error.DuplicateKey,
        Catalog.parse(allocator, "a = 1\na = 2\n"),
    );
    try std.testing.expectError(
        error.UnterminatedString,
        Catalog.parse(allocator, "a = \"unterminated"),
    );
}
