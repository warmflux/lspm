//! 最小 YAML 子集解析器（零依赖）。
//!
//! 只覆盖 lspm 需要的语法，故意不做完整 YAML：
//!   - 映射：`key: value`、`key:` + 缩进子块
//!   - 序列：`- item`（元素只支持标量与行内数组，不支持序列套映射）
//!   - 行内数组：`[a, b, c]`、`["-log", "info"]`、`[]`
//!   - 标量：带引号字符串 / 布尔 / 整数 / 浮点 / null(`~`) / 裸字符串
//!   - 注释：`#` 到行尾（引号内的 `#` 不视为注释）
//!
//! 内存：全部从传入的 allocator 分配，调用方通常用 Arena，无需 deinit。

const std = @import("std");

pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    seq: []const Value,
    map: []const Entry,

    pub const Entry = struct {
        key: []const u8,
        value: Value,
    };

    /// 按 key 取映射成员；非映射或不存在返回 null。
    pub fn get(self: Value, key: []const u8) ?Value {
        switch (self) {
            .map => |list| {
                for (list) |e| {
                    if (std.mem.eql(u8, e.key, key)) return e.value;
                }
                return null;
            },
            else => return null,
        }
    }

    /// 取字符串；数字/布尔会被拒绝（保持类型严格）。
    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int => |i| i,
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .bool => |b| b,
            else => null,
        };
    }

    /// 序列成员；非序列返回空切片。
    pub fn items(self: Value) []const Value {
        return switch (self) {
            .seq => |s| s,
            else => &.{},
        };
    }

    /// 映射成员；非映射返回空切片。
    pub fn entries(self: Value) []const Entry {
        return switch (self) {
            .map => |e| e,
            else => &.{},
        };
    }

    /// 把序列读成字符串列表；遇到非字符串元素返回 error.NotAString。
    pub fn stringList(self: Value, arena: std.mem.Allocator) ![]const []const u8 {
        const seq = self.items();
        const out = try arena.alloc([]const u8, seq.len);
        for (seq, 0..) |item, i| {
            out[i] = item.asString() orelse return error.NotAString;
        }
        return out;
    }
};

pub const ParseError = error{
    OutOfMemory,
    TabIndentNotAllowed,
    InvalidIndent,
    UnexpectedToken,
    UnterminatedQuote,
    UnclosedBracket,
    NotAString,
};

const Line = struct {
    indent: usize,
    text: []const u8,
};

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []const Line,
    idx: usize = 0,

    fn skipBlank(self: *Parser) void {
        while (self.idx < self.lines.len and self.lines[self.idx].text.len == 0) self.idx += 1;
    }

    fn peek(self: *Parser) ?Line {
        return if (self.idx < self.lines.len) self.lines[self.idx] else null;
    }

    fn parseBlock(self: *Parser, indent: usize) ParseError!Value {
        const line = self.peek() orelse return .null;
        if (isSeqItem(line.text)) return self.parseSeq(indent);
        return self.parseMap(indent);
    }

    fn parseSeq(self: *Parser, indent: usize) ParseError!Value {
        var list: std.ArrayList(Value) = .empty;
        while (true) {
            self.skipBlank();
            const line = self.peek() orelse break;
            if (line.indent != indent or !isSeqItem(line.text)) break;
            const rest = std.mem.trim(u8, line.text[1..], " ");
            self.idx += 1;
            if (rest.len == 0) {
                self.skipBlank();
                if (self.peek()) |next| {
                    if (next.indent > indent) {
                        try list.append(self.arena, try self.parseBlock(next.indent));
                        continue;
                    }
                }
                try list.append(self.arena, .null);
            } else {
                try list.append(self.arena, try parseScalar(self.arena, rest));
            }
        }
        return .{ .seq = try list.toOwnedSlice(self.arena) };
    }

    fn parseMap(self: *Parser, indent: usize) ParseError!Value {
        var entries: std.ArrayList(Value.Entry) = .empty;
        while (true) {
            self.skipBlank();
            const line = self.peek() orelse break;
            if (line.indent != indent or isSeqItem(line.text)) break;
            const colon = findKeyColon(line.text) orelse return error.UnexpectedToken;
            const key = std.mem.trim(u8, line.text[0..colon], " ");
            if (key.len == 0) return error.UnexpectedToken;
            const rest = std.mem.trim(u8, line.text[colon + 1 ..], " ");
            self.idx += 1;

            const value: Value = if (rest.len == 0) blk: {
                self.skipBlank();
                if (self.peek()) |next| {
                    if (next.indent > indent) break :blk try self.parseBlock(next.indent);
                }
                break :blk .null;
            } else try parseScalar(self.arena, rest);

            try entries.append(self.arena, .{ .key = key, .value = value });
        }
        return .{ .map = try entries.toOwnedSlice(self.arena) };
    }
};

/// 解析整份 YAML 文本。
pub fn parse(arena: std.mem.Allocator, src: []const u8) ParseError!Value {
    const lines = try splitLines(arena, src);
    var p = Parser{ .arena = arena, .lines = lines };
    p.skipBlank();
    if (p.idx >= p.lines.len) return .null;
    if (p.lines[p.idx].indent != 0) return error.InvalidIndent;
    const value = try p.parseBlock(0);
    p.skipBlank();
    if (p.idx != p.lines.len) return error.UnexpectedToken;
    return value;
}

fn splitLines(arena: std.mem.Allocator, src: []const u8) ParseError![]const Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        line = stripComment(line);
        line = std.mem.trimEnd(u8, line, " \t");
        if (line.len == 0) {
            try out.append(arena, .{ .indent = 0, .text = "" });
            continue;
        }
        var indent: usize = 0;
        while (indent < line.len and (line[indent] == ' ' or line[indent] == '\t')) : (indent += 1) {
            if (line[indent] == '\t') return error.TabIndentNotAllowed;
        }
        try out.append(arena, .{ .indent = indent, .text = line[indent..] });
    }
    return out.toOwnedSlice(arena);
}

/// 去掉行内注释：`#` 前必须是行首或空白，且不在引号内。
fn stripComment(line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    for (line, 0..) |c, i| {
        switch (c) {
            '\'' => if (!in_double) {
                in_single = !in_single;
            },
            '"' => if (!in_single) {
                in_double = !in_double;
            },
            '#' => if (!in_single and !in_double) {
                if (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t') return line[0..i];
            },
            else => {},
        }
    }
    return line;
}

fn isSeqItem(text: []const u8) bool {
    return text.len > 0 and text[0] == '-' and (text.len == 1 or text[1] == ' ');
}

/// 找 `key: value` 的冒号位置；跳过引号内的冒号。
fn findKeyColon(text: []const u8) ?usize {
    var in_single = false;
    var in_double = false;
    for (text, 0..) |c, i| {
        switch (c) {
            '\'' => if (!in_double) {
                in_single = !in_single;
            },
            '"' => if (!in_single) {
                in_double = !in_double;
            },
            ':' => if (!in_single and !in_double) {
                if (i + 1 == text.len or text[i + 1] == ' ') return i;
            },
            else => {},
        }
    }
    return null;
}

fn parseScalar(arena: std.mem.Allocator, text: []const u8) ParseError!Value {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return .null;

    if (t[0] == '"' or t[0] == '\'') return parseQuoted(arena, t);
    if (t[0] == '[') return parseInlineSeq(arena, t);
    if (std.mem.eql(u8, t, "{}")) return .{ .map = try arena.alloc(Value.Entry, 0) };

    if (std.mem.eql(u8, t, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, t, "false")) return .{ .bool = false };
    if (std.mem.eql(u8, t, "null") or std.mem.eql(u8, t, "~")) return .null;

    if (std.fmt.parseInt(i64, t, 10)) |i| {
        return .{ .int = i };
    } else |_| {}
    if (std.fmt.parseFloat(f64, t)) |f| {
        return .{ .float = f };
    } else |_| {}

    return .{ .string = try arena.dupe(u8, t) };
}

fn parseQuoted(arena: std.mem.Allocator, t: []const u8) ParseError!Value {
    const quote = t[0];
    if (t.len < 2 or t[t.len - 1] != quote) return error.UnterminatedQuote;
    const inner = t[1 .. t.len - 1];
    if (quote == '\'') return .{ .string = try arena.dupe(u8, inner) };

    // 双引号：处理 \" \\ \n \t
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 1;
            const esc: u8 = switch (inner[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => inner[i],
            };
            try buf.append(arena, esc);
        } else {
            try buf.append(arena, inner[i]);
        }
    }
    return .{ .string = try buf.toOwnedSlice(arena) };
}

fn parseInlineSeq(arena: std.mem.Allocator, t: []const u8) ParseError!Value {
    if (t.len < 2 or t[t.len - 1] != ']') return error.UnclosedBracket;
    const inner = std.mem.trim(u8, t[1 .. t.len - 1], " ");
    var list: std.ArrayList(Value) = .empty;
    if (inner.len == 0) return .{ .seq = try list.toOwnedSlice(arena) };

    var start: usize = 0;
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i <= inner.len) : (i += 1) {
        const at_end = i == inner.len;
        if (!at_end) switch (inner[i]) {
            '\'' => if (!in_double) {
                in_single = !in_single;
            },
            '"' => if (!in_single) {
                in_double = !in_double;
            },
            else => {},
        };
        if (at_end or (inner[i] == ',' and !in_single and !in_double)) {
            const piece = std.mem.trim(u8, inner[start..i], " ");
            if (piece.len > 0) try list.append(arena, try parseScalar(arena, piece));
            start = i + 1;
        }
    }
    return .{ .seq = try list.toOwnedSlice(arena) };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

fn parseTest(arena: std.mem.Allocator, src: []const u8) !Value {
    return parse(arena, src);
}

test "解析扁平映射与标量类型" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena,
        \\name: gopls
        \\count: 42
        \\ratio: 1.5
        \\enabled: true
        \\missing: null
    );

    try testing.expectEqualStrings("gopls", v.get("name").?.asString().?);
    try testing.expectEqual(@as(i64, 42), v.get("count").?.asInt().?);
    try testing.expectEqual(true, v.get("enabled").?.asBool().?);
    try testing.expect(v.get("missing").? == .null);
}

test "解析嵌套映射与行内数组" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena,
        \\name: lua-language-server
        \\os_support: [linux]
        \\args: ["-log", "info"]
        \\empty: []
        \\default_env:
        \\  GO111MODULE: "on"
        \\  GOPROXY: https://goproxy.cn
    );

    try testing.expectEqual(@as(usize, 1), v.get("os_support").?.items().len);
    try testing.expectEqualStrings("linux", v.get("os_support").?.items()[0].asString().?);
    try testing.expectEqual(@as(usize, 2), v.get("args").?.items().len);
    try testing.expectEqualStrings("info", v.get("args").?.items()[1].asString().?);
    try testing.expectEqual(@as(usize, 0), v.get("empty").?.items().len);

    const env = v.get("default_env").?;
    try testing.expectEqualStrings("on", env.get("GO111MODULE").?.asString().?);
    try testing.expectEqualStrings("https://goproxy.cn", env.get("GOPROXY").?.asString().?);
}

test "注释与引号内的井号" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena,
        \\# 顶部注释
        \\name: clangd   # 行尾注释
        \\note: "a # not comment"
        \\tag: 'x#y'
    );

    try testing.expectEqualStrings("clangd", v.get("name").?.asString().?);
    try testing.expectEqualStrings("a # not comment", v.get("note").?.asString().?);
    try testing.expectEqualStrings("x#y", v.get("tag").?.asString().?);
}

test "解析序列" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena,
        \\arch_map:
        \\  - amd64
        \\  - arm64
    );

    const seq = v.get("arch_map").?.items();
    try testing.expectEqual(@as(usize, 2), seq.len);
    try testing.expectEqualStrings("arm64", seq[1].asString().?);
}

test "版本号保留为字符串" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena,
        \\version: 3.19.2
        \\tag: v0.24.0
    );

    try testing.expectEqualStrings("3.19.2", v.get("version").?.asString().?);
    try testing.expectEqualStrings("v0.24.0", v.get("tag").?.asString().?);
}

test "制表符缩进被拒绝" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.TabIndentNotAllowed, parseTest(arena, "a:\n\tb: 1\n"));
}

test "stringList 读取字符串序列" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseTest(arena, "args: [\"-log\", \"info\"]\n");
    const list = try v.get("args").?.stringList(arena);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("-log", list[0]);
}
