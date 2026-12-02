//! 健康检测：确认已安装的 LSP 二进制真的能跑起来。

const std = @import("std");
const Io = std.Io;
const fsutil = @import("fsutil.zig");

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
pub fn check(arena: std.mem.Allocator, io: Io, gpa: std.mem.Allocator, bin_path: []const u8) Result {
    if (bin_path.len == 0) return .{ .status = .missing, .detail = "未安装" };
    if (!fsutil.exists(io, bin_path)) return .{ .status = .missing, .detail = "二进制不存在" };

    const by_flag = probe(arena, io, gpa, bin_path, "--version");
    if (by_flag.status == .healthy) return by_flag;

    const by_sub = probe(arena, io, gpa, bin_path, "version");
    if (by_sub.status == .healthy) return by_sub;

    // 两种都失败：优先返回更能说明问题的那个（有输出内容的）
    if (by_flag.detail.len > 0) return by_flag;
    return by_sub;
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
    }) catch |e| {
        const status: Status = switch (e) {
            error.Timeout => .timeout,
            error.FileNotFound => .missing,
            error.AccessDenied => .not_executable,
            else => .failed,
        };
        return .{ .status = status, .detail = arena.dupe(u8, @errorName(e)) catch "?" };
    };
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

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "不存在的二进制报 missing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "/nonexistent/lspm-bin");
    try testing.expectEqual(Status.missing, r.status);
}

test "空路径报 missing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "");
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

    const r = check(arena, io, testing.allocator, "/bin/true");
    try testing.expectEqual(Status.healthy, r.status);
}

test "退出码非 0 判定为 failed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = check(arena, testing.io, testing.allocator, "/bin/false");
    try testing.expectEqual(Status.failed, r.status);
}

test "firstLine 取首行" {
    try testing.expectEqualStrings("abc", firstLine("abc\ndef\n"));
    try testing.expectEqualStrings("abc", firstLine("  abc  "));
    try testing.expectEqualStrings("", firstLine("\n\n"));
}
