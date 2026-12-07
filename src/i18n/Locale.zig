//! Locale tag helpers.
//!
//! Tags are compared case-insensitively and `_` is treated as `-`, matching
//! BCP-47 conventions without pulling in a full locale database.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Errors reported for invalid locale tags.
pub const Error = error{InvalidLocale};

/// Normalizes a tag to lower case with `-` separators.
///
/// # Arguments
/// - `allocator`: allocator for the returned tag.
/// - `tag`: locale tag to normalize.
///
/// # Return
/// An owned, canonical tag.
pub fn canonicalize(allocator: Allocator, tag: []const u8) (Allocator.Error || Error)![]u8 {
    const trimmed = std.mem.trim(u8, tag, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidLocale;

    const result = try allocator.alloc(u8, trimmed.len);
    for (trimmed, 0..) |c, i| {
        result[i] = if (c == '_') '-' else std.ascii.toLower(c);
    }
    return result;
}

/// Case-insensitive, separator-insensitive locale tag comparison.
///
/// # Arguments
/// - `a`: first locale tag.
/// - `b`: second locale tag.
///
/// # Return
/// `true` when both tags identify the same locale spelling.
pub fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        const l = if (left == '_') '-' else std.ascii.toLower(left);
        const r = if (right == '_') '-' else std.ascii.toLower(right);
        if (l != r) return false;
    }
    return true;
}

/// Returns the parent tag: `zh-Hans-CN` -> `zh-Hans`, `zh` -> null.
///
/// # Arguments
/// - `tag`: locale tag to shorten.
///
/// # Return
/// The parent tag slice, or `null` when no parent exists.
pub fn parent(tag: []const u8) ?[]const u8 {
    var index = tag.len;
    while (index > 0) {
        index -= 1;
        if (tag[index] != '-' and tag[index] != '_') continue;
        if (index == 0) return null;
        return tag[0..index];
    }
    return null;
}

test "locale canonicalization and equality" {
    const allocator = std.testing.allocator;
    const canonical = try canonicalize(allocator, "  zh_Hans-CN ");
    defer allocator.free(canonical);
    try std.testing.expectEqualStrings("zh-hans-cn", canonical);

    try std.testing.expect(eql("zh-Hans", "ZH_hans"));
    try std.testing.expect(!eql("zh", "zh-Hans"));
}

test "locale parent chain" {
    try std.testing.expectEqualStrings("zh-Hans", parent("zh-Hans-CN").?);
    try std.testing.expectEqualStrings("zh", parent("zh-Hans").?);
    try std.testing.expect(parent("zh") == null);
    try std.testing.expect(parent("") == null);
}
