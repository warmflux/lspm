//! Registry：LSP 元数据的加载、查询与模板渲染。
//!
//! 元数据在编译期通过 `@embedFile` 内嵌进二进制，运行时零外部文件依赖
//! （PLAN.md §2.4）。

const std = @import("std");
const yaml_min = @import("yaml_min.zig");
const platform = @import("platform.zig");

/// 安装方式。MVP 只实现 `github_release`。
pub const InstallType = enum {
    github_release,
    archive_url,
    go_install,
    build_from_source,

    pub fn parse(text: []const u8) ?InstallType {
        if (std.mem.eql(u8, text, "github-release")) return .github_release;
        if (std.mem.eql(u8, text, "archive-url")) return .archive_url;
        if (std.mem.eql(u8, text, "go-install")) return .go_install;
        if (std.mem.eql(u8, text, "build-from-source")) return .build_from_source;
        return null;
    }
};

pub const ServerMeta = struct {
    name: []const u8,
    display_name: []const u8,
    os_support: []const []const u8,
    install_type: InstallType,
    /// GitHub 仓库 `owner/name`；`archive_url` 方式下为完整 URL。
    repo: []const u8,
    /// `go-install` / `build-from-source` 的包标识，如 `golang.org/x/tools/gopls`。
    package: []const u8 = "",
    /// 资产文件名模板，支持 `{{version}}` / `{{os}}` / `{{arch}}`。
    asset_template: []const u8,
    /// 解压后二进制相对路径，同样支持模板变量。
    binary_path: []const u8,
    /// 架构别名映射：标准名(amd64/arm64) → 上游写法(x64/x86_64/...)。
    arch_map: []const ArchPair,
    checksum_type: []const u8,
    default_args: []const []const u8,
    default_env: []const EnvPair,

    pub const ArchPair = struct { from: []const u8, to: []const u8 };
    pub const EnvPair = struct { key: []const u8, value: []const u8 };

    /// 取该架构在上游资产命名中的写法，未配置则回落到标准名。
    pub fn archToken(self: ServerMeta, arch: platform.Arch) []const u8 {
        const std_token = arch.token();
        for (self.arch_map) |pair| {
            if (std.mem.eql(u8, pair.from, std_token)) return pair.to;
        }
        return std_token;
    }

    /// 是否支持当前操作系统。
    pub fn supportsOs(self: ServerMeta, os: platform.Os) bool {
        for (self.os_support) |item| {
            if (std.mem.eql(u8, item, os.token())) return true;
        }
        return false;
    }
};

/// 编译期内嵌的 registry 源文件。
pub const Source = struct {
    name: []const u8,
    yaml: []const u8,
};

pub const sources = [_]Source{
    .{ .name = "lua-language-server", .yaml = @embedFile("registry/lua-language-server.yaml") },
    .{ .name = "clangd", .yaml = @embedFile("registry/clangd.yaml") },
    .{ .name = "zls", .yaml = @embedFile("registry/zls.yaml") },
    .{ .name = "gopls", .yaml = @embedFile("registry/gopls.yaml") },
};

/// 所有内置 LSP 名（编译期生成）。
pub const names: []const []const u8 = blk: {
    var arr: [sources.len][]const u8 = undefined;
    for (sources, 0..) |s, i| arr[i] = s.name;
    const final = arr;
    break :blk &final;
};

pub const Error = error{
    UnknownServer,
    MissingField,
    InvalidField,
    InvalidInstallType,
    UnknownTemplateVar,
    NotAString,
} || yaml_min.ParseError || std.mem.Allocator.Error;

/// 解析一份 registry YAML。
pub fn load(arena: std.mem.Allocator, src: []const u8) Error!ServerMeta {
    const doc = try yaml_min.parse(arena, src);

    const name = try requiredString(doc, "name");

    const install_type: InstallType = blk: {
        const raw = optionalString(doc, "install_type") orelse "github-release";
        break :blk InstallType.parse(raw) orelse return error.InvalidInstallType;
    };

    return .{
        .name = name,
        .display_name = optionalString(doc, "display_name") orelse name,
        .os_support = try optionalStringList(arena, doc, "os_support"),
        .install_type = install_type,
        .repo = try requiredString(doc, "repo"),
        .package = optionalString(doc, "package") orelse "",
        .asset_template = optionalString(doc, "asset_template") orelse "",
        .binary_path = try requiredString(doc, "binary_path"),
        .arch_map = try parseArchMap(arena, doc),
        .checksum_type = optionalString(doc, "checksum_type") orelse "sha256",
        .default_args = try optionalStringList(arena, doc, "default_args"),
        .default_env = try parseEnv(arena, doc),
    };
}

/// 按名字加载内置 registry。
pub fn find(arena: std.mem.Allocator, name: []const u8) Error!ServerMeta {
    for (sources) |s| {
        if (std.mem.eql(u8, s.name, name)) {
            const meta = try load(arena, s.yaml);
            if (!std.mem.eql(u8, meta.name, name)) return error.InvalidField;
            return meta;
        }
    }
    return error.UnknownServer;
}

/// 加载全部内置 registry。
pub fn loadAll(arena: std.mem.Allocator) Error![]ServerMeta {
    const out = try arena.alloc(ServerMeta, sources.len);
    for (sources, 0..) |s, i| out[i] = try load(arena, s.yaml);
    return out;
}

// ---------------------------------------------------------------------------
// 模板渲染
// ---------------------------------------------------------------------------

pub const Var = struct { key: []const u8, value: []const u8 };

/// 渲染 `{{key}}` 模板；未知变量返回 `error.UnknownTemplateVar`。
pub fn render(arena: std.mem.Allocator, tmpl: []const u8, vars: []const Var) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] == '{' and i + 1 < tmpl.len and tmpl[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, tmpl, i + 2, "}}")) |end| {
                const key = tmpl[i + 2 .. end];
                var matched = false;
                for (vars) |v| {
                    if (std.mem.eql(u8, v.key, key)) {
                        try out.appendSlice(arena, v.value);
                        matched = true;
                        break;
                    }
                }
                if (!matched) return error.UnknownTemplateVar;
                i = end + 2;
                continue;
            }
        }
        try out.append(arena, tmpl[i]);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

/// 版本号规范化：去掉 GitHub tag 的前导 `v`（`v0.24.0` → `0.24.0`）。
pub fn normalizeVersion(tag: []const u8) []const u8 {
    if (tag.len > 1 and tag[0] == 'v' and std.ascii.isDigit(tag[1])) return tag[1..];
    return tag;
}

/// 渲染资产文件名。
pub fn assetName(
    arena: std.mem.Allocator,
    meta: ServerMeta,
    version: []const u8,
    os: platform.Os,
    arch: platform.Arch,
) Error![]u8 {
    return render(arena, meta.asset_template, &.{
        .{ .key = "version", .value = normalizeVersion(version) },
        .{ .key = "os", .value = os.token() },
        .{ .key = "arch", .value = meta.archToken(arch) },
    });
}

/// 渲染解压后的二进制相对路径。
pub fn binaryRelPath(
    arena: std.mem.Allocator,
    meta: ServerMeta,
    version: []const u8,
    os: platform.Os,
    arch: platform.Arch,
) Error![]u8 {
    return render(arena, meta.binary_path, &.{
        .{ .key = "version", .value = normalizeVersion(version) },
        .{ .key = "os", .value = os.token() },
        .{ .key = "arch", .value = meta.archToken(arch) },
    });
}

// ---------------------------------------------------------------------------
// 字段读取辅助
// ---------------------------------------------------------------------------

fn requiredString(doc: yaml_min.Value, key: []const u8) Error![]const u8 {
    const v = doc.get(key) orelse return error.MissingField;
    return v.asString() orelse return error.InvalidField;
}

fn optionalString(doc: yaml_min.Value, key: []const u8) ?[]const u8 {
    const v = doc.get(key) orelse return null;
    return v.asString();
}

fn optionalStringList(
    arena: std.mem.Allocator,
    doc: yaml_min.Value,
    key: []const u8,
) Error![]const []const u8 {
    const v = doc.get(key) orelse return &.{};
    return v.stringList(arena);
}

fn parseArchMap(arena: std.mem.Allocator, doc: yaml_min.Value) Error![]const ServerMeta.ArchPair {
    const v = doc.get("arch_map") orelse return &.{};
    const entries = v.entries();
    const out = try arena.alloc(ServerMeta.ArchPair, entries.len);
    for (entries, 0..) |e, i| {
        out[i] = .{ .from = e.key, .to = e.value.asString() orelse return error.InvalidField };
    }
    return out;
}

fn parseEnv(arena: std.mem.Allocator, doc: yaml_min.Value) Error![]const ServerMeta.EnvPair {
    const v = doc.get("default_env") orelse return &.{};
    const entries = v.entries();
    const out = try arena.alloc(ServerMeta.EnvPair, entries.len);
    for (entries, 0..) |e, i| {
        out[i] = .{ .key = e.key, .value = e.value.asString() orelse return error.InvalidField };
    }
    return out;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "全部内置 registry 均可解析且字段自洽" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = try loadAll(arena);
    try testing.expectEqual(sources.len, all.len);

    for (all) |meta| {
        try testing.expect(meta.name.len > 0);
        try testing.expect(meta.repo.len > 0);
        try testing.expect(meta.binary_path.len > 0);
        try testing.expect(meta.supportsOs(.linux));
        // github-release 必须有资产模板，否则无法构造下载地址
        if (meta.install_type == .github_release) {
            try testing.expect(meta.asset_template.len > 0);
        }
    }
}

test "按名字查询与未知名字报错" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lua = try find(arena, "lua-language-server");
    try testing.expectEqualStrings("Lua Language Server", lua.display_name);
    try testing.expectEqual(InstallType.github_release, lua.install_type);

    try testing.expectError(error.UnknownServer, find(arena, "no-such-server"));
}

test "架构别名映射" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lua = try find(arena, "lua-language-server");
    try testing.expectEqualStrings("x64", lua.archToken(.amd64));
    try testing.expectEqualStrings("arm64", lua.archToken(.arm64));

    const zls = try find(arena, "zls");
    try testing.expectEqualStrings("x86_64", zls.archToken(.amd64));

    // 未配置 arch_map 的回落为标准名
    const clangd = try find(arena, "clangd");
    try testing.expectEqualStrings("amd64", clangd.archToken(.amd64));
}

test "资产名与二进制路径渲染" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lua = try find(arena, "lua-language-server");
    const asset = try assetName(arena, lua, "3.19.2", .linux, .amd64);
    try testing.expectEqualStrings("lua-language-server-3.19.2-linux-x64.tar.gz", asset);

    const clangd = try find(arena, "clangd");
    const asset2 = try assetName(arena, clangd, "v23.1.0", .linux, .amd64);
    try testing.expectEqualStrings("clangd-linux-23.1.0.zip", asset2);
    const bin2 = try binaryRelPath(arena, clangd, "23.1.0", .linux, .amd64);
    try testing.expectEqualStrings("clangd_23.1.0/bin/clangd", bin2);
}

test "模板未知变量报错" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(
        error.UnknownTemplateVar,
        render(arena, "a-{{nope}}", &.{.{ .key = "version", .value = "1" }}),
    );
}

test "版本号规范化" {
    try testing.expectEqualStrings("0.24.0", normalizeVersion("v0.24.0"));
    try testing.expectEqualStrings("3.19.2", normalizeVersion("3.19.2"));
    try testing.expectEqualStrings("v", normalizeVersion("v"));
}

test "go-install 类型的 gopls 已登记" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const gopls = try find(arena, "gopls");
    try testing.expectEqual(InstallType.go_install, gopls.install_type);
    try testing.expectEqualStrings("golang.org/x/tools/gopls", gopls.package);
    try testing.expectEqual(@as(usize, 1), gopls.default_env.len);
    try testing.expectEqualStrings("GO111MODULE", gopls.default_env[0].key);
}
