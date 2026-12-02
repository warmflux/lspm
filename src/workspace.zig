//! 工作区局部配置：从当前目录向上查找 `.lspm.yaml`。
//!
//! 用途是让「某个项目」覆盖全局配置，例如给这个仓库的 zls 指定不同的 args，
//! 或给 clangd 传一份项目专用的 compile_commands 路径。
//! 文件格式与全局 `config.yaml` 的 `servers:` 段完全一致（`global:` 段会被忽略）。

const std = @import("std");
const Io = std.Io;

const fsutil = @import("fsutil.zig");

pub const file_name = ".lspm.yaml";

/// 向上查找的最大层数。防止在异常深的路径上做无意义的探测。
const max_depth = 32;

/// 取当前工作目录的绝对路径；失败返回 null（不视为致命错误）。
pub fn cwd(arena: std.mem.Allocator, io: Io) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPath(io, &buf) catch return null;
    return arena.dupe(u8, buf[0..n]) catch null;
}

/// 从 `start_dir` 开始逐级向上查找 `.lspm.yaml`，返回绝对路径；找不到返回 null。
/// 只做查找，不解析——解析复用 `config.Config.load`。
pub fn find(arena: std.mem.Allocator, io: Io, start_dir: []const u8) ?[]const u8 {
    if (start_dir.len == 0) return null;

    var dir = start_dir;
    var depth: usize = 0;
    while (depth < max_depth) : (depth += 1) {
        const candidate = std.fs.path.join(arena, &.{ dir, file_name }) catch return null;
        if (fsutil.exists(io, candidate)) return candidate;

        const parent = std.fs.path.dirname(dir) orelse return null;
        // 到达根目录（`/` 或 `C:\`）：dirname 会返回自身，必须停
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
    return null;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "find 在给定目录内命中" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "servers: {}\n" });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try arena.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

    const found = find(arena, io, dir) orelse return error.TestExpectedFound;
    try testing.expect(std.mem.endsWith(u8, found, file_name));
    try testing.expect(std.mem.startsWith(u8, found, dir));
}

test "find 向上层目录查找" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 根放 .lspm.yaml，再建两层子目录，从最深处开始找
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "servers: {}\n" });
    try tmp.dir.createDirPath(io, "a/b/c");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const deep = try std.fs.path.join(arena, &.{ root, "a", "b", "c" });

    const found = find(arena, io, deep) orelse return error.TestExpectedFound;
    const expect = try std.fs.path.join(arena, &.{ root, file_name });
    try testing.expectEqualStrings(expect, found);
}

test "find 找不到时返回 null" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try arena.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

    try testing.expect(find(arena, io, dir) == null);
}

test "find 对空目录返回 null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(find(arena_state.allocator(), testing.io, "") == null);
}
