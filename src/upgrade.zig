//! 版本升级：对比已装版本与上游最新 release，决定是否重装。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");
const download = @import("download.zig");

pub const Action = enum {
    up_to_date,
    upgrade,
    /// 上游最新版本无法查询（网络或该 LSP 不走 release 分发）。
    unknown,

    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .up_to_date => "已是最新",
            .upgrade => "可升级",
            .unknown => "无法查询",
        };
    }
};

pub const Check = struct {
    action: Action,
    current: []const u8,
    latest: []const u8 = "",
};

/// 查询上游最新版本并与当前版本比较。
/// 只做等值比较：不做 semver 排序（上游 tag 命名不统一，比较大小易误判）。
pub fn check(
    arena: std.mem.Allocator,
    io: Io,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    current: []const u8,
    proxy: ?[]const u8,
) Check {
    return switch (meta.install_type) {
        .github_release => checkGithub(arena, io, meta, current, proxy),
        .go_install => checkGoModule(arena, io, gpa, meta, current),
        .npm_install => checkNpm(io, gpa, meta, current, proxy),
        else => .{ .action = .unknown, .current = current },
    };
}

fn checkGithub(
    arena: std.mem.Allocator,
    io: Io,
    meta: registry.ServerMeta,
    current: []const u8,
    proxy: ?[]const u8,
) Check {
    const tag = download.latestReleaseTag(io, arena, meta.repo, proxy) catch {
        return .{ .action = .unknown, .current = current };
    };
    return verdict(registry.normalizeVersion(tag), current);
}

/// go-install 类型没有 release 可查，改问模块代理要 `@latest` 的版本号。
/// `go list -m` 只解析版本，不下载源码，通常几百毫秒。
fn checkGoModule(
    arena: std.mem.Allocator,
    io: Io,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    current: []const u8,
) Check {
    if (meta.package.len == 0) return .{ .action = .unknown, .current = current };

    const spec = std.fmt.allocPrint(arena, "{s}@latest", .{meta.package}) catch
        return .{ .action = .unknown, .current = current };

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "go", "list", "-m", "-f", "{{.Version}}", spec },
        .stdout_limit = Io.Limit.limited(4096),
        .stderr_limit = Io.Limit.limited(4096),
    }) catch return .{ .action = .unknown, .current = current };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        return .{ .action = .unknown, .current = current };
    }
    const raw = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (raw.len == 0) return .{ .action = .unknown, .current = current };

    return verdict(registry.normalizeVersion(raw), current);
}

/// npm 包的版本问 `npm view <pkg> version`：只读 registry 元数据，
/// 不下载 tarball，通常几百毫秒。
fn checkNpm(
    io: Io,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    current: []const u8,
    proxy: ?[]const u8,
) Check {
    if (meta.package.len == 0) return .{ .action = .unknown, .current = current };

    var child_env = std.process.Environ.Map.init(gpa);
    defer child_env.deinit();
    if (proxy) |p| {
        child_env.put("npm_config_proxy", p) catch
            return .{ .action = .unknown, .current = current };
        child_env.put("npm_config_https_proxy", p) catch
            return .{ .action = .unknown, .current = current };
    }

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "npm", "view", meta.package, "version" },
        .environ_map = &child_env,
        .stdout_limit = Io.Limit.limited(4096),
        .stderr_limit = Io.Limit.limited(4096),
    }) catch return .{ .action = .unknown, .current = current };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        return .{ .action = .unknown, .current = current };
    }

    // 正常情况下是一行版本号；包被废弃或查询到多条时取第一行，去掉引号
    const first = std.mem.trim(u8, firstLine(res.stdout), " \t\r\n'\"");
    if (first.len == 0) return .{ .action = .unknown, .current = current };

    return verdict(registry.normalizeVersion(first), current);
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return trimmed[0..end];
}

fn verdict(latest: []const u8, current: []const u8) Check {
    const action: Action = if (std.mem.eql(u8, latest, current)) .up_to_date else .upgrade;
    return .{ .action = action, .current = current, .latest = latest };
}

// ---------------------------------------------------------------------------
// 测试（不触网）
// ---------------------------------------------------------------------------

const testing = std.testing;

test "不支持的安装类型标记为 unknown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta = try registry.find(arena, "zls");
    meta.install_type = .build_from_source;

    const c = check(arena, testing.io, testing.allocator, meta, "0.17.0", null);
    try testing.expectEqual(Action.unknown, c.action);
    try testing.expectEqualStrings("0.17.0", c.current);
}

test "go-install 缺 package 时标记为 unknown（不触网）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta = try registry.find(arena, "gopls");
    meta.package = "";

    const c = check(arena, testing.io, testing.allocator, meta, "0.24.0", null);
    try testing.expectEqual(Action.unknown, c.action);
}

test "npm-install 缺 package 时标记为 unknown（不触网）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var meta = try registry.find(arena, "pyright");
    meta.package = "";

    const c = check(arena, testing.io, testing.allocator, meta, "1.1.414", null);
    try testing.expectEqual(Action.unknown, c.action);
    try testing.expectEqualStrings("1.1.414", c.current);
}

test "verdict 只做等值比较" {
    const same = verdict("0.17.0", "0.17.0");
    try testing.expectEqual(Action.up_to_date, same.action);
    try testing.expectEqualStrings("0.17.0", same.latest);

    const diff = verdict("0.18.0", "0.17.0");
    try testing.expectEqual(Action.upgrade, diff.action);
    try testing.expectEqualStrings("0.18.0", diff.latest);
    try testing.expectEqualStrings("0.17.0", diff.current);
}

test "Action 标签" {
    try testing.expectEqualStrings("已是最新", Action.up_to_date.label());
    try testing.expectEqualStrings("可升级", Action.upgrade.label());
    try testing.expectEqualStrings("无法查询", Action.unknown.label());
}
