//! CLI 入口：子命令解析与分发。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");
const fsutil = @import("fsutil.zig");
const lock_mod = @import("lock.zig");
const install_mod = @import("install.zig");
const config_mod = @import("config.zig");
const resolve_mod = @import("resolve.zig");
const doctor_mod = @import("doctor.zig");
const gc_mod = @import("gc.zig");
const upgrade_mod = @import("upgrade.zig");
const workspace = @import("workspace.zig");
const completions_mod = @import("completions.zig");
const rebuild_mod = @import("rebuild.zig");
const link_mod = @import("link.zig");

/// 程序版本号，随发布更新。
pub const version = "0.1.0";

/// 退出码约定（与 PLAN.md 一致）。
pub const ExitCode = struct {
    pub const ok: u8 = 0;
    pub const failure: u8 = 1;
    pub const usage: u8 = 2;
};

pub const usage_text =
    \\lspm — 跨编辑器 LSP 生命周期管理工具
    \\
    \\用法:
    \\  lspm <command> [args]
    \\
    \\命令:
    \\  install <name> [--version <v>] [--no-cache]  安装指定 LSP
    \\  use <name>@<version>                        切换到已安装的另一个版本（不下载）
    \\  list                                        列出已安装的 LSP
    \\  resolve <name> [--format json]              解析 LSP 启动信息
    \\  uninstall <name>                            卸载 LSP
    \\  lock [--rebuild]                           校验锁文件；--rebuild 从 servers/ 恢复丢失记录
    \\  link                                        重建 ~/.lspm/bin 稳定入口（给编辑器配路径用）
    \\  doctor [name]                               检查已安装 LSP 能否正常启动
    \\  upgrade [name] [--all] [--dry-run]          升级到上游最新版本
    \\  gc [--force]                                清理孤儿版本、残留临时目录与过期缓存
    \\  completions <bash|zsh|fish>                 生成 shell 补全脚本
    \\  version                                     显示版本
    \\  help                                        显示本帮助
    \\
    \\选项:
    \\  -h, --help     显示帮助
    \\  -V, --version  显示版本
    \\
;

pub const Command = enum {
    install,
    use,
    list,
    resolve,
    uninstall,
    lock,
    link,
    doctor,
    upgrade,
    gc,
    completions,
    version,
    help,

    pub fn fromArg(arg: []const u8) ?Command {
        const info = @typeInfo(Command).@"enum";
        inline for (info.field_names, info.field_values) |name, value| {
            if (std.mem.eql(u8, arg, name)) return @enumFromInt(value);
        }
        return null;
    }

    fn stage(self: Command) []const u8 {
        return switch (self) {
            .version, .help => "阶段一",
            .install, .use, .list, .uninstall, .lock, .link => "阶段二",
            .resolve => "阶段四",
            .doctor, .upgrade, .gc, .completions => "进阶版",
        };
    }
};

/// 一次命令调用所需的运行环境。
pub const Context = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    env: std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
};

pub fn run(ctx: Context, argv: []const [:0]const u8) !u8 {
    const args: []const [:0]const u8 = if (argv.len > 1) argv[1..] else argv[0..0];

    if (args.len == 0) {
        try ctx.out.writeAll(usage_text);
        return ExitCode.ok;
    }

    const first = args[0];
    if (isAny(first, &.{ "-h", "--help" })) {
        try ctx.out.writeAll(usage_text);
        return ExitCode.ok;
    }
    if (isAny(first, &.{ "-V", "--version" })) {
        try printVersion(ctx);
        return ExitCode.ok;
    }

    const cmd = Command.fromArg(first) orelse {
        try ctx.err.print("lspm: 未知命令 '{s}'\n\n", .{first});
        try ctx.err.writeAll(usage_text);
        return ExitCode.usage;
    };

    return dispatch(ctx, cmd, args[1..]);
}

fn dispatch(ctx: Context, cmd: Command, rest: []const [:0]const u8) !u8 {
    switch (cmd) {
        .help => {
            try ctx.out.writeAll(usage_text);
            return ExitCode.ok;
        },
        .version => {
            try printVersion(ctx);
            return ExitCode.ok;
        },
        .install => return cmdInstall(ctx, rest),
        .use => return cmdUse(ctx, rest),
        .resolve => return cmdResolve(ctx, rest),
        .list => return cmdList(ctx),
        .uninstall => return cmdUninstall(ctx, rest),
        .lock => return cmdLock(ctx, rest),
        .link => return cmdLink(ctx),
        .doctor => return cmdDoctor(ctx, rest),
        .upgrade => return cmdUpgrade(ctx, rest),
        .gc => return cmdGc(ctx, rest),
        .completions => return cmdCompletions(ctx, rest),
    }
}

fn printVersion(ctx: Context) !void {
    try ctx.out.print("lspm {s}\n", .{version});
}

fn isAny(arg: []const u8, candidates: []const []const u8) bool {
    for (candidates) |c| {
        if (std.mem.eql(u8, arg, c)) return true;
    }
    return false;
}

fn usageError(ctx: Context, msg: []const u8) !u8 {
    try ctx.err.print("lspm: {s}\n", .{msg});
    return ExitCode.usage;
}

fn lspmHomeOrReport(ctx: Context) !?[]const u8 {
    return fsutil.lspmHome(ctx.arena, ctx.env) catch |e| {
        try ctx.err.print("lspm: 无法确定数据目录: {s}\n", .{@errorName(e)});
        return null;
    };
}

fn lockPath(ctx: Context, home: []const u8) ![]const u8 {
    return fsutil.join(ctx.arena, &.{ home, "lock.json" });
}

/// 加载 registry：内置条目 + `~/.lspm/registry/*.yaml` 用户覆盖。
/// 单个用户文件写坏只打印警告，不影响内置条目可用。
fn loadCatalog(ctx: Context, home: ?[]const u8) !registry.Catalog {
    const cat = try registry.Catalog.load(ctx.arena, ctx.io, home);
    for (cat.warnings) |w| {
        try ctx.err.print("lspm: 警告: 自定义 registry 跳过 {s}（{s}）\n", .{ w.file, w.reason });
    }
    return cat;
}

/// 读取工作区局部配置：从当前目录向上找 `.lspm.yaml`。
/// 找不到（或解析失败）返回空配置，不影响命令执行。
fn loadWorkspaceConfig(ctx: Context) !config_mod.Config {
    const empty = config_mod.Config.init(ctx.arena);
    const dir = workspace.cwd(ctx.arena, ctx.io) orelse return empty;
    const path = workspace.find(ctx.arena, ctx.io, dir) orelse return empty;

    const cfg = try config_mod.Config.load(ctx.arena, ctx.io, path);
    if (cfg.parse_error) |e| {
        try ctx.err.print(
            "lspm: 警告: 工作区配置解析失败（{s}），本次忽略: {s}\n",
            .{ e, path },
        );
        return empty;
    }
    return cfg;
}

/// 读取用户配置；YAML 写错时给出警告，而不是静默按空配置继续。
fn loadConfigOrWarn(ctx: Context, home: []const u8) !config_mod.Config {
    const path = try fsutil.join(ctx.arena, &.{ home, "config.yaml" });
    const cfg = try config_mod.Config.load(ctx.arena, ctx.io, path);
    if (cfg.parse_error) |e| {
        try ctx.err.print(
            "lspm: 警告: 配置文件解析失败（{s}），本次按空配置处理: {s}\n",
            .{ e, path },
        );
    }
    return cfg;
}

/// 读取锁文件。损坏时给出可操作的提示并返回 null，
/// 而不是把 `LockCorrupt` 直接漏到顶层变成 `未预期的错误`。
fn loadLockOrReport(ctx: Context, home: []const u8) !?lock_mod.Lock {
    const path = try lockPath(ctx, home);
    return lock_mod.Lock.load(ctx.arena, ctx.io, path) catch |e| switch (e) {
        error.LockCorrupt => {
            try ctx.err.print(
                \\lspm: 锁文件已损坏，无法解析: {s}
                \\
                \\       该文件记录了所有已安装的 LSP，直接删除会丢失这些记录。
                \\       建议先备份，再手工修正 JSON 后重试。
                \\
                \\
            , .{path});
            return null;
        },
        else => return e,
    };
}

// ---------------------------------------------------------------------------
// install
// ---------------------------------------------------------------------------

fn cmdInstall(ctx: Context, args: []const [:0]const u8) !u8 {
    var name: ?[]const u8 = null;
    var ver: ?[]const u8 = null;
    var reuse_cache = true;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version")) {
            i += 1;
            if (i >= args.len) return usageError(ctx, "--version 需要一个值");
            ver = args[i];
        } else if (std.mem.eql(u8, a, "--no-cache")) {
            reuse_cache = false;
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(ctx, "未知选项");
        } else if (name == null) {
            name = a;
        } else {
            return usageError(ctx, "install 只接受一个 LSP 名称");
        }
    }

    const target = name orelse return usageError(ctx, "install 需要 LSP 名称，例如 `lspm install zls`");

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;

    const catalog = try loadCatalog(ctx, home);
    const meta = catalog.find(target) catch |e| switch (e) {
        error.UnknownServer => {
            try ctx.err.print("lspm: 未知 LSP '{s}'。可用: ", .{target});
            for (catalog.servers, 0..) |m, idx| {
                if (idx > 0) try ctx.err.writeAll(", ");
                try ctx.err.writeAll(m.name);
            }
            try ctx.err.writeAll("\n");
            return ExitCode.failure;
        },
        else => return e,
    };

    const lock_path = try lockPath(ctx, home);
    var lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const cfg = try loadConfigOrWarn(ctx, home);

    // 版本优先级：--version > 工作区 .lspm.yaml > 全局 config.yaml
    if (ver == null) {
        const ws = try loadWorkspaceConfig(ctx);
        const merged = try config_mod.mergeServer(ctx.arena, cfg.get(meta.name), ws.get(meta.name));
        if (merged) |m| ver = m.version;
    }

    const entry = install_mod.install(
        ctx.io,
        ctx.arena,
        ctx.gpa,
        meta,
        .{ .version = ver, .reuse_cache = reuse_cache, .mirror = cfg.mirror, .proxy = cfg.effectiveProxy(&ctx.env), .env = &ctx.env },
        home,
        ctx.out,
    ) catch |e| {
        try ctx.err.print("lspm: 安装失败 ({s}): {s}\n", .{ meta.name, describeInstallError(e) });
        return ExitCode.failure;
    };

    try lock.put(meta.name, entry);
    try lock.save(ctx.io, ctx.gpa, lock_path);
    try syncLinks(ctx, home, &lock);

    try ctx.out.print("✓ {s} {s} 安装完成\n", .{ meta.name, entry.version });
    return ExitCode.ok;
}

fn describeInstallError(e: anyerror) []const u8 {
    return switch (e) {
        error.UnsupportedInstallType => "该 LSP 的安装方式尚未支持（当前支持 github-release、go-install 与 npm-install）",
        error.GoToolchainMissing => "未找到 go 工具链，请先安装 Go（https://go.dev/dl/）",
        error.GoInstallFailed => "go install 失败，检查网络或 GOPROXY（可 export GOPROXY=https://goproxy.cn）",
        error.NpmToolchainMissing => "未找到 node/npm，请先安装 Node.js（https://nodejs.org/）",
        error.NpmInstallFailed => "npm install 失败，检查网络或 registry（可 npm config set registry https://registry.npmmirror.com）",
        error.UnsupportedOs => "当前系统不在支持列表内",
        error.UnsupportedArch => "当前 CPU 架构不在支持列表内",
        error.BinaryNotFound => "解压后未找到预期二进制，registry 的 binary_path 可能过期",
        error.AssetNotFound => "上游 release 中找不到该架构的资产，registry 的 asset_template 可能过期",
        error.ChecksumMismatch => "SHA256 校验失败，安装包可能损坏",
        error.VersionNotFound => "指定的版本在上游不存在（带不带 v 前缀都试过了）；去掉 --version 可安装最新版",
        error.ReleaseNotFound => "上游仓库没有任何 release",
        error.HttpStatus => "下载失败（HTTP 非 200）",
        error.UnsupportedArchive => "不支持的归档格式（当前支持 .tar.gz / .tar.xz / .zip / .gz）",
        error.UnsafeArchivePath => "归档内存在不安全路径（../ 或绝对路径），已拒绝解压",
        error.MissingHomeDir => "无法确定 HOME 目录",
        error.NoAddressReturned => "域名解析失败（DNS），检查网络或镜像地址",
        error.UnknownHostName => "域名无法解析",
        error.ConnectionRefused => "连接被拒绝",
        error.ConnectionTimedOut => "连接超时",
        error.NetworkUnreachable => "网络不可达",
        error.TlsInitializationFailed => "TLS 握手失败（证书或中间人代理问题）",
        error.CertificateExpired => "TLS 证书已过期",
        else => @errorName(e),
    };
}

// ---------------------------------------------------------------------------
// resolve
// ---------------------------------------------------------------------------

fn cmdResolve(ctx: Context, args: []const [:0]const u8) !u8 {
    var name: ?[]const u8 = null;
    var as_json = true;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--format")) {
            i += 1;
            if (i >= args.len) return usageError(ctx, "--format 需要一个值（json|text）");
            const f = args[i];
            if (std.mem.eql(u8, f, "json")) {
                as_json = true;
            } else if (std.mem.eql(u8, f, "text")) {
                as_json = false;
            } else {
                return usageError(ctx, "--format 只支持 json 或 text");
            }
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(ctx, "未知选项");
        } else if (name == null) {
            name = a;
        } else {
            return usageError(ctx, "resolve 只接受一个 LSP 名称");
        }
    }

    const target = name orelse return usageError(ctx, "resolve 需要 LSP 名称，例如 `lspm resolve zls`");

    // 先查 registry：名字错了就不必关心数据目录是否存在。
    // 自定义 registry 放在数据目录下，所以这里取不到 home 时退化为只用内置条目。
    const home_probe = fsutil.lspmHome(ctx.arena, ctx.env) catch null;
    const catalog = try loadCatalog(ctx, home_probe);
    const match = catalog.findAny(target) catch |e| switch (e) {
        error.UnknownServer => {
            try ctx.err.print("lspm: 未知 LSP '{s}'\n", .{target});
            return ExitCode.failure;
        },
        else => return e,
    };
    const meta = match.meta;

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const cfg = try loadConfigOrWarn(ctx, home);
    const ws = try loadWorkspaceConfig(ctx);

    // registry 默认值 ← 全局 config.yaml ← 工作区 .lspm.yaml
    const merged = try config_mod.mergeServer(ctx.arena, cfg.get(meta.name), ws.get(meta.name));

    var r = try resolve_mod.resolve(ctx.arena, ctx.io, meta, &lock, merged);

    // 命中的是 bin_links 别名：把 bin 换成同一目录下的那个文件
    if (match.alias) |bl| {
        if (std.fs.path.dirname(r.bin_path)) |bin_dir| {
            r.bin_path = try fsutil.join(ctx.arena, &.{ bin_dir, bl.bin });
            r.install_valid = fsutil.exists(ctx.io, r.bin_path);
        }
        r.name = bl.name;
    }

    if (as_json) {
        try resolve_mod.writeJson(ctx.out, r);
    } else {
        try resolve_mod.writeText(ctx.out, r);
    }

    // 未安装：JSON 照常输出（便于脚本判断），退出码 1
    if (!r.install_valid) return ExitCode.failure;
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// list
// ---------------------------------------------------------------------------

fn cmdList(ctx: Context) !u8 {
    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    if (lock.count() == 0) {
        try ctx.out.writeAll("（无已安装 LSP）\n");
        return ExitCode.ok;
    }

    try ctx.out.print("{s:<24} {s:<12} {s:<6} {s}\n", .{ "NAME", "VERSION", "VALID", "BIN" });
    var it = lock.servers.iterator();
    while (it.next()) |kv| {
        const e = kv.value_ptr.*;
        const valid = fsutil.exists(ctx.io, e.bin);
        try ctx.out.print("{s:<24} {s:<12} {s:<6} {s}\n", .{
            kv.key_ptr.*,
            e.version,
            if (valid) "yes" else "NO",
            e.bin,
        });
    }
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// uninstall
// ---------------------------------------------------------------------------

fn cmdUninstall(ctx: Context, args: []const [:0]const u8) !u8 {
    if (args.len == 0) return usageError(ctx, "uninstall 需要 LSP 名称");
    const target = args[0];

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock_path = try lockPath(ctx, home);
    var lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const entry = lock.get(target) orelse {
        try ctx.err.print("lspm: '{s}' 未安装\n", .{target});
        return ExitCode.failure;
    };

    try fsutil.removeTree(ctx.io, entry.path);
    _ = lock.remove(target);
    try lock.save(ctx.io, ctx.gpa, lock_path);
    try syncLinks(ctx, home, &lock);

    try ctx.out.print("✓ 已卸载 {s} {s}\n", .{ target, entry.version });
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// use（切换已安装版本）
// ---------------------------------------------------------------------------

/// 只改锁文件里的版本指向并重建链接，不下载、不重装。
/// 前提是该版本目录已经在 `servers/` 下——没装过的版本请先 `install --version`。
fn cmdUse(ctx: Context, args: []const [:0]const u8) !u8 {
    if (args.len == 0) return usageError(ctx, "use 需要 <name>@<version>");
    if (args.len > 1) return usageError(ctx, "use 只接受一个 <name>@<version> 参数");

    const spec = args[0];
    const at = std.mem.lastIndexOfScalar(u8, spec, '@') orelse
        return usageError(ctx, "格式应为 <name>@<version>，例如 zls@0.16.1");
    const name = spec[0..at];
    const ver = spec[at + 1 ..];
    if (name.len == 0 or ver.len == 0)
        return usageError(ctx, "格式应为 <name>@<version>，例如 zls@0.16.1");

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock_path = try lockPath(ctx, home);
    var lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const entry = rebuild_mod.adopt(ctx.arena, ctx.io, home, name, ver) catch |e| switch (e) {
        error.UnknownServer => {
            try ctx.err.print("lspm: 未知 LSP '{s}'\n", .{name});
            return ExitCode.failure;
        },
        error.VersionNotInstalled => {
            try ctx.err.print("lspm: {s} {s} 未安装\n", .{ name, ver });
            try ctx.err.print("  先安装: lspm install {s} --version {s}\n", .{ name, ver });
            return ExitCode.failure;
        },
        error.BinaryNotFound => {
            try ctx.err.print("lspm: {s}@{s} 目录里找不到可执行文件\n", .{ name, ver });
            return ExitCode.failure;
        },
        else => return e,
    };

    const prev = lock.get(name);
    try lock.put(name, entry);
    try lock.save(ctx.io, ctx.gpa, lock_path);
    try syncLinks(ctx, home, &lock);

    if (prev) |p| {
        if (std.mem.eql(u8, p.version, ver)) {
            try ctx.out.print("✓ {s} 已经是 {s}\n", .{ name, ver });
        } else {
            try ctx.out.print("✓ {s} {s} → {s}\n", .{ name, p.version, ver });
            try ctx.out.print("  旧版本目录仍在磁盘上，gc 会把它当孤儿清掉\n", .{});
        }
    } else {
        try ctx.out.print("✓ {s} 切换到 {s}（此前未记录）\n", .{ name, ver });
    }
    try ctx.out.print("  bin  {s}\n", .{entry.bin});
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// lock（校验并刷新）
// ---------------------------------------------------------------------------

fn cmdLock(ctx: Context, args: []const [:0]const u8) !u8 {
    var rebuild = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--rebuild")) {
            rebuild = true;
        } else {
            return usageError(ctx, "lock 只接受 --rebuild");
        }
    }

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock_path = try lockPath(ctx, home);
    var lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    // 1. 剪掉二进制已不存在的记录
    var stale: std.ArrayList([]const u8) = .empty;
    var it = lock.servers.iterator();
    while (it.next()) |kv| {
        if (!fsutil.exists(ctx.io, kv.value_ptr.*.bin)) {
            try stale.append(ctx.arena, kv.key_ptr.*);
        }
    }
    for (stale.items) |name| {
        _ = lock.remove(name);
        try ctx.out.print("  - 移除失效记录 {s}\n", .{name});
    }

    // 2. 从 servers/ 目录补回缺失记录
    if (rebuild) {
        const report = try rebuild_mod.scan(ctx.arena, ctx.io, home, &lock);
        for (report.recovered) |r| {
            try lock.put(r.name, r.entry);
            try ctx.out.print(
                "  + 恢复 {s} {s}（sha256 来源: {s}）\n",
                .{ r.name, r.entry.version, r.sha_source },
            );
        }
        for (report.skipped) |sk| {
            try ctx.err.print("  ! 跳过 {s}: {s}\n", .{ sk.dir, sk.reason });
        }
        if (report.isEmpty() and stale.items.len == 0) {
            try ctx.out.writeAll("（磁盘上没有可恢复的记录）\n");
        }
    }

    try lock.save(ctx.io, ctx.gpa, lock_path);
    try syncLinks(ctx, home, &lock);
    try ctx.out.print("✓ lock.json 已刷新，共 {d} 条记录\n", .{lock.count()});
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// link（稳定入口）
// ---------------------------------------------------------------------------

fn cmdLink(ctx: Context) !u8 {
    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const r = try link_mod.refresh(ctx.arena, ctx.io, home, &lock);

    for (r.skipped) |s| {
        try ctx.err.print("  ! 跳过 {s}: {s}\n", .{ s.name, s.reason });
    }
    for (r.removed) |name| {
        try ctx.out.print("  - 移除陈旧链接 {s}\n", .{name});
    }
    if (r.linked.len == 0) {
        try ctx.out.writeAll("（没有可链接的 LSP）\n");
        return ExitCode.ok;
    }

    try ctx.out.print("✓ {d} 个入口已就绪 → {s}\n", .{ r.linked.len, r.dir });
    for (r.linked) |name| {
        try ctx.out.print("    {s}/{s}\n", .{ r.dir, name });
    }
    return ExitCode.ok;
}

/// install / uninstall / upgrade / lock 之后同步一次软链接。
/// 失败只提示不中断：链接是便利设施，不该让主命令因此失败。
fn syncLinks(ctx: Context, home: []const u8, lock: *const lock_mod.Lock) !void {
    const r = link_mod.refresh(ctx.arena, ctx.io, home, lock) catch |e| {
        try ctx.err.print("lspm: 警告: 更新 bin/ 软链接失败（{s}）\n", .{@errorName(e)});
        return;
    };
    for (r.skipped) |s| {
        try ctx.err.print("  ! {s} 未建立链接: {s}\n", .{ s.name, s.reason });
    }
}

// ---------------------------------------------------------------------------
// doctor
// ---------------------------------------------------------------------------

fn cmdDoctor(ctx: Context, args: []const [:0]const u8) !u8 {
    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    if (lock.count() == 0) {
        try ctx.out.writeAll("（无已安装 LSP，无需检测）\n");
        return ExitCode.ok;
    }

    var unhealthy: usize = 0;

    // 探测方式由 registry 决定。查不到就走默认探测，但要吼一声：
    // 这通常意味着当前 lspm 比 lock 里的条目旧（装完新 registry 没重新
    // 安装 lspm 本体），此时 node 系 server 会被拿 --version 去跑，
    // 输出一堆崩溃栈，看起来像坏了，其实是探测方式不对。
    const cat = try loadCatalog(ctx, home);
    const lookup = struct {
        fn of(ctx_: Context, c: registry.Catalog, name: []const u8) !registry.ProbeMode {
            const m = c.find(name) catch {
                // 两个 writer 都是 4KB 缓冲，得各自刷一次，
                // 警告才会落在对应行前面而不是整张表后面
                try ctx_.out.flush();
                try ctx_.err.print(
                    "lspm: 警告: registry 里没有 {s}，按默认方式探测（lspm 是否该更新了？）\n",
                    .{name},
                );
                try ctx_.err.flush();
                return .auto;
            };
            return m.probe_mode;
        }
    }.of;

    if (args.len > 0) {
        const target = args[0];
        const entry = lock.get(target) orelse {
            try ctx.err.print("lspm: '{s}' 未安装\n", .{target});
            return ExitCode.failure;
        };
        const mode = try lookup(ctx, cat, target);
        const r = doctor_mod.check(ctx.arena, ctx.io, ctx.gpa, entry.bin, mode);
        try printDoctor(ctx, target, entry.version, r);
        if (r.status != .healthy) unhealthy += 1;
    } else {
        var it = lock.servers.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr.*;
            const name = kv.key_ptr.*;
            const mode = try lookup(ctx, cat, name);
            const r = doctor_mod.check(ctx.arena, ctx.io, ctx.gpa, e.bin, mode);
            try printDoctor(ctx, name, e.version, r);
            if (r.status != .healthy) unhealthy += 1;
        }
    }

    if (unhealthy > 0) {
        try ctx.err.print("lspm: {d} 个 LSP 不可用\n", .{unhealthy});
        return ExitCode.failure;
    }
    try ctx.out.writeAll("✓ 全部可用\n");
    return ExitCode.ok;
}

fn printDoctor(ctx: Context, name: []const u8, ver: []const u8, r: doctor_mod.Result) !void {
    // 版本行可能很长（如 clangd 带 commit hash），截断到 60 字符
    const max_detail = 60;
    const detail = if (r.detail.len > max_detail) r.detail[0..max_detail] else r.detail;
    try ctx.out.print("{s:<24} {s:<12} {s:<8} {s}\n", .{ name, ver, r.status.label(), detail });
}

// ---------------------------------------------------------------------------
// upgrade
// ---------------------------------------------------------------------------

fn cmdUpgrade(ctx: Context, args: []const [:0]const u8) !u8 {
    var name: ?[]const u8 = null;
    var all = false;
    var dry_run = false;

    for (args) |a| {
        if (std.mem.eql(u8, a, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(ctx, "未知选项");
        } else if (name == null) {
            name = a;
        } else {
            return usageError(ctx, "upgrade 只接受一个 LSP 名称");
        }
    }

    if (name == null and !all) return usageError(ctx, "upgrade 需要 LSP 名称或 --all");
    if (name != null and all) return usageError(ctx, "不能同时指定名称和 --all");

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock_path = try lockPath(ctx, home);
    var lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;
    const catalog = try loadCatalog(ctx, home);

    const cfg = try loadConfigOrWarn(ctx, home);

    // 先把目标名收集出来，避免遍历 lock 时修改它
    var targets: std.ArrayList([]const u8) = .empty;
    if (name) |n| {
        if (lock.get(n) == null) {
            try ctx.err.print("lspm: '{s}' 未安装\n", .{n});
            return ExitCode.failure;
        }
        try targets.append(ctx.arena, n);
    } else {
        if (lock.count() == 0) {
            try ctx.out.writeAll("（无已安装 LSP）\n");
            return ExitCode.ok;
        }
        var it = lock.servers.iterator();
        while (it.next()) |kv| try targets.append(ctx.arena, kv.key_ptr.*);
    }

    var changed: usize = 0;
    for (targets.items) |target| {
        const entry = lock.get(target).?;
        const meta = catalog.find(target) catch {
            try ctx.out.print("{s:<24} {s:<12} {s}\n", .{ target, entry.version, "registry 中已无此条目" });
            continue;
        };

        const c = upgrade_mod.check(ctx.arena, ctx.io, ctx.gpa, meta, entry.version, cfg.effectiveProxy(&ctx.env));
        switch (c.action) {
            .up_to_date => try ctx.out.print("{s:<24} {s:<12} {s}\n", .{ target, c.current, c.action.label() }),
            .unknown => try ctx.out.print("{s:<24} {s:<12} {s}\n", .{ target, c.current, c.action.label() }),
            .upgrade => {
                changed += 1;
                if (dry_run) {
                    try ctx.out.print("{s:<24} {s:<12} → {s}（dry-run）\n", .{ target, c.current, c.latest });
                    continue;
                }
                try ctx.out.print("{s:<24} {s:<12} → {s}\n", .{ target, c.current, c.latest });
                const new_entry = install_mod.install(
                    ctx.io,
                    ctx.arena,
                    ctx.gpa,
                    meta,
                    .{ .version = c.latest, .mirror = cfg.mirror, .proxy = cfg.effectiveProxy(&ctx.env), .env = &ctx.env },
                    home,
                    ctx.out,
                ) catch |e| {
                    try ctx.err.print("lspm: {s} 升级失败: {s}\n", .{ target, describeInstallError(e) });
                    continue;
                };
                try lock.put(target, new_entry);
                try lock.save(ctx.io, ctx.gpa, lock_path);
            },
        }
    }

    if (dry_run and changed > 0) {
        try ctx.out.print("\n共 {d} 个可升级（dry-run，未改动磁盘）\n", .{changed});
    }
    if (!dry_run and changed > 0) try syncLinks(ctx, home, &lock);
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// gc
// ---------------------------------------------------------------------------

fn cmdGc(ctx: Context, args: []const [:0]const u8) !u8 {
    var force = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-y")) {
            force = true;
        } else {
            return usageError(ctx, "gc 只接受 --force");
        }
    }

    const home = (try lspmHomeOrReport(ctx)) orelse return ExitCode.failure;
    const lock = (try loadLockOrReport(ctx, home)) orelse return ExitCode.failure;

    const p = try gc_mod.plan(ctx.arena, ctx.io, home, &lock);

    if (p.isEmpty()) {
        try ctx.out.writeAll("✓ 无需清理\n");
        return ExitCode.ok;
    }

    for (p.orphan_dirs) |name| try ctx.out.print("  孤儿版本目录  {s}\n", .{name});
    for (p.stale_tmps) |name| try ctx.out.print("  残留临时目录  {s}\n", .{name});
    for (p.cache_files) |path| try ctx.out.print("  过期缓存      {s}\n", .{path});

    if (!force) {
        try ctx.out.print("\n共 {d} 项待清理（dry-run）。加 --force 实际删除。\n", .{p.total()});
        return ExitCode.ok;
    }

    const removed = try gc_mod.apply(ctx.io, home, p);
    try ctx.out.print("\n✓ 已清理 {d} 项\n", .{removed});
    return ExitCode.ok;
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    out_buf: std.Io.Writer.Allocating,
    err_buf: std.Io.Writer.Allocating,
    code: u8 = 0,

    fn init() Harness {
        return .{
            .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator),
            .env = std.process.Environ.Map.init(std.testing.allocator),
            .out_buf = .init(std.testing.allocator),
            .err_buf = .init(std.testing.allocator),
        };
    }

    fn deinit(self: *Harness) void {
        self.arena_state.deinit();
        self.env.deinit();
        self.out_buf.deinit();
        self.err_buf.deinit();
    }

    fn invoke(self: *Harness, argv: []const [:0]const u8) !void {
        self.code = try run(.{
            .io = testing.io,
            .gpa = testing.allocator,
            .arena = self.arena_state.allocator(),
            .env = self.env,
            .out = &self.out_buf.writer,
            .err = &self.err_buf.writer,
        }, argv);
    }

    fn stdout(self: *Harness) []const u8 {
        return self.out_buf.written();
    }

    fn stderr(self: *Harness) []const u8 {
        return self.err_buf.written();
    }
};

test "无参数时打印用法并返回 0" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{});
    try testing.expectEqual(ExitCode.ok, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stdout(), "用法") != null);
    try testing.expectEqualStrings("", h.stderr());
}

test "help 与 --help 均返回用法" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{"lspm"});
    try testing.expectEqual(ExitCode.ok, h.code);

    try h.invoke(&.{ "lspm", "help" });
    try testing.expectEqual(ExitCode.ok, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stdout(), "install <name>") != null);

    try h.invoke(&.{ "lspm", "--help" });
    try testing.expectEqual(ExitCode.ok, h.code);
    try h.invoke(&.{ "lspm", "-h" });
    try testing.expectEqual(ExitCode.ok, h.code);
}

test "version 与 -V 输出版本号" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "version" });
    try testing.expectEqual(ExitCode.ok, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stdout(), version) != null);

    try h.invoke(&.{ "lspm", "-V" });
    try testing.expectEqual(ExitCode.ok, h.code);
    try h.invoke(&.{ "lspm", "--version" });
    try testing.expectEqual(ExitCode.ok, h.code);
}

test "未知命令返回 2 并输出用法到 stderr" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "bogus" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "未知命令") != null);
    try testing.expectEqualStrings("", h.stdout());
}

test "install 缺少名称时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "install" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "需要 LSP 名称") != null);
}

test "use 缺少参数时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "use" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "需要 <name>@<version>") != null);
}

test "use 缺少 @ 时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "use", "zls" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "格式应为 <name>@<version>") != null);
}

test "use 版本号为空时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "use", "zls@" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "格式应为 <name>@<version>") != null);
}

test "use 只接受一个参数" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "use", "zls@0.17.0", "0.16.1" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "只接受一个") != null);
}

test "无 HOME 时 use 报错并返回 1" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "use", "zls@0.17.0" });
    try testing.expectEqual(ExitCode.failure, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "无法确定数据目录") != null);
}

test "upgrade 缺少目标时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "upgrade" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "需要 LSP 名称或 --all") != null);
}

test "upgrade 同时给名称和 --all 返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "upgrade", "zls", "--all" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "不能同时指定") != null);
}

test "gc 拒绝未知选项" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "gc", "--bogus" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "只接受 --force") != null);
}

test "无 HOME 时 doctor 报错并返回 1" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "doctor" });
    try testing.expectEqual(ExitCode.failure, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "无法确定数据目录") != null);
}

test "无 HOME 时 gc 报错并返回 1" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "gc" });
    try testing.expectEqual(ExitCode.failure, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "无法确定数据目录") != null);
}

test "resolve 缺少名称时返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "resolve" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "需要 LSP 名称") != null);
}

test "resolve 未知 LSP 返回 1" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "resolve", "no-such-lsp" });
    try testing.expectEqual(ExitCode.failure, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "未知 LSP") != null);
}

test "resolve --format 非法值返回 2" {
    var h = Harness.init();
    defer h.deinit();

    try h.invoke(&.{ "lspm", "resolve", "zls", "--format", "xml" });
    try testing.expectEqual(ExitCode.usage, h.code);
    try testing.expect(std.mem.indexOf(u8, h.stderr(), "只支持 json 或 text") != null);
}

test "命令名解析覆盖全部枚举" {
    try testing.expectEqual(Command.install, Command.fromArg("install").?);
    try testing.expectEqual(Command.lock, Command.fromArg("lock").?);
    try testing.expect(Command.fromArg("Install") == null);
    try testing.expect(Command.fromArg("") == null);
}

// ---------------------------------------------------------------------------
// completions
// ---------------------------------------------------------------------------

fn cmdCompletions(ctx: Context, args: []const [:0]const u8) !u8 {
    if (args.len != 1) return usageError(ctx, "completions 需要 shell 类型（bash|zsh|fish）");

    const shell = completions_mod.Shell.fromArg(args[0]) orelse {
        try ctx.err.print("lspm: 不支持的 shell '{s}'，可选: bash zsh fish\n", .{args[0]});
        return ExitCode.usage;
    };

    try completions_mod.write(ctx.out, ctx.arena, shell);
    return ExitCode.ok;
}
