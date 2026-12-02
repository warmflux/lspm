//! resolve：把「registry 默认值 + 用户配置 + 安装状态」合并成编辑器可直接消费的结构。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");
const config = @import("config.zig");
const lock_mod = @import("lock.zig");
const fsutil = @import("fsutil.zig");
const jsonw = @import("jsonw.zig");
const yaml_min = @import("yaml_min.zig");

pub const EnvPair = config.EnvPair;

pub const Resolved = struct {
    name: []const u8,
    version: []const u8,
    bin_path: []const u8,
    args: []const []const u8,
    env: []const EnvPair,
    settings: ?yaml_min.Value,
    install_valid: bool,
};

/// 合并配置。`lock` 为已安装记录，`cfg` 为该 LSP 的用户配置（可为 null）。
pub fn resolve(
    arena: std.mem.Allocator,
    io: Io,
    meta: registry.ServerMeta,
    lock: *const lock_mod.Lock,
    cfg: ?config.ServerConfig,
) !Resolved {
    const entry = lock.get(meta.name);

    // 版本：已安装优先，其次用户指定
    const version: []const u8 = if (entry) |e|
        e.version
    else if (cfg) |c|
        (c.version orelse "unknown")
    else
        "unknown";

    const bin_path: []const u8 = if (entry) |e| e.bin else "";
    const install_valid = bin_path.len > 0 and fsutil.exists(io, bin_path);

    // 参数：用户配置整体替换默认值
    const args: []const []const u8 = if (cfg) |c| (c.args orelse meta.default_args) else meta.default_args;

    // 环境变量：键级增量覆盖
    const env = try mergeEnv(arena, meta.default_env, if (cfg) |c| c.env else &.{});

    // settings：用户配置原样透传
    const settings: ?yaml_min.Value = if (cfg) |c| c.settings else null;

    return .{
        .name = meta.name,
        .version = version,
        .bin_path = bin_path,
        .args = args,
        .env = env,
        .settings = settings,
        .install_valid = install_valid,
    };
}

fn mergeEnv(
    arena: std.mem.Allocator,
    defaults: []const registry.ServerMeta.EnvPair,
    overrides: []const EnvPair,
) ![]const EnvPair {
    var out: std.ArrayList(EnvPair) = .empty;
    for (defaults) |d| try out.append(arena, .{ .key = d.key, .value = d.value });
    for (overrides) |o| {
        var replaced = false;
        for (out.items) |*e| {
            if (std.mem.eql(u8, e.key, o.key)) {
                e.value = o.value;
                replaced = true;
                break;
            }
        }
        if (!replaced) try out.append(arena, o);
    }
    return out.toOwnedSlice(arena);
}

/// 输出标准 JSON（字段顺序固定，便于快照比对）。
pub fn writeJson(w: *std.Io.Writer, r: Resolved) !void {
    try w.writeAll("{\"name\":");
    try jsonw.writeString(w, r.name);
    try w.writeAll(",\"version\":");
    try jsonw.writeString(w, r.version);
    try w.writeAll(",\"bin_path\":");
    try jsonw.writeString(w, r.bin_path);

    try w.writeAll(",\"args\":[");
    for (r.args, 0..) |a, i| {
        if (i > 0) try w.writeAll(",");
        try jsonw.writeString(w, a);
    }
    try w.writeAll("]");

    try w.writeAll(",\"env\":{");
    for (r.env, 0..) |e, i| {
        if (i > 0) try w.writeAll(",");
        try jsonw.writeString(w, e.key);
        try w.writeByte(':');
        try jsonw.writeString(w, e.value);
    }
    try w.writeAll("}");

    try w.writeAll(",\"settings\":");
    if (r.settings) |s| {
        try jsonw.writeValue(w, s);
    } else {
        try w.writeAll("{}");
    }

    try w.print(",\"install_valid\":{s}}}\n", .{if (r.install_valid) "true" else "false"});
}

/// 人类可读输出。
pub fn writeText(w: *std.Io.Writer, r: Resolved) !void {
    try w.print("name          {s}\n", .{r.name});
    try w.print("version       {s}\n", .{r.version});
    try w.print("bin_path      {s}\n", .{if (r.bin_path.len > 0) r.bin_path else "（未安装）"});
    try w.print("install_valid {s}\n", .{if (r.install_valid) "true" else "false"});

    try w.writeAll("args          ");
    if (r.args.len == 0) {
        try w.writeAll("（无）");
    } else {
        for (r.args, 0..) |a, i| {
            if (i > 0) try w.writeByte(' ');
            try w.writeAll(a);
        }
    }
    try w.writeByte('\n');

    try w.writeAll("env           ");
    if (r.env.len == 0) {
        try w.writeAll("（无）");
    } else {
        for (r.env, 0..) |e, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s}={s}", .{ e.key, e.value });
        }
    }
    try w.writeByte('\n');
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

fn fakeMeta() registry.ServerMeta {
    return .{
        .name = "zls",
        .display_name = "Zig Language Server",
        .os_support = &.{"linux"},
        .install_type = .github_release,
        .repo = "zigtools/zls",
        .asset_template = "zls-{{arch}}-{{os}}.tar.xz",
        .binary_path = "zls",
        .arch_map = &.{},
        .checksum_type = "sha256",
        .default_args = &.{},
        .default_env = &.{
            .{ .key = "A", .value = "1" },
            .{ .key = "B", .value = "2" },
        },
    };
}

test "未安装时 install_valid 为 false" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const r = try resolve(arena, testing.io, fakeMeta(), &lock, null);

    try testing.expectEqualStrings("zls", r.name);
    try testing.expectEqualStrings("unknown", r.version);
    try testing.expectEqualStrings("", r.bin_path);
    try testing.expect(!r.install_valid);
    try testing.expectEqual(@as(usize, 2), r.env.len);
}

test "用户配置覆盖默认 env 与 args" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const cfg = config.ServerConfig{
        .args = &.{ "--enable-autofix", "-x" },
        .env = &.{
            .{ .key = "B", .value = "changed" },
            .{ .key = "C", .value = "3" },
        },
    };

    const r = try resolve(arena, testing.io, fakeMeta(), &lock, cfg);
    try testing.expectEqual(@as(usize, 2), r.args.len);
    try testing.expectEqualStrings("--enable-autofix", r.args[0]);

    try testing.expectEqual(@as(usize, 3), r.env.len);
    try testing.expectEqualStrings("1", r.env[0].value);
    try testing.expectEqualStrings("changed", r.env[1].value);
    try testing.expectEqualStrings("C", r.env[2].key);
}

test "JSON 输出结构固定" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var lock = lock_mod.Lock.init(arena);
    const r = try resolve(arena, testing.io, fakeMeta(), &lock, null);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeJson(&aw.writer, r);

    try testing.expectEqualStrings(
        "{\"name\":\"zls\",\"version\":\"unknown\",\"bin_path\":\"\",\"args\":[],\"env\":{\"A\":\"1\",\"B\":\"2\"},\"settings\":{},\"install_valid\":false}\n",
        aw.written(),
    );
}

test "settings 原样透传" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try yaml_min.parse(arena, "enable_autofix: true\n");
    var lock = lock_mod.Lock.init(arena);
    const cfg = config.ServerConfig{ .settings = doc };

    const r = try resolve(arena, testing.io, fakeMeta(), &lock, cfg);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeJson(&aw.writer, r);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"settings\":{\"enable_autofix\":true}") != null);
}
