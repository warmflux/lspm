//! 从磁盘重建 lock.json 记录。
//!
//! 场景：`lock.json` 丢失或损坏，但 `servers/` 下的版本目录还在（例如把数据目录
//! 拷到另一台机器、或清空过一次锁文件）。此时重装代价很大（clangd 一个包 118 MB），
//! 直接扫描磁盘把记录补回来更合理。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");
const platform = @import("platform.zig");
const fsutil = @import("fsutil.zig");
const download = @import("download.zig");
const lock_mod = @import("lock.zig");

/// 一条被恢复的记录。
pub const Recovered = struct {
    name: []const u8,
    entry: lock_mod.Entry,
    /// sha256 的来源：`cache` 表示从安装包复算，`-` 表示安装包已不在缓存里。
    sha_source: []const u8,
};

/// 一个扫描到但无法恢复的目录。
pub const Skipped = struct {
    dir: []const u8,
    reason: []const u8,
};

pub const Report = struct {
    recovered: []const Recovered = &.{},
    skipped: []const Skipped = &.{},

    pub fn isEmpty(self: Report) bool {
        return self.recovered.len == 0 and self.skipped.len == 0;
    }
};

/// 扫描 `home/servers/`，为每个 `name@version` 目录构造 lock 条目。
/// 已存在于 `lock` 的条目不会重复添加（调用方负责把它们写回去）。
pub fn scan(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    lock: *const lock_mod.Lock,
) !Report {
    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    if (!fsutil.exists(io, servers_dir)) return .{};

    const cache_dir = try fsutil.join(arena, &.{ home, "cache" });

    var recovered: std.ArrayList(Recovered) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;

    var dir = Io.Dir.cwd().openDir(io, servers_dir, .{ .iterate = true }) catch return .{};
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".tmp-")) continue;

        const dir_name = try arena.dupe(u8, entry.name);
        const split = std.mem.lastIndexOfScalar(u8, dir_name, '@') orelse {
            try skipped.append(arena, .{ .dir = dir_name, .reason = "目录名不是 name@version 格式" });
            continue;
        };
        const name = dir_name[0..split];
        const version = dir_name[split + 1 ..];
        if (name.len == 0 or version.len == 0) {
            try skipped.append(arena, .{ .dir = dir_name, .reason = "目录名不是 name@version 格式" });
            continue;
        }

        if (lock.get(name) != null) continue; // 已有记录，不动

        const meta = registry.find(arena, name) catch {
            try skipped.append(arena, .{ .dir = dir_name, .reason = "registry 中没有该 LSP" });
            continue;
        };

        const dir_path = try fsutil.join(arena, &.{ servers_dir, dir_name });
        const bin_path = locateBinary(arena, io, dir_path, meta) orelse {
            try skipped.append(arena, .{ .dir = dir_name, .reason = "目录内找不到二进制" });
            continue;
        };

        const sha = try shaFor(arena, io, meta, version, bin_path, cache_dir);
        const st = statOf(io, bin_path);

        try recovered.append(arena, .{
            .name = name,
            .entry = .{
                .version = version,
                .sha256 = sha.value,
                .path = dir_path,
                .bin = bin_path,
                .installed_at = if (st) |s| @intCast(@divFloor(s.mtime.nanoseconds, std.time.ns_per_s)) else 0,
            },
            .sha_source = sha.source,
        });
    }

    return .{
        .recovered = try recovered.toOwnedSlice(arena),
        .skipped = try skipped.toOwnedSlice(arena),
    };
}

const Sha = struct { value: []const u8, source: []const u8 };

/// 为「磁盘上已存在」的某个版本构造 lock 条目，供 `lspm use` 切换版本。
///
/// 不下载、不重装，只认 `servers/<name>@<version>/` 里现有的内容。
/// 版本目录不存在时报 `VersionNotInstalled`，由调用方提示先安装。
pub fn adopt(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    name: []const u8,
    version: []const u8,
) !lock_mod.Entry {
    const meta = try registry.find(arena, name);

    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    const dir_name = try std.mem.concat(arena, u8, &.{ name, "@", version });
    const dir_path = try fsutil.join(arena, &.{ servers_dir, dir_name });
    if (!fsutil.exists(io, dir_path)) return error.VersionNotInstalled;

    const bin_path = locateBinary(arena, io, dir_path, meta) orelse return error.BinaryNotFound;

    const cache_dir = try fsutil.join(arena, &.{ home, "cache" });
    const sha = try shaFor(arena, io, meta, version, bin_path, cache_dir);
    const st = statOf(io, bin_path);

    return .{
        .version = try arena.dupe(u8, version),
        .sha256 = sha.value,
        .path = dir_path,
        .bin = bin_path,
        .installed_at = if (st) |s| @intCast(@divFloor(s.mtime.nanoseconds, std.time.ns_per_s)) else 0,
    };
}

/// 优先按 registry 渲染出的相对路径找；找不到再递归按文件名找
/// （binary_path 里的 {{version}} 可能与目录名不完全一致）。
fn locateBinary(
    arena: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    meta: registry.ServerMeta,
) ?[]const u8 {
    const os = platform.currentOs() catch null;
    const arch = platform.currentArch() catch null;

    if (os != null and arch != null) {
        const rel = registry.binaryRelPath(
            arena,
            meta,
            extractVersionFromDir(dir_path),
            os.?,
            arch.?,
        ) catch null;
        if (rel) |r| {
            const full = fsutil.join(arena, &.{ dir_path, r }) catch null;
            if (full) |f| {
                if (fsutil.exists(io, f)) return f;
            }
        }
    }

    // npm 布局固定：node_modules/.bin/<name>（相对软链接）
    if (meta.install_type == .npm_install) {
        const npm_bin = fsutil.join(arena, &.{
            dir_path, "node_modules", ".bin", std.fs.path.basename(meta.binary_path),
        }) catch null;
        if (npm_bin) |p| {
            if (fsutil.exists(io, p)) return p;
        }
    }

    const want = std.fs.path.basename(meta.binary_path);
    return findFileNamed(arena, io, dir_path, want, 0);
}

fn extractVersionFromDir(dir_path: []const u8) []const u8 {
    const base = std.fs.path.basename(dir_path);
    const at = std.mem.lastIndexOfScalar(u8, base, '@') orelse return base;
    return base[at + 1 ..];
}

/// 递归找名为 `want` 的文件；最多下探 6 层，避免在异常目录结构上跑太久。
fn findFileNamed(
    arena: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    want: []const u8,
    depth: usize,
) ?[]const u8 {
    if (depth > 6) return null;

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const child = fsutil.join(arena, &.{ dir_path, entry.name }) catch continue;
        switch (entry.kind) {
            .file => {
                if (std.mem.eql(u8, entry.name, want)) return child;
            },
            .sym_link => {
                // npm 的 node_modules/.bin/<name> 是相对软链接，指向真正的入口文件。
                // 必须跟进去确认不是悬空的，否则记进锁里的 bin 根本执行不了。
                if (std.mem.eql(u8, entry.name, want) and fsutil.exists(io, child)) return child;
            },
            .directory => {
                if (findFileNamed(arena, io, child, want, depth + 1)) |found| return found;
            },
            else => {},
        }
    }
    return null;
}

/// 安装包的 SHA256 若还在缓存里就复算，否则退化为 `-`。
/// github-release 的 lock 记录的是安装包哈希，go/npm 这类包管理器装的记录的是
/// 二进制哈希，这里按 install 的两条路径分别还原。
fn shaFor(
    arena: std.mem.Allocator,
    io: Io,
    meta: registry.ServerMeta,
    version: []const u8,
    bin_path: []const u8,
    cache_dir: []const u8,
) !Sha {
    if (meta.install_type.isPackageManager()) {
        const hex = download.fileSha256Hex(io, bin_path) catch return .{ .value = "-", .source = "-" };
        return .{ .value = try arena.dupe(u8, &hex), .source = "bin" };
    }

    const os = platform.currentOs() catch null;
    const arch = platform.currentArch() catch null;
    if (os != null and arch != null) {
        const asset = registry.assetName(arena, meta, version, os.?, arch.?) catch null;
        if (asset) |a| {
            const cached = fsutil.join(arena, &.{ cache_dir, a }) catch null;
            if (cached) |c| {
                if (fsutil.exists(io, c)) {
                    const hex = download.fileSha256Hex(io, c) catch
                        return .{ .value = "-", .source = "-" };
                    return .{ .value = try arena.dupe(u8, &hex), .source = "cache" };
                }
            }
        }
    }
    return .{ .value = "-", .source = "-" };
}

fn statOf(io: Io, path: []const u8) ?Io.File.Stat {
    var f = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    return f.stat(io) catch null;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "目录名解析与版本提取" {
    try testing.expectEqualStrings("0.17.0", extractVersionFromDir("/h/servers/zls@0.17.0"));
    try testing.expectEqualStrings("3.19.2", extractVersionFromDir("/h/servers/lua-language-server@3.19.2"));
    // 没有 @ 时原样返回，交给调用方判空
    try testing.expectEqualStrings("weird", extractVersionFromDir("/h/servers/weird"));
}

test "空 servers 目录返回空报告" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const r = try scan(arena, io, home, &lock);
    try testing.expect(r.isEmpty());
}

test "非 name@version 目录与未知 LSP 被跳过" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const servers = try std.mem.concat(testing.allocator, u8, &.{ home, "/servers" });
    defer testing.allocator.free(servers);
    try Io.Dir.cwd().createDirPath(io, servers);

    for ([_][]const u8{ "no-at-sign", "nosuchlsp@1.0.0" }) |n| {
        const p = try std.mem.concat(testing.allocator, u8, &.{ servers, "/", n });
        defer testing.allocator.free(p);
        try Io.Dir.cwd().createDirPath(io, p);
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const r = try scan(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 0), r.recovered.len);
    try testing.expectEqual(@as(usize, 2), r.skipped.len);
}

test "已有记录不被重复恢复" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const servers = try std.mem.concat(testing.allocator, u8, &.{ home, "/servers" });
    defer testing.allocator.free(servers);
    const dir = try std.mem.concat(testing.allocator, u8, &.{ servers, "/zls@0.17.0" });
    defer testing.allocator.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    try lock.put("zls", .{
        .version = "0.17.0",
        .sha256 = "-",
        .path = try arena.dupe(u8, dir),
        .bin = "",
        .installed_at = 0,
    });

    const r = try scan(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 0), r.recovered.len);
    try testing.expectEqual(@as(usize, 0), r.skipped.len);
}

test "adopt 为已存在的版本构造条目" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try tmp.dir.createDirPath(io, "servers/zls@0.17.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "servers/zls@0.17.0/zls", .data = "x" });

    const e = try adopt(arena, io, home, "zls", "0.17.0");
    try testing.expectEqualStrings("0.17.0", e.version);
    try testing.expectEqualStrings(
        try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0" }),
        e.path,
    );
    try testing.expectEqualStrings(
        try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0", "zls" }),
        e.bin,
    );
    // 缓存里没有安装包，sha256 退化为 "-"
    try testing.expectEqualStrings("-", e.sha256);
}

test "adopt 目录不存在时报 VersionNotInstalled" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try testing.expectError(
        error.VersionNotInstalled,
        adopt(arena, io, home, "zls", "0.99.0"),
    );
}

test "adopt 未知 LSP 报 UnknownServer" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try testing.expectError(
        error.UnknownServer,
        adopt(arena, io, home, "no-such-lsp", "1.0.0"),
    );
}
