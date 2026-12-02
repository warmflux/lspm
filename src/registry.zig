//! Registry：LSP 元数据的加载、查询与模板渲染。
//!
//! 元数据在编译期通过 `@embedFile` 内嵌进二进制，运行时零外部文件依赖
//! （PLAN.md §2.4）。

const std = @import("std");
const Io = std.Io;
const yaml_min = @import("yaml_min.zig");
const platform = @import("platform.zig");
const fsutil = @import("fsutil.zig");

/// 安装方式。
pub const InstallType = enum {
    github_release,
    archive_url,
    go_install,
    npm_install,
    build_from_source,

    pub fn parse(text: []const u8) ?InstallType {
        if (std.mem.eql(u8, text, "github-release")) return .github_release;
        if (std.mem.eql(u8, text, "archive-url")) return .archive_url;
        if (std.mem.eql(u8, text, "go-install")) return .go_install;
        if (std.mem.eql(u8, text, "npm-install")) return .npm_install;
        if (std.mem.eql(u8, text, "build-from-source")) return .build_from_source;
        return null;
    }

    /// 交给外部包管理器安装（不下载 release 资产）。
    /// 这类安装没有安装包可算哈希，lock 里记录的是二进制哈希。
    pub fn isPackageManager(self: InstallType) bool {
        return self == .go_install or self == .npm_install;
    }
};

/// doctor 探活方式。
///
/// `auto` 依次试 `--version` 和 `version` 子命令，覆盖绝大多数 server。
/// `none` 用于纯 stdio 服务端：它们没有版本开关，一启动就要建连接
/// （pyright-langserver 传 `--version` 只会报 "Connection input stream is not set"），
/// 只能退化成「文件存在且可执行」的静态校验。
pub const ProbeMode = enum {
    auto,
    none,

    pub fn parse(text: []const u8) ?ProbeMode {
        if (std.mem.eql(u8, text, "auto")) return .auto;
        if (std.mem.eql(u8, text, "none")) return .none;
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
    /// `go-install` / `npm-install` 的包标识：前者是模块路径
    /// （`golang.org/x/tools/gopls`），后者是 npm 包名（`pyright`）。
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
    /// doctor 探活方式，默认走版本探测。
    probe_mode: ProbeMode = .auto,
    /// 同一个安装包额外提供的入口：`链接名 -> 同目录下的文件名`。
    ///
    /// 有些包一个包装了好几个 server（`@zed-industries/vscode-langservers-extracted`
    /// 里就有 json / css / html 三个，94 MB），逐个登记会重复下载；
    /// 而且编辑器用的名字未必等于 npm 里的文件名（Zed 叫 `json-language-server`，
    /// npm 里的文件是 `vscode-json-language-server`），所以要能分别指定。
    bin_links: []const BinLink = &.{},

    pub const ArchPair = struct { from: []const u8, to: []const u8 };
    pub const EnvPair = struct { key: []const u8, value: []const u8 };
    /// `bin_links` 的一条：`name` 是暴露给编辑器的入口名，`bin` 是同目录下的真实文件名。
    pub const BinLink = struct { name: []const u8, bin: []const u8 };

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
    .{ .name = "rust-analyzer", .yaml = @embedFile("registry/rust-analyzer.yaml") },
    .{ .name = "bash-language-server", .yaml = @embedFile("registry/bash-language-server.yaml") },
    .{ .name = "pyright", .yaml = @embedFile("registry/pyright.yaml") },
    .{ .name = "basedpyright", .yaml = @embedFile("registry/basedpyright.yaml") },
    .{ .name = "json-language-server", .yaml = @embedFile("registry/json-language-server.yaml") },
    .{ .name = "yaml-language-server", .yaml = @embedFile("registry/yaml-language-server.yaml") },
    .{ .name = "emmet-language-server", .yaml = @embedFile("registry/emmet-language-server.yaml") },
    .{ .name = "tailwindcss-language-server", .yaml = @embedFile("registry/tailwindcss-language-server.yaml") },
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

    const probe_mode: ProbeMode = blk: {
        const raw = optionalString(doc, "probe") orelse "auto";
        break :blk ProbeMode.parse(raw) orelse return error.InvalidField;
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
        .probe_mode = probe_mode,
        .bin_links = try parseBinLinks(arena, doc),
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

/// 用户自定义 registry 里被跳过的一条。
pub const Warning = struct {
    file: []const u8,
    reason: []const u8,
};

/// `Catalog.findAny` 的结果：命中的条目，以及（可选）命中的 `bin_links` 别名。
pub const Match = struct {
    meta: ServerMeta,
    alias: ?ServerMeta.BinLink = null,
};

/// 内置 + 用户自定义 registry 的合并视图。
/// 用户目录是 `<home>/registry/*.yaml`，按 `name` 字段覆盖同名内置条目；
/// 名字不冲突的则是新增 LSP，无需改源码重编译。
pub const Catalog = struct {
    servers: []ServerMeta = &.{},
    warnings: []const Warning = &.{},

    /// `home` 为 null 时只加载内置条目（拿不到数据目录也要能用）。
    pub fn load(
        arena: std.mem.Allocator,
        io: Io,
        home: ?[]const u8,
    ) !Catalog {
        var list: std.ArrayList(ServerMeta) = .empty;
        try list.appendSlice(arena, try loadAll(arena));

        var warnings: std.ArrayList(Warning) = .empty;
        if (home) |h| try loadUserDir(arena, io, h, &list, &warnings);

        return .{
            .servers = try list.toOwnedSlice(arena),
            .warnings = try warnings.toOwnedSlice(arena),
        };
    }

    /// 只加载内置条目。
    pub fn loadBuiltins(arena: std.mem.Allocator) Error!Catalog {
        return .{ .servers = try loadAll(arena) };
    }

    pub fn find(self: Catalog, name: []const u8) Error!ServerMeta {
        for (self.servers) |m| {
            if (std.mem.eql(u8, m.name, name)) return m;
        }
        return error.UnknownServer;
    }

    /// 按主名字或 `bin_links` 里的入口名查找。
    /// 命中 `bin_links` 时 `alias` 非空，调用方据此把 bin 路径换成别名对应的文件。
    pub fn findAny(self: Catalog, name: []const u8) Error!Match {
        for (self.servers) |m| {
            if (std.mem.eql(u8, m.name, name)) return .{ .meta = m };
        }
        for (self.servers) |m| {
            for (m.bin_links) |link| {
                if (std.mem.eql(u8, link.name, name)) return .{ .meta = m, .alias = link };
            }
        }
        return error.UnknownServer;
    }

    pub fn names(self: Catalog, arena: std.mem.Allocator) ![]const []const u8 {
        const out = try arena.alloc([]const u8, self.servers.len);
        for (self.servers, 0..) |m, i| out[i] = m.name;
        return out;
    }

    pub fn count(self: Catalog) usize {
        return self.servers.len;
    }
};

/// 读取 `<home>/registry/*.yaml` 并合并进 `list`（同名覆盖）。
/// 单个文件出错只记一条 warning，不影响其余条目。
fn loadUserDir(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    list: *std.ArrayList(ServerMeta),
    warnings: *std.ArrayList(Warning),
) !void {
    const dir_path = try fsutil.join(arena, &.{ home, "registry" });
    if (!fsutil.exists(io, dir_path)) return;

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |e| {
        try warnings.append(arena, .{ .file = dir_path, .reason = @errorName(e) });
        return;
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".yaml")) continue;

        const full = try fsutil.join(arena, &.{ dir_path, entry.name });
        const src = fsutil.readFileAlloc(arena, io, full) catch |e| {
            try warnings.append(arena, .{ .file = full, .reason = @errorName(e) });
            continue;
        };

        const meta = load(arena, src) catch |e| {
            try warnings.append(arena, .{ .file = full, .reason = @errorName(e) });
            continue;
        };

        // 同名覆盖：用户目录优先于内置
        var replaced = false;
        for (list.items) |*existing| {
            if (std.mem.eql(u8, existing.name, meta.name)) {
                existing.* = meta;
                replaced = true;
                break;
            }
        }
        if (!replaced) try list.append(arena, meta);
    }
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

/// 同一个版本的另一种 tag 写法：带 `v` 的去掉、不带的加上。
/// 上游 tag 前缀不统一（有的 `v0.17.0`、有的 `0.17.0`），用户不可能都记住，
/// 查不到时拿这个变体再试一次。
pub fn altTag(arena: std.mem.Allocator, tag: []const u8) ![]const u8 {
    // 空串或单个 "v" 没有有意义的另一种写法，原样返回（调用方会判定为同一个而放弃重试）
    if (tag.len <= 1) return arena.dupe(u8, tag);
    if (tag[0] == 'v') return arena.dupe(u8, tag[1..]);
    return std.mem.concat(arena, u8, &.{ "v", tag });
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

/// `bin_links` 是「链接名: 同目录文件名」的映射表。
fn parseBinLinks(arena: std.mem.Allocator, doc: yaml_min.Value) Error![]const ServerMeta.BinLink {
    const v = doc.get("bin_links") orelse return &.{};
    const entries = v.entries();
    const out = try arena.alloc(ServerMeta.BinLink, entries.len);
    for (entries, 0..) |e, i| {
        out[i] = .{ .name = e.key, .bin = e.value.asString() orelse return error.InvalidField };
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

test "altTag 生成另一种前缀写法" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("0.17.0", try altTag(arena, "v0.17.0"));
    try testing.expectEqualStrings("v0.17.0", try altTag(arena, "0.17.0"));
    // 日期型 tag（rust-analyzer 那种）同样加 v 再试
    try testing.expectEqualStrings("v2026-11-30", try altTag(arena, "2026-11-30"));
    // 空串与单个 v 没有有意义的变体，原样返回
    try testing.expectEqualStrings("", try altTag(arena, ""));
    try testing.expectEqualStrings("v", try altTag(arena, "v"));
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

// ---------------------------------------------------------------------------
// Catalog（内置 + 用户自定义）测试
// ---------------------------------------------------------------------------

/// 在临时 home 下写一份自定义 registry，返回 home 绝对路径。
fn writeUserRegistry(
    arena: std.mem.Allocator,
    io: Io,
    tmp: *std.testing.TmpDir,
    file_name: []const u8,
    body: []const u8,
) ![]const u8 {
    try tmp.dir.createDirPath(io, "registry");
    const sub = try std.fmt.allocPrint(arena, "registry/{s}", .{file_name});
    try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = body });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return arena.dupe(u8, buf[0..n]);
}

test "Catalog 只有内置条目时与 loadAll 一致" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cat = try Catalog.loadBuiltins(arena);
    try testing.expectEqual(sources.len, cat.count());
    try testing.expectEqual(@as(usize, 0), cat.warnings.len);
    _ = try cat.find("zls");
}

test "用户 registry 同名覆盖内置条目" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try writeUserRegistry(arena, io, &tmp, "zls.yaml",
        \\name: zls
        \\repo: zigtools/zls
        \\binary_path: zls
        \\asset_template: "zls-{{arch}}-{{os}}.tar.xz"
        \\default_args: ["--override-flag"]
        \\
    );

    const cat = try Catalog.load(arena, io, home);
    try testing.expectEqual(sources.len, cat.count()); // 覆盖不增加条目
    const zls = try cat.find("zls");
    try testing.expectEqual(@as(usize, 1), zls.default_args.len);
    try testing.expectEqualStrings("--override-flag", zls.default_args[0]);
}

test "用户 registry 新增不冲突的 LSP" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try writeUserRegistry(arena, io, &tmp, "mylsp.yaml",
        \\name: mylsp
        \\repo: someone/mylsp
        \\binary_path: bin/mylsp
        \\asset_template: "mylsp-{{version}}.tar.gz"
        \\
    );

    const cat = try Catalog.load(arena, io, home);
    try testing.expectEqual(sources.len + 1, cat.count());
    const m = try cat.find("mylsp");
    try testing.expectEqualStrings("someone/mylsp", m.repo);
    try testing.expectEqualStrings("bin/mylsp", m.binary_path);
}

test "用户 registry 写坏时只记 warning，内置条目照常可用" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try writeUserRegistry(arena, io, &tmp, "broken.yaml",
        "name: broken\nrepo: x/y\n", // 缺 binary_path
    );

    const cat = try Catalog.load(arena, io, home);
    try testing.expectEqual(@as(usize, 1), cat.warnings.len);
    try testing.expect(std.mem.endsWith(u8, cat.warnings[0].file, "broken.yaml"));
    try testing.expectEqual(sources.len, cat.count());
    _ = try cat.find("zls");
}

test "非 .yaml 文件被忽略" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try writeUserRegistry(arena, io, &tmp, "notes.txt", "not a registry");
    const cat = try Catalog.load(arena, io, home);
    try testing.expectEqual(@as(usize, 0), cat.warnings.len);
    try testing.expectEqual(sources.len, cat.count());
}

test "rust-analyzer 用 arch_map 渲染 target triple" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ra = try find(arena, "rust-analyzer");
    try testing.expectEqual(InstallType.github_release, ra.install_type);

    const amd64 = try assetName(arena, ra, "2026-11-30", .linux, .amd64);
    try testing.expectEqualStrings("rust-analyzer-x86_64-unknown-linux-gnu.gz", amd64);

    const arm64 = try assetName(arena, ra, "2026-11-30", .linux, .arm64);
    try testing.expectEqualStrings("rust-analyzer-aarch64-unknown-linux-gnu.gz", arm64);

    // 日期型 tag 不做特殊处理，原样进二进制路径
    try testing.expectEqualStrings("rust-analyzer", try binaryRelPath(arena, ra, "2026-11-30", .linux, .amd64));
}

test "npm-install 条目字段自洽" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bashls = try find(arena, "bash-language-server");
    try testing.expectEqual(InstallType.npm_install, bashls.install_type);
    try testing.expect(bashls.install_type.isPackageManager());
    try testing.expectEqualStrings("bash-language-server", bashls.package);
    try testing.expectEqualStrings("bash-language-server", bashls.binary_path);
    // 没有子命令启动不了
    try testing.expectEqual(@as(usize, 1), bashls.default_args.len);
    try testing.expectEqualStrings("start", bashls.default_args[0]);

    const pyright = try find(arena, "pyright");
    try testing.expectEqual(InstallType.npm_install, pyright.install_type);
    try testing.expectEqualStrings("pyright", pyright.package);
    // npm 包里 pyright 是 CLI、pyright-langserver 才是 LSP 服务端
    try testing.expectEqualStrings("pyright-langserver", pyright.binary_path);
    try testing.expectEqualStrings("--stdio", pyright.default_args[0]);

    // npm-install 不下载 release 资产，不该有资产模板
    try testing.expectEqualStrings("", bashls.asset_template);
    try testing.expectEqualStrings("", pyright.asset_template);

    // Zed 默认用 basedpyright，pyright 只是默认关闭的可选项，两者要分开登记
    const bpr = try find(arena, "basedpyright");
    try testing.expectEqual(InstallType.npm_install, bpr.install_type);
    try testing.expectEqualStrings("basedpyright", bpr.package);
    try testing.expectEqualStrings("basedpyright-langserver", bpr.binary_path);
    try testing.expectEqualStrings("--stdio", bpr.default_args[0]);
    try testing.expectEqual(ProbeMode.none, bpr.probe_mode);
}

test "install_type 解析与包管理器判定" {
    try testing.expectEqual(InstallType.npm_install, InstallType.parse("npm-install").?);
    try testing.expectEqual(InstallType.go_install, InstallType.parse("go-install").?);
    try testing.expect(InstallType.parse("nonsense") == null);

    try testing.expect(InstallType.npm_install.isPackageManager());
    try testing.expect(InstallType.go_install.isPackageManager());
    // release 下载有安装包可算哈希，不算包管理器安装
    try testing.expect(!InstallType.github_release.isPackageManager());
    try testing.expect(!InstallType.build_from_source.isPackageManager());
}

test "probe 默认 auto，pyright 声明为 none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(ProbeMode.auto, (try find(arena, "zls")).probe_mode);
    try testing.expectEqual(ProbeMode.auto, (try find(arena, "gopls")).probe_mode);
    // pyright-langserver 没有版本开关
    try testing.expectEqual(ProbeMode.none, (try find(arena, "pyright")).probe_mode);

    try testing.expectEqual(ProbeMode.none, ProbeMode.parse("none").?);
    try testing.expectEqual(ProbeMode.auto, ProbeMode.parse("auto").?);
    try testing.expect(ProbeMode.parse("bogus") == null);
}

test "bin_links 把多入口包压成一条登记" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 一个 ~90MB 的 npm 包里装着 json/css/html 三个 server，
    // 只登记一条，另两个走 bin_links，避免同一包被装三份。
    const json = try find(arena, "json-language-server");
    try testing.expectEqual(InstallType.npm_install, json.install_type);
    // 用官方包，@zed-industries 的 fork 4.10.8 发布缺 lib/，装完跑不起来
    try testing.expectEqualStrings("vscode-langservers-extracted", json.package);
    try testing.expectEqualStrings("vscode-json-language-server", json.binary_path);
    try testing.expectEqual(@as(usize, 2), json.bin_links.len);

    try testing.expectEqualStrings("vscode-css-language-server", json.bin_links[0].name);
    try testing.expectEqualStrings("vscode-css-language-server", json.bin_links[0].bin);
    try testing.expectEqualStrings("vscode-html-language-server", json.bin_links[1].name);
    try testing.expectEqualStrings("vscode-html-language-server", json.bin_links[1].bin);

    // 单入口条目不该凭空长出别名
    try testing.expectEqual(@as(usize, 0), (try find(arena, "zls")).bin_links.len);
    try testing.expectEqual(@as(usize, 0), (try find(arena, "yaml-language-server")).bin_links.len);

    // 其余三个 node server 的自洽性
    const yaml_ls = try find(arena, "yaml-language-server");
    try testing.expectEqualStrings("yaml-language-server", yaml_ls.package);
    try testing.expectEqualStrings("--stdio", yaml_ls.default_args[0]);
    try testing.expectEqual(ProbeMode.none, yaml_ls.probe_mode);

    const emmet = try find(arena, "emmet-language-server");
    try testing.expectEqualStrings("@olrtg/emmet-language-server", emmet.package);
    try testing.expectEqualStrings("emmet-language-server", emmet.binary_path);

    const tw = try find(arena, "tailwindcss-language-server");
    try testing.expectEqualStrings("@tailwindcss/language-server", tw.package);
    try testing.expectEqualStrings("tailwindcss-language-server", tw.binary_path);
}

test "findAny 主名优先、别名回落" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cat = try Catalog.loadBuiltins(arena);

    // 主名字命中：alias 为空，调用方直接用 entry.bin
    const zls = try cat.findAny("zls");
    try testing.expectEqualStrings("zls", zls.meta.name);
    try testing.expect(zls.alias == null);

    // 别名命中：meta 仍是登记条目，alias 指向同目录下真正的二进制
    const css = try cat.findAny("vscode-css-language-server");
    try testing.expectEqualStrings("json-language-server", css.meta.name);
    try testing.expectEqualStrings("vscode-css-language-server", css.alias.?.name);
    try testing.expectEqualStrings("vscode-css-language-server", css.alias.?.bin);

    const html = try cat.findAny("vscode-html-language-server");
    try testing.expectEqualStrings("json-language-server", html.meta.name);
    try testing.expectEqualStrings("vscode-html-language-server", html.alias.?.bin);

    // 主名字优先于别名：即便将来某个别名和别的条目主名撞车，也先命中主名
    try testing.expectEqualStrings("json-language-server", (try cat.findAny("json-language-server")).meta.name);

    try testing.expectError(error.UnknownServer, cat.findAny("no-such-server"));
}
