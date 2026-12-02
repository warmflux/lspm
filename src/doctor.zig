//! 健康检测：确认已安装的 LSP 二进制真的能跑起来。

const std = @import("std");
const Io = std.Io;
const fsutil = @import("fsutil.zig");
const registry = @import("registry.zig");

pub const Status = enum {
    healthy,
    missing,
    not_executable,
    timeout,
    failed,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .healthy => "OK",
            .missing => "MISSING",
            .not_executable => "NOEXEC",
            .timeout => "TIMEOUT",
            .failed => "FAILED",
        };
    }
};

pub const Result = struct {
    status: Status,
    /// 版本行或失败原因摘要（arena 持有）。
    detail: []const u8 = "",
};

/// 探活超时（秒）。
pub const timeout_sec: i64 = 5;

/// 探活：先试 `--version`，失败再试 `version` 子命令。
/// 两类都有：clangd/zls/lua-ls 用 `--version`，gopls 只认 `version`。
///
/// `mode == .none` 时不执行二进制，只校验文件存在且可执行 —— 用于
/// pyright-langserver 这种没有版本开关、一启动就要建 LSP 连接的服务端。
pub fn check(
    arena: std.mem.Allocator,
    io: Io,
    gpa: std.mem.Allocator,
    bin_path: []const u8,
    mode: registry.ProbeMode,
) Result {
    if (bin_path.len == 0) return .{ .status = .missing, .detail = "未安装" };
    if (!fsutil.exists(io, bin_path)) return .{ .status = .missing, .detail = "二进制不存在" };

    if (mode == .none) return staticCheck(io, bin_path);

    const by_flag = probe(arena, io, gpa, bin_path, "--version");
    if (by_flag.status == .healthy) return by_flag;

    const by_sub = probe(arena, io, gpa, bin_path, "version");
    if (by_sub.status == .healthy) return by_sub;

    // 两种都失败：优先返回更能说明问题的那个（有输出内容的）
    if (by_flag.detail.len > 0) return by_flag;
    return by_sub;
}

/// 不执行二进制，只确认「存在且可执行」。
fn staticCheck(io: Io, bin_path: []const u8) Result {
    var f = Io.Dir.openFileAbsolute(io, bin_path, .{}) catch
        return .{ .status = .not_executable, .detail = "无法打开二进制" };
    defer f.close(io);

    const st = f.stat(io) catch return .{ .status = .failed, .detail = "无法读取文件状态" };
    const mode: u32 = @intCast(@backingInt(st.permissions));
    if (mode & 0o111 == 0) return .{ .status = .not_executable, .detail = "没有可执行权限" };

    return .{ .status = .healthy, .detail = "静态校验通过（该二进制无版本开关）" };
}

fn probe(
    arena: std.mem.Allocator,
    io: Io,
    gpa: std.mem.Allocator,
    bin_path: []const u8,
    arg: []const u8,
) Result {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ bin_path, arg },
        .stdout_limit = Io.Limit.limited(4096),
        .stderr_limit = Io.Limit.limited(4096),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(timeout_sec), .clock = .awake } },
    }) catch |e| return spawnFailure(arena, e);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    const ok = result.term == .exited and result.term.exited == 0;
    const text = if (result.stdout.len > 0) result.stdout else result.stderr;
    const line = firstLine(text);

    if (ok) {
        return .{ .status = .healthy, .detail = arena.dupe(u8, line) catch "" };
    }
    const detail: []const u8 = if (line.len > 0)
        (arena.dupe(u8, line) catch "执行失败")
    else
        (std.fmt.allocPrint(arena, "退出状态: {s}", .{@tagName(result.term)}) catch "执行失败");
    return .{ .status = .failed, .detail = detail };
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t\r");
}

/// 把启动失败的错误翻译成状态 + 给人看的话。
///
/// 特别处理 `StreamTooLong`：输出超过 4KB 说明这二进制根本不认这个参数、
/// 直接开喷了（node 系 server 拿 `--version` 去跑就会打印整段崩溃栈）。
/// 裸的错误名对用户没有意义。
fn spawnFailure(arena: std.mem.Allocator, e: anyerror) Result {
    const status: Status = switch (e) {
        error.Timeout => .timeout,
        error.FileNotFound => .missing,
        error.AccessDenied => .not_executable,
        else => .failed,
    };
    const detail: []const u8 = switch (e) {
        error.StreamTooLong => "输出超过 4KB（该二进制可能不认 --version）",
        else => arena.dupe(u8, @errorName(e)) catch "?",
    };
    return .{ .status = status, .detail = detail };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "不存在的二进制报 missing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "/nonexistent/lspm-bin", .auto);
    try testing.expectEqual(Status.missing, r.status);
}

test "空路径报 missing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "", .auto);
    try testing.expectEqual(Status.missing, r.status);
}

test "可执行脚本被判定为 healthy" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 用 /bin/true 模拟「支持 --version 且退出码 0」的二进制
    if (!std.fs.path.isAbsolute("/bin/true")) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, io, testing.allocator, "/bin/true", .auto);
    try testing.expectEqual(Status.healthy, r.status);
}

test "退出码非 0 判定为 failed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "/bin/false", .auto);
    try testing.expectEqual(Status.failed, r.status);
}

test "输出超过上限时报 failed，并翻译成可读提示" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = spawnFailure(arena, error.StreamTooLong);
    try testing.expectEqual(Status.failed, r.status);
    try testing.expect(std.mem.indexOf(u8, r.detail, "4KB") != null);
}

test "启动失败的错误映射到对应状态" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(Status.timeout, spawnFailure(arena, error.Timeout).status);
    try testing.expectEqual(Status.missing, spawnFailure(arena, error.FileNotFound).status);
    try testing.expectEqual(Status.not_executable, spawnFailure(arena, error.AccessDenied).status);

    // 没专门翻译的错误保留原名，便于排查
    const other = spawnFailure(arena, error.Unexpected);
    try testing.expectEqual(Status.failed, other.status);
    try testing.expectEqualStrings("Unexpected", other.detail);
}

test "probe=none 只做静态校验，不执行二进制" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // /bin/false 执行会返回非 0；静态校验只看可执行位，所以这里应是 healthy
    const ok = check(arena, testing.io, testing.allocator, "/bin/false", .none);
    try testing.expectEqual(Status.healthy, ok.status);
    try testing.expect(std.mem.indexOf(u8, ok.detail, "静态校验") != null);
}

test "probe=none 时不可执行的文件报 NOEXEC" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "noexec", .data = "#!/bin/sh\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.mem.concat(arena, u8, &.{ dir, "/noexec" });

    const r = check(arena, io, testing.allocator, path, .none);
    try testing.expectEqual(Status.not_executable, r.status);
}

test "firstLine 取首行" {
    try testing.expectEqualStrings("abc", firstLine("abc\ndef\n"));
    try testing.expectEqualStrings("abc", firstLine("  abc  "));
    try testing.expectEqualStrings("", firstLine("\n\n"));
}
