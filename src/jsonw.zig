//! 极简 JSON 输出工具：字符串转义 + YAML 值到 JSON 的递归转换。

const std = @import("std");
const yaml_min = @import("yaml_min.zig");

/// 写一个 JSON 字符串字面量（含转义）。
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// 把 YAML 值树原样转成 JSON。
pub fn writeValue(w: *std.Io.Writer, v: yaml_min.Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .string => |s| try writeString(w, s),
        .seq => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(",");
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .map => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |e, i| {
                if (i > 0) try w.writeAll(",");
                try writeString(w, e.key);
                try w.writeByte(':');
                try writeValue(w, e.value);
            }
            try w.writeByte('}');
        },
    }
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "字符串转义" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeString(&aw.writer, "a\"b\\c\nd");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", aw.written());
}

test "YAML 值转 JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try yaml_min.parse(arena,
        \\settings:
        \\  staticcheck: true
        \\  hoverKind: FullDocumentation
        \\  count: 3
        \\  list: [a, b]
    );

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeValue(&aw.writer, v.get("settings").?);
    try testing.expectEqualStrings(
        "{\"staticcheck\":true,\"hoverKind\":\"FullDocumentation\",\"count\":3,\"list\":[\"a\",\"b\"]}",
        aw.written(),
    );
}
