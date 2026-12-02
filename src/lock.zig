//! lock.json：已安装 LSP 的版本 / 哈希 / 路径记录。

const std = @import("std");
const Io = std.Io;

pub const format_version: u32 = 1;

pub const Error = error{LockCorrupt};

pub const Entry = struct {
    /// 安装的具体版本（已规范化，如 `3.19.2`）。
    version: []const u8,
    /// 安装包的 SHA256（十六进制）；无校验时为 `-`。
    sha256: []const u8,
    /// 版本隔离目录绝对路径。
    path: []const u8,
    /// 二进制绝对路径。
    bin: []const u8,
    /// 安装时间（Unix 秒）。
    installed_at: i64,
};

pub const Lock = struct {
    arena: std.mem.Allocator,
    servers: std.StringArrayHashMapUnmanaged(Entry) = .empty,

    pub fn init(arena: std.mem.Allocator) Lock {
        return .{ .arena = arena };
    }

    pub fn get(self: *const Lock, name: []const u8) ?Entry {
        return self.servers.get(name);
    }

    pub fn put(self: *Lock, name: []const u8, entry: Entry) !void {
        try self.servers.put(self.arena, name, entry);
    }

    pub fn remove(self: *Lock, name: []const u8) bool {
        return self.servers.orderedRemove(name);
    }

    pub fn count(self: *const Lock) usize {
        return self.servers.count();
    }

    /// 读取锁文件；文件不存在返回空锁，内容损坏返回 `error.LockCorrupt`。
    pub fn load(arena: std.mem.Allocator, io: Io, path: []const u8) !Lock {
        var lock = Lock.init(arena);
        if (!exists(io, path)) return lock;

        var file = try Io.Dir.openFileAbsolute(io, path, .{});
        defer file.close(io);

        var read_buf: [16 * 1024]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        const text = try reader.interface.allocRemaining(arena, .unlimited);

        // 解析失败必须报错：静默返回空锁会导致下次写入把已有记录全部抹掉
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.LockCorrupt;
        // 顶层必须是对象；`[]` / `"x"` / `123` 都是坏文件，不能当作空锁
        const root = switch (parsed) {
            .object => |o| o,
            else => return error.LockCorrupt,
        };
        const servers = root.get("servers") orelse return lock;
        switch (servers) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |kv| {
                    const v = kv.value_ptr.*;
                    // 单条记录不是对象说明文件被改坏了，跳过会在下次写入时把它抹掉
                    if (v != .object) return error.LockCorrupt;
                    const obj = v.object;
                    try lock.put(kv.key_ptr.*, .{
                        .version = try fieldStr(arena, obj, "version"),
                        .sha256 = try fieldStr(arena, obj, "sha256"),
                        .path = try fieldStr(arena, obj, "path"),
                        .bin = try fieldStr(arena, obj, "bin"),
                        .installed_at = fieldInt(obj, "installed_at"),
                    });
                }
            },
            else => return error.LockCorrupt,
        }
        return lock;
    }

    /// 写回锁文件（整体覆盖）。
    pub fn save(self: *const Lock, io: Io, gpa: std.mem.Allocator, path: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| {
            try Io.Dir.cwd().createDirPath(io, dir);
        }

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;

        try w.print("{{\n  \"format_version\": {d},\n  \"servers\": {{", .{format_version});

        var first = true;
        var it = self.servers.iterator();
        while (it.next()) |kv| {
            if (!first) try w.writeAll(",");
            first = false;
            const e = kv.value_ptr.*;
            try w.writeAll("\n    ");
            try writeJsonString(w, kv.key_ptr.*);
            try w.writeAll(": {\n      \"version\": ");
            try writeJsonString(w, e.version);
            try w.writeAll(",\n      \"sha256\": ");
            try writeJsonString(w, e.sha256);
            try w.writeAll(",\n      \"path\": ");
            try writeJsonString(w, e.path);
            try w.writeAll(",\n      \"bin\": ");
            try writeJsonString(w, e.bin);
            try w.print(",\n      \"installed_at\": {d}\n    }}", .{e.installed_at});
        }
        if (!first) try w.writeAll("\n  ");
        try w.writeAll("}\n}\n");

        var file = try Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        var write_buf: [16 * 1024]u8 = undefined;
        var fw = file.writer(io, &write_buf);
        try fw.interface.writeAll(aw.written());
        try fw.interface.flush();
    }
};

fn fieldStr(arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| try arena.dupe(u8, s),
        else => "",
    };
}

fn fieldInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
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

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "锁文件读写往返" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const lock_path = try std.fmt.allocPrint(testing.allocator, "{s}/lock.json", .{path_buf[0..dir_len]});
    defer testing.allocator.free(lock_path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = Lock.init(arena);
    try lock.put("lua-language-server", .{
        .version = "3.19.2",
        .sha256 = "abc123",
        .path = "/home/u/.lspm/servers/lua-language-server@3.19.2",
        .bin = "/home/u/.lspm/servers/lua-language-server@3.19.2/bin/lua-language-server",
        .installed_at = 1796180484,
    });
    try lock.save(io, testing.allocator, lock_path);

    const loaded = try Lock.load(arena, io, lock_path);
    try testing.expectEqual(@as(usize, 1), loaded.count());
    const e = loaded.get("lua-language-server").?;
    try testing.expectEqualStrings("3.19.2", e.version);
    try testing.expectEqualStrings("abc123", e.sha256);
    try testing.expectEqual(@as(i64, 1796180484), e.installed_at);
}

test "锁文件不存在时返回空锁" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lock = try Lock.load(arena, io, "/nonexistent/lock.json");
    try testing.expectEqual(@as(usize, 0), lock.count());
}

/// 建一个临时目录，把 `text` 写进其中的 lock.json，返回其绝对路径。
fn corruptLockPath(tmp: *std.testing.TmpDir, io: Io, text: []const u8) ![]u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = "lock.json", .data = text });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    return std.fmt.allocPrint(testing.allocator, "{s}/lock.json", .{path_buf[0..dir_len]});
}

test "锁文件 JSON 语法错误时报 LockCorrupt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try corruptLockPath(&tmp, io, "{ broken json");
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(error.LockCorrupt, Lock.load(arena_state.allocator(), io, path));
}

test "锁文件顶层不是对象时报 LockCorrupt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try corruptLockPath(&tmp, io, "[]");
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(error.LockCorrupt, Lock.load(arena_state.allocator(), io, path));
}

test "servers 不是对象时报 LockCorrupt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try corruptLockPath(&tmp, io, "{\"servers\": 42}");
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(error.LockCorrupt, Lock.load(arena_state.allocator(), io, path));
}

test "单条记录不是对象时报 LockCorrupt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try corruptLockPath(&tmp, io, "{\"servers\": {\"zls\": \"oops\"}}");
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expectError(error.LockCorrupt, Lock.load(arena_state.allocator(), io, path));
}

test "缺 servers 字段时视为空锁而非损坏" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try corruptLockPath(&tmp, io, "{\"format_version\": 1}");
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const lock = try Lock.load(arena_state.allocator(), io, path);
    try testing.expectEqual(@as(usize, 0), lock.count());
}

test "remove 生效" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = Lock.init(arena);
    try lock.put("zls", .{ .version = "0.17.0", .sha256 = "-", .path = "/p", .bin = "/p/zls", .installed_at = 0 });
    try testing.expect(lock.remove("zls"));
    try testing.expect(!lock.remove("zls"));
    try testing.expectEqual(@as(usize, 0), lock.count());
}
