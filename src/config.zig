//! 用户配置：加载 `~/.lspm/config.yaml` 并提供按 LSP 的查询。
//!
//! 双层配置模型的「上层」（PLAN.md 阶段三）：
//!   registry 默认值（下层）  ←  config.yaml 覆盖（上层）

const std = @import("std");
const Io = std.Io;
const yaml_min = @import("yaml_min.zig");

pub const EnvPair = struct { key: []const u8, value: []const u8 };

pub const ServerConfig = struct {
    /// 期望版本（`latest` 或具体 tag）；为空表示未指定。
    version: ?[]const u8 = null,
    /// 进程启动参数；`null` 表示未配置（沿用 registry 默认）。
    args: ?[]const []const u8 = null,
    /// 环境变量增量覆盖（键级）。
    env: []const EnvPair = &.{},
    /// LSP 协议 settings，原样透传，lspm 不解释语义。
    settings: ?yaml_min.Value = null,
};

pub const Config = struct {
    arena: std.mem.Allocator,
    proxy: ?[]const u8 = null,
    /// 下载镜像前缀，例如 `https://ghproxy.net/`；为空则直连 GitHub。
    mirror: ?[]const u8 = null,
    auto_check_update: bool = false,
    /// 配置文件存在但解析失败时的错误名；正常为 null。
    /// 解析失败会退化成空配置，调用方应据此提示用户。
    parse_error: ?[]const u8 = null,
    servers: std.StringArrayHashMapUnmanaged(ServerConfig) = .empty,

    pub fn init(arena: std.mem.Allocator) Config {
        return .{ .arena = arena };
    }

    pub fn get(self: *const Config, name: []const u8) ?ServerConfig {
        return self.servers.get(name);
    }

    pub fn count(self: *const Config) usize {
        return self.servers.count();
    }

    /// 实际生效的代理：配置里的 `global.proxy` 优先，
    /// 否则回退到环境变量 `https_proxy` / `HTTPS_PROXY` / `http_proxy` / `HTTP_PROXY`。
    /// 全都为空返回 null（直连）。
    pub fn effectiveProxy(self: *const Config, env: *const std.process.Environ.Map) ?[]const u8 {
        if (self.proxy) |p| {
            if (p.len > 0) return p;
        }
        const names = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY" };
        for (names) |n| {
            const v = env.get(n) orelse continue;
            if (v.len > 0) return v;
        }
        return null;
    }

    /// 读取配置文件；不存在或为空返回空配置（不视为错误）。
    pub fn load(arena: std.mem.Allocator, io: Io, path: []const u8) !Config {
        var cfg = Config.init(arena);
        Io.Dir.accessAbsolute(io, path, .{}) catch return cfg;

        var file = try Io.Dir.openFileAbsolute(io, path, .{});
        defer file.close(io);

        var read_buf: [16 * 1024]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        const text = try reader.interface.allocRemaining(arena, .unlimited);

        const doc = yaml_min.parse(arena, text) catch |e| {
            // 配置写错不该让所有命令都失败，但也不能一声不响：
            // 记下原因，由调用方决定是否提示。
            cfg.parse_error = @errorName(e);
            return cfg;
        };

        if (doc.get("global")) |g| {
            if (g.get("proxy")) |p| cfg.proxy = p.asString();
            if (g.get("mirror")) |m| {
                const mv = m.asString();
                if (mv != null and mv.?.len > 0) cfg.mirror = mv;
            }
            if (g.get("auto_check_update")) |a| cfg.auto_check_update = a.asBool() orelse false;
        }

        if (doc.get("servers")) |servers| {
            for (servers.entries()) |e| {
                try cfg.servers.put(arena, e.key, try parseServer(arena, e.value));
            }
        }
        return cfg;
    }
};

fn parseServer(arena: std.mem.Allocator, v: yaml_min.Value) !ServerConfig {
    var sc = ServerConfig{};

    if (v.get("version")) |ver| {
        const s = ver.asString();
        // `latest` 等价于未指定
        if (s != null and !std.mem.eql(u8, s.?, "latest")) sc.version = s;
    }

    if (v.get("args")) |args| {
        sc.args = args.stringList(arena) catch null;
    }

    if (v.get("env")) |env| {
        const entries = env.entries();
        const out = try arena.alloc(EnvPair, entries.len);
        var n: usize = 0;
        for (entries) |pair| {
            const value = pair.value.asString() orelse continue;
            out[n] = .{ .key = pair.key, .value = value };
            n += 1;
        }
        sc.env = out[0..n];
    }

    if (v.get("settings")) |s| sc.settings = s;

    return sc;
}

/// 合并两层服务器配置，`override` 覆盖 `base`。
/// 规则与全局配置一致：`args` 整体替换，`env` 键级覆盖，`settings` 整体替换。
/// 两层都为 null 时返回 null（表示「未配置」，交给 registry 默认值）。
pub fn mergeServer(
    arena: std.mem.Allocator,
    base: ?ServerConfig,
    override: ?ServerConfig,
) !?ServerConfig {
    if (base == null and override == null) return null;
    if (override == null) return base;
    const b = base orelse ServerConfig{};
    const o = override.?;

    var out = ServerConfig{
        .version = o.version orelse b.version,
        .args = o.args orelse b.args,
        .settings = o.settings orelse b.settings,
    };

    if (b.env.len == 0) {
        out.env = o.env;
    } else if (o.env.len == 0) {
        out.env = b.env;
    } else {
        var list: std.ArrayList(EnvPair) = .empty;
        try list.appendSlice(arena, b.env);
        for (o.env) |ov| {
            var replaced = false;
            for (list.items) |*e| {
                if (std.mem.eql(u8, e.key, ov.key)) {
                    e.value = ov.value;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try list.append(arena, ov);
        }
        out.env = try list.toOwnedSlice(arena);
    }

    return out;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "解析完整配置" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\global:
        \\  proxy: "http://127.0.0.1:7890"
        \\  auto_check_update: true
        \\servers:
        \\  zls:
        \\    version: latest
        \\    args: ["--enable-autofix"]
        \\    env:
        \\      ZLS_LOG: debug
        \\    settings:
        \\      enable_autofix: true
        \\  clangd:
        \\    version: "23.1.0"
    ;

    const doc = try yaml_min.parse(arena, src);
    // 直接复用 load 的解析逻辑需要文件，这里改为断言底层结构
    const servers = doc.get("servers").?;
    try testing.expectEqual(@as(usize, 2), servers.entries().len);

    const zls = try parseServer(arena, servers.get("zls").?);
    try testing.expect(zls.version == null); // latest → null
    try testing.expectEqualStrings("--enable-autofix", zls.args.?[0]);
    try testing.expectEqualStrings("debug", zls.env[0].value);
    try testing.expect(zls.settings != null);

    const clangd = try parseServer(arena, servers.get("clangd").?);
    try testing.expectEqualStrings("23.1.0", clangd.version.?);
    try testing.expect(clangd.args == null);
}

test "解析 mirror 与空值忽略" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "c.yaml", .data = 
        \\global:
        \\  mirror: "https://ghproxy.net/"
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPathFile(io, "c.yaml", &path_buf)];

    const cfg = try Config.load(arena, io, path);
    try testing.expectEqualStrings("https://ghproxy.net/", cfg.mirror.?);
}

test "配置文件不存在时返回空配置" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = try Config.load(arena, testing.io, "/nonexistent/config.yaml");
    try testing.expectEqual(@as(usize, 0), cfg.count());
    try testing.expect(cfg.proxy == null);
}

test "从临时文件加载配置" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "config.yaml", .data = 
        \\global:
        \\  proxy: "http://p:1"
        \\servers:
        \\  zls:
        \\    args: ["-x"]
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPathFile(io, "config.yaml", &path_buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = try Config.load(arena, io, path);
    try testing.expectEqualStrings("http://p:1", cfg.proxy.?);
    try testing.expectEqual(@as(usize, 1), cfg.count());
    try testing.expectEqualStrings("-x", cfg.get("zls").?.args.?[0]);
}

test "effectiveProxy：配置优先于环境变量" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("https_proxy", "http://from-env:8080");

    var cfg = Config.init(arena);
    cfg.proxy = "http://from-config:7890";
    try testing.expectEqualStrings("http://from-config:7890", cfg.effectiveProxy(&env).?);

    // 配置为空串视同未配置，回退环境变量
    cfg.proxy = "";
    try testing.expectEqualStrings("http://from-env:8080", cfg.effectiveProxy(&env).?);

    cfg.proxy = null;
    try testing.expectEqualStrings("http://from-env:8080", cfg.effectiveProxy(&env).?);
}

test "effectiveProxy：都没有时返回 null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("http_proxy", "");

    const cfg = Config.init(arena);
    try testing.expect(cfg.effectiveProxy(&env) == null);
}

test "YAML 写错时记录 parse_error 而不是静默忽略" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 用 tab 缩进（YAML 不允许），必然解析失败
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.yaml", .data = "global:\n\tproxy: x\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPathFile(io, "bad.yaml", &path_buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const cfg = try Config.load(arena_state.allocator(), io, path);
    try testing.expect(cfg.parse_error != null);
    try testing.expectEqual(@as(usize, 0), cfg.count());
}

test "配置文件不存在时 parse_error 为 null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const cfg = try Config.load(arena_state.allocator(), testing.io, "/nonexistent/config.yaml");
    try testing.expect(cfg.parse_error == null);
}

test "mergeServer：两层都为空时返回 null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    try testing.expect(try mergeServer(arena_state.allocator(), null, null) == null);
}

test "mergeServer：只有 base 时原样返回" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = ServerConfig{ .version = "1.0.0", .args = &.{"--a"} };
    const m = (try mergeServer(arena, base, null)).?;
    try testing.expectEqualStrings("1.0.0", m.version.?);
    try testing.expectEqualStrings("--a", m.args.?[0]);
}

test "mergeServer：args 整体替换而非拼接" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = ServerConfig{ .args = &.{ "--a", "--b" } };
    const over = ServerConfig{ .args = &.{"--only"} };
    const m = (try mergeServer(arena, base, over)).?;
    try testing.expectEqual(@as(usize, 1), m.args.?.len);
    try testing.expectEqualStrings("--only", m.args.?[0]);
}

test "mergeServer：env 键级覆盖且保留未覆盖的键" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = ServerConfig{ .env = &.{
        .{ .key = "A", .value = "1" },
        .{ .key = "B", .value = "2" },
    } };
    const over = ServerConfig{ .env = &.{
        .{ .key = "B", .value = "20" },
        .{ .key = "C", .value = "3" },
    } };

    const m = (try mergeServer(arena, base, over)).?;
    try testing.expectEqual(@as(usize, 3), m.env.len);

    const get = struct {
        fn f(env: []const EnvPair, k: []const u8) ?[]const u8 {
            for (env) |e| if (std.mem.eql(u8, e.key, k)) return e.value;
            return null;
        }
    }.f;
    try testing.expectEqualStrings("1", get(m.env, "A").?);
    try testing.expectEqualStrings("20", get(m.env, "B").?);
    try testing.expectEqualStrings("3", get(m.env, "C").?);
}

test "mergeServer：version 与 settings 由 override 优先" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const a2 = arena2.allocator();
    const base_settings = try yaml_min.parse(a2, "x: 1\n");
    const over_settings = try yaml_min.parse(a2, "x: 2\n");

    const base = ServerConfig{ .version = "1.0.0", .settings = base_settings };
    const over = ServerConfig{ .version = "2.0.0", .settings = over_settings };

    const m = (try mergeServer(arena, base, over)).?;
    try testing.expectEqualStrings("2.0.0", m.version.?);
    try testing.expectEqual(@as(i64, 2), m.settings.?.get("x").?.asInt().?);
}
