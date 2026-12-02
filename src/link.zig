//! 稳定的二进制入口：`<home>/bin/<name>` 软链接到当前已装版本。
//!
//! 编辑器配置（Zed / Neovim / VS Code / Emacs）只接受一条**绝对路径**，
//! 而 `servers/<name>@<ver>/…` 每次升级都会变，写进配置就必然过期。
//! 这里维护一层软链接，把「当前版本」这件事收敛成一条不变的路径：
//! `~/.lspm/bin/rust-analyzer`。
//!
//! 链接指向 lock 里记录的 `bin`，所以 `install` / `uninstall` / `upgrade`
//! 之后重跑一次 `refresh` 即可保持一致。

const std = @import("std");
const Io = std.Io;

const fsutil = @import("fsutil.zig");
const lock_mod = @import("lock.zig");
const registry = @import("registry.zig");

pub const Skipped = struct {
    name: []const u8,
    reason: []const u8,
};

pub const Report = struct {
    /// `<home>/bin` 的绝对路径。
    dir: []const u8 = "",
    /// 本次建立/更新的链接名。
    linked: []const []const u8 = &.{},
    /// 因对应 LSP 已卸载而清掉的旧链接名。
    removed: []const []const u8 = &.{},
    /// 有记录但链接不出来的条目。
    skipped: []const Skipped = &.{},
};

/// 重建 `<home>/bin` 下的全部软链接，并清掉已卸载 LSP 留下的陈旧链接。
pub fn refresh(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    lock: *const lock_mod.Lock,
) !Report {
    const dir = try fsutil.join(arena, &.{ home, "bin" });
    try Io.Dir.cwd().createDirPath(io, dir);

    // bin_links 来自 registry，拿不到用户目录时退回内置条目
    const catalog = registry.Catalog.load(arena, io, home) catch
        try registry.Catalog.loadBuiltins(arena);

    var linked: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;

    var it = lock.servers.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        const entry = kv.value_ptr.*;

        if (entry.bin.len == 0 or !fsutil.exists(io, entry.bin)) {
            try skipped.append(arena, .{ .name = name, .reason = "二进制不存在" });
            continue;
        }

        const link_path = try fsutil.join(arena, &.{ dir, name });
        // symLink 不覆盖已存在条目，先删旧的（不存在时的 NotFound 忽略）
        Io.Dir.deleteFileAbsolute(io, link_path) catch {};
        try Io.Dir.symLinkAbsolute(io, entry.bin, link_path, .{});
        try linked.append(arena, name);

        // 一个安装包提供多个 server 时，额外挂几条链接：
        // 目标是与主二进制同目录下的另一个文件。
        const meta = catalog.find(name) catch continue;
        if (meta.bin_links.len == 0) continue;
        const bin_dir = std.fs.path.dirname(entry.bin) orelse continue;

        for (meta.bin_links) |bl| {
            const target = try fsutil.join(arena, &.{ bin_dir, bl.bin });
            if (!fsutil.exists(io, target)) {
                try skipped.append(arena, .{ .name = bl.name, .reason = "同目录下没有该文件" });
                continue;
            }
            const alias_path = try fsutil.join(arena, &.{ dir, bl.name });
            Io.Dir.deleteFileAbsolute(io, alias_path) catch {};
            try Io.Dir.symLinkAbsolute(io, target, alias_path, .{});
            try linked.append(arena, bl.name);
        }
    }

    // 先收集再删除：边遍历边删会让 readdir 漏条目
    var stale: std.ArrayList([]const u8) = .empty;
    if (Io.Dir.cwd().openDir(io, dir, .{ .iterate = true })) |opened| {
        var d = opened;
        defer d.close(io);
        var iter = d.iterate();
        while (try iter.next(io)) |item| {
            if (inList(linked.items, item.name)) continue;
            try stale.append(arena, try arena.dupe(u8, item.name));
        }
    } else |_| {}

    var removed: std.ArrayList([]const u8) = .empty;
    for (stale.items) |name| {
        const path = try fsutil.join(arena, &.{ dir, name });
        Io.Dir.deleteFileAbsolute(io, path) catch continue;
        try removed.append(arena, name);
    }

    return .{
        .dir = dir,
        .linked = try linked.toOwnedSlice(arena),
        .removed = try removed.toOwnedSlice(arena),
        .skipped = try skipped.toOwnedSlice(arena),
    };
}

fn inList(list: []const []const u8, want: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, want)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "为每条记录建立软链接并清理陈旧链接" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    // 两个真实的「二进制」文件
    try tmp.dir.createDirPath(io, "servers/zls@0.17.0");
    try tmp.dir.createDirPath(io, "servers/gopls@0.24.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "servers/zls@0.17.0/zls", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "servers/gopls@0.24.0/gopls", .data = "#!/bin/sh\n" });

    const zls_bin = try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0", "zls" });
    const gopls_bin = try fsutil.join(arena, &.{ home, "servers", "gopls@0.24.0", "gopls" });

    var lock = lock_mod.Lock.init(arena);
    try lock.put("zls", .{
        .version = "0.17.0",
        .sha256 = "-",
        .path = try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0" }),
        .bin = zls_bin,
        .installed_at = 0,
    });
    try lock.put("gopls", .{
        .version = "0.24.0",
        .sha256 = "-",
        .path = try fsutil.join(arena, &.{ home, "servers", "gopls@0.24.0" }),
        .bin = gopls_bin,
        .installed_at = 0,
    });

    const r = try refresh(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 2), r.linked.len);
    try testing.expectEqual(@as(usize, 0), r.removed.len);

    const zls_link = try fsutil.join(arena, &.{ home, "bin", "zls" });
    try testing.expect(fsutil.exists(io, zls_link));

    // 链接内容应指向版本化路径
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, zls_link, &link_buf);
    try testing.expectEqualStrings(zls_bin, link_buf[0..n]);

    // 卸载 gopls 后再 refresh：链接应被清掉，zls 保留
    _ = lock.servers.orderedRemove("gopls");
    const r2 = try refresh(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 1), r2.linked.len);
    try testing.expectEqual(@as(usize, 1), r2.removed.len);
    try testing.expectEqualStrings("gopls", r2.removed[0]);
    try testing.expect(!fsutil.exists(io, try fsutil.join(arena, &.{ home, "bin", "gopls" })));
}

test "二进制缺失时跳过而不是报错" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var lock = lock_mod.Lock.init(arena);
    try lock.put("ghost", .{
        .version = "1.0.0",
        .sha256 = "-",
        .path = "/nonexistent/ghost@1.0.0",
        .bin = "/nonexistent/ghost@1.0.0/ghost",
        .installed_at = 0,
    });

    const r = try refresh(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 0), r.linked.len);
    try testing.expectEqual(@as(usize, 1), r.skipped.len);
    try testing.expectEqualStrings("ghost", r.skipped[0].name);
}

test "重复 refresh 是幂等的" {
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
    var lock = lock_mod.Lock.init(arena);
    try lock.put("zls", .{
        .version = "0.17.0",
        .sha256 = "-",
        .path = try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0" }),
        .bin = try fsutil.join(arena, &.{ home, "servers", "zls@0.17.0", "zls" }),
        .installed_at = 0,
    });

    _ = try refresh(arena, io, home, &lock);
    const second = try refresh(arena, io, home, &lock);
    try testing.expectEqual(@as(usize, 1), second.linked.len);
    try testing.expectEqual(@as(usize, 0), second.removed.len);
}
