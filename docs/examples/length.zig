const std = @import("std");
const builtin = @import("builtin");
const utf = @import("utf");

// The units are in the machine's byte order, so the UTF-16 function that
// matches the machine is the one to count them with.
const count_utf16 = if (builtin.cpu.arch.endian() == .little) utf.length.countUtf16le else utf.length.countUtf16be;
const utf8_from_utf16 = if (builtin.cpu.arch.endian() == .little) utf.length.utf8FromUtf16le else utf.length.utf8FromUtf16be;

test "count code points" {
    try std.testing.expectEqual(@as(usize, 3), utf.length.countUtf8("aé日"));
    try std.testing.expectEqual(
        @as(usize, 3),
        count_utf16(&[_]u16{ 0x61, 0xD83D, 0xDE00, 0x7A }),
    );
}

test "size every conversion" {
    try std.testing.expectEqual(@as(usize, 4), utf.length.utf16FromUtf8("a😀z"));

    const units = [_]u16{ 0x61, 0xD83D, 0xDE00, 0x7A };
    try std.testing.expectEqual(@as(usize, 6), utf8_from_utf16(&units));
}
