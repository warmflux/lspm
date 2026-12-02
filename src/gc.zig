//! 垃圾回收：清理孤儿版本目录、残留临时目录与过期缓存。

const std = @import("std");
const Io = std.Io;
const fsutil = @import("fsutil.zig");
const lock_mod = @import("lock.zig");

pub const Plan = struct {
    /// `servers/` 下不被 lock 引用的版本目录。
    orphan_dirs: []const []const u8 = &.{},
    /// `servers/` 下安装中断残留的 `.tmp-*` 目录。
    stale_tmps: []const []const u8 = &.{},
    /// `cache/` 下超过保留期的安装包，以及下载中断留下的 `.part` 残文件。
    cache_files: []const []const u8 = &.{},

    pub fn total(self: Plan) usize {
        return self.orphan_dirs.len + self.stale_tmps.len + self.cache_files.len;
    }

    pub fn isEmpty(self: Plan) bool {
        return self.total() == 0;
    }
};

/// 缓存保留天数。
pub const cache_keep_days: i64 = 7;

/// 只做扫描，不改动磁盘。
pub fn plan(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    lock: *const lock_mod.Lock,
) !Plan {
    var out = Plan{};

    // 1. servers/ 下的孤儿与临时目录
    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    var orphan: std.ArrayList([]const u8) = .empty;
    var stale: std.ArrayList([]const u8) = .empty;

    if (fsutil.exists(io, servers_dir)) {
        var dir = try Io.Dir.cwd().openDir(io, servers_dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const name = try arena.dupe(u8, entry.name);
            if (std.mem.startsWith(u8, name, ".tmp-")) {
                try stale.append(arena, name);
            } else if (!isReferenced(lock, name)) {
                try orphan.append(arena, name);
            }
        }
    }

    // 2. cache/ 下过期安装包
    const cache_dir = try fsutil.join(arena, &.{ home, "cache" });
    var cached: std.ArrayList([]const u8) = .empty;
    const now_ns: i96 = Io.Timestamp.now(io, .real).nanoseconds;
    const keep_ns: i96 = cache_keep_days * std.time.ns_per_day;

    if (fsutil.exists(io, cache_dir)) {
        var dir = try Io.Dir.cwd().openDir(io, cache_dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const path = try fsutil.join(arena, &.{ cache_dir, entry.name });
            // `.part` 是下载中断留下的半截文件，永远不会是有效缓存，直接清
            if (std.mem.endsWith(u8, entry.name, ".part")) {
                try cached.append(arena, path);
                continue;
            }
            const st = statFile(io, path) orelse continue;
            if (now_ns - st.mtime.nanoseconds > keep_ns) {
                try cached.append(arena, path);
            }
        }
    }

    out = .{
        .orphan_dirs = try orphan.toOwnedSlice(arena),
        .stale_tmps = try stale.toOwnedSlice(arena),
        .cache_files = try cached.toOwnedSlice(arena),
    };
    return out;
}

/// 执行清理，返回删除项数量。
pub fn apply(io: Io, home: []const u8, p: Plan) !usize {
    var n: usize = 0;
    const servers_dir = try std.mem.concat(std.heap.page_allocator, u8, &.{ home, "/servers" });
    defer std.heap.page_allocator.free(servers_dir);

    for (p.orphan_dirs) |name| {
        const path = try std.mem.concat(std.heap.page_allocator, u8, &.{ servers_dir, "/", name });
        defer std.heap.page_allocator.free(path);
        try fsutil.removeTree(io, path);
        n += 1;
    }
    for (p.stale_tmps) |name| {
        const path = try std.mem.concat(std.heap.page_allocator, u8, &.{ servers_dir, "/", name });
        defer std.heap.page_allocator.free(path);
        try fsutil.removeTree(io, path);
        n += 1;
    }
    for (p.cache_files) |path| {
        Io.Dir.deleteFileAbsolute(io, path) catch continue;
        n += 1;
    }
    return n;
}

fn isReferenced(lock: *const lock_mod.Lock, dir_name: []const u8) bool {
    var it = lock.servers.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, std.fs.path.basename(kv.value_ptr.*.path), dir_name)) return true;
    }
    return false;
}

fn statFile(io: Io, path: []const u8) ?Io.File.Stat {
    var file = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    return file.stat(io) catch null;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "空目录下无可清理项" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const p = try plan(arena, io, home, &lock);
    try testing.expect(p.isEmpty());
}

test "孤儿目录与临时目录被识别，被引用目录保留" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const home_alloc = try std.mem.concat(testing.allocator, u8, &.{ home, "/servers" });
    defer testing.allocator.free(home_alloc);
    try Io.Dir.cwd().createDirPath(io, home_alloc);

    for ([_][]const u8{ "zls@0.17.0", "old@1.0.0", ".tmp-zls-123" }) |name| {
        const p = try std.mem.concat(testing.allocator, u8, &.{ home_alloc, "/", name });
        defer testing.allocator.free(p);
        try Io.Dir.cwd().createDirPath(io, p);
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const kept_path = try std.mem.concat(arena, u8, &.{ home_alloc, "/zls@0.17.0" });
    try lock.put("zls", .{
        .version = "0.17.0",
        .sha256 = "-",
        .path = kept_path,
        .bin = "",
        .installed_at = 0,
    });

    const p = try plan(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 1), p.orphan_dirs.len);
    try testing.expectEqualStrings("old@1.0.0", p.orphan_dirs[0]);
    try testing.expectEqual(@as(usize, 1), p.stale_tmps.len);
    try testing.expectEqualStrings(".tmp-zls-123", p.stale_tmps[0]);
    try testing.expectEqual(@as(usize, 0), p.cache_files.len);

    // apply 后目录消失
    const removed = try apply(io, home, p);
    try testing.expectEqual(@as(usize, 2), removed);
    try testing.expect(!fsutil.exists(io, kept_path) == false);
    const gone = try std.mem.concat(arena, u8, &.{ home_alloc, "/old@1.0.0" });
    try testing.expect(!fsutil.exists(io, gone));
}

test "cache 下的 .part 残文件被立即清理（不等过期）" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const cache_dir = try std.mem.concat(testing.allocator, u8, &.{ home, "/cache" });
    defer testing.allocator.free(cache_dir);
    try Io.Dir.cwd().createDirPath(io, cache_dir);

    // 刚写出来的 .part：按时间规则不该过期，但按后缀规则必须清
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/zls.tar.xz.part", .data = "half" });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const p = try plan(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 1), p.cache_files.len);
    try testing.expect(std.mem.endsWith(u8, p.cache_files[0], ".part"));

    const removed = try apply(io, home, p);
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expect(!fsutil.exists(io, p.cache_files[0]));
}
