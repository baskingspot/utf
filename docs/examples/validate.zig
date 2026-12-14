const std = @import("std");
const utf = @import("utf");

test "a validator answers yes or no" {
    try std.testing.expect(utf.validate.utf8("Héllo, 世界"));
    try std.testing.expect(!utf.validate.utf8("a\xFFb"));
}

test "the checked form says what failed, and where" {
    const result = utf.validate.utf8WithErrors("a\xFFb");
    try std.testing.expectEqual(utf.Error.header_bits, result.err);
    try std.testing.expectEqual(@as(usize, 1), result.count);
}

test "UTF-16 names the byte order in memory" {
    // U+00D8 and U+00E9 as little-endian bytes. The same bytes are D800, an
    // unpaired high surrogate, then E900 when read big-endian.
    const bytes: [4]u8 align(2) = .{ 0xD8, 0x00, 0xE9, 0x00 };
    const units = std.mem.bytesAsSlice(u16, &bytes);
    try std.testing.expect(utf.validate.utf16le(units));
    try std.testing.expect(!utf.validate.utf16be(units));
}

test "ASCII is its own check" {
    try std.testing.expect(utf.validate.ascii("plain text"));
    const result = utf.validate.asciiWithErrors("plain\xC3\xA9");
    try std.testing.expectEqual(utf.Error.not_ascii, result.err);
    try std.testing.expectEqual(@as(usize, 5), result.count);
}
