//! 安装编排：解析版本 → 下载 → 校验 → 解压 → 落位 → 写锁。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");
const platform = @import("platform.zig");
const fsutil = @import("fsutil.zig");
const download = @import("download.zig");
const lock_mod = @import("lock.zig");

pub const Error = error{
    UnsupportedInstallType,
    UnsupportedOs,
    UnsupportedArch,
    BinaryNotFound,
    AssetNotFound,
    GoToolchainMissing,
    GoInstallFailed,
    NpmToolchainMissing,
    NpmInstallFailed,
    VersionUnknown,
    /// 指定版本在上游查不到（含 `v` 前缀两种写法都试过）。
    VersionNotFound,
} || registry.Error || fsutil.Error || download.Error;

pub const Options = struct {
    /// 指定版本（tag）；为空则查询最新 release。
    version: ?[]const u8 = null,
    /// 是否复用 cache 中已下载的安装包。
    reuse_cache: bool = true,
    /// 下载镜像前缀；非空时拼在原 URL 前（ghproxy 风格）。
    mirror: ?[]const u8 = null,
    /// 代理地址；非空时所有请求走代理。
    proxy: ?[]const u8 = null,
    /// 父进程环境变量，`go install` 需要继承后再注入 GOBIN。
    env: ?*const std.process.Environ.Map = null,
};

/// 查询 release 元数据。用户给的版本号可能多写或少写 `v` 前缀，
/// 404 时换另一种写法再试一次；两种都不存在才报 `VersionNotFound`。
fn resolveRelease(
    io: Io,
    arena: std.mem.Allocator,
    meta: registry.ServerMeta,
    opts: Options,
) !download.Release {
    return download.releaseInfo(io, arena, meta.repo, opts.version, opts.proxy) catch |e| switch (e) {
        error.ReleaseNotFound => {
            // 查的是 latest 却 404：说明该仓库根本没有 release
            const want = opts.version orelse return e;
            const alt = try registry.altTag(arena, want);
            if (std.mem.eql(u8, alt, want)) return error.VersionNotFound;
            return download.releaseInfo(io, arena, meta.repo, alt, opts.proxy) catch |e2| switch (e2) {
                error.ReleaseNotFound => error.VersionNotFound,
                else => e2,
            };
        },
        else => e,
    };
}

/// 安装一个 LSP，返回写入锁文件的条目。
pub fn install(
    io: Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    opts: Options,
    home: []const u8,
    out: *Io.Writer,
) !lock_mod.Entry {
    const os = try platform.currentOs();
    if (!meta.supportsOs(os)) return error.UnsupportedOs;
    const arch = try platform.currentArch();

    switch (meta.install_type) {
        .github_release => {},
        .go_install => return installViaGo(io, arena, gpa, meta, opts, home, out),
        .npm_install => return installViaNpm(io, arena, gpa, meta, opts, home, out),
        else => return error.UnsupportedInstallType,
    }

    // 1. 版本 + 资产清单（一次 API 调用同时拿到 tag 与各资产的 sha256）
    const rel = try resolveRelease(io, arena, meta, opts);
    const tag = rel.tag;
    const version = registry.normalizeVersion(tag);
    try out.print("→ {s} {s}\n", .{ meta.name, tag });

    // 2. 下载地址与资产名
    const asset_name = try registry.assetName(arena, meta, tag, os, arch);
    const asset = rel.find(asset_name) orelse return error.AssetNotFound;
    const expected: ?[]const u8 = if (asset.digest) |d| download.digestHex(d) else null;
    if (expected == null) try out.print("  note 上游未提供 sha256 digest，仅记录本地哈希\n", .{});

    const url = try download.releaseAssetUrl(arena, meta.repo, tag, asset_name);
    const dl_url: []const u8 = if (opts.mirror) |m| try std.mem.concat(arena, u8, &.{ m, url }) else url;
    try out.print("  url  {s}\n", .{dl_url});

    const cache_dir = try fsutil.join(arena, &.{ home, "cache" });
    const cache_path = try fsutil.join(arena, &.{ cache_dir, asset_name });

    // 3. 下载（复用缓存时先确认文件存在且非空）
    var need_download = true;
    // 缓存里躺着的旧文件校验不过，说明上下文已经变了（换版本了、或者上次下坏了），
    // 同名的 .part 更不可信，一并丢掉。首次下载则保留续传能力。
    var cache_dirty = false;
    if (opts.reuse_cache and fsutil.exists(io, cache_path)) {
        const size = fileSize(io, cache_path) catch 0;
        if (size > 0) {
            // 有上游摘要时，缓存也要校验，避免脏缓存被复用
            var cache_ok = true;
            if (expected) |want| {
                const got = download.fileSha256Hex(io, cache_path) catch null;
                cache_ok = got != null and std.mem.eql(u8, &got.?, want);
                if (!cache_ok) {
                    cache_dirty = true;
                    try out.print("  cache 校验失败，重新下载\n", .{});
                }
            }
            if (cache_ok) {
                need_download = false;
                try out.print("  cache hit ({d} bytes)\n", .{size});
            }
        }
    }
    if (need_download) {
        // --no-cache 不只是「不复用缓存」，连半截的 .part 也要清掉，
        // 否则会拿着旧残片去续传，白白耗光重试次数
        const discard_partial = !opts.reuse_cache or cache_dirty;
        try download.fetchToFile(io, gpa, dl_url, cache_path, discard_partial, expected, 3, opts.proxy, out);
        try out.print("  downloaded {d} bytes\n", .{try fileSize(io, cache_path)});
    }

    // 4. 解压到临时目录
    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    try Io.Dir.cwd().createDirPath(io, servers_dir);

    const now_ns: i96 = Io.Timestamp.now(io, .real).nanoseconds;
    const suffix = try std.fmt.allocPrint(arena, "{d}", .{now_ns});
    const tmp_name = try std.mem.concat(arena, u8, &.{ ".tmp-", meta.name, "-", suffix });
    const tmp_dir = try fsutil.join(arena, &.{ servers_dir, tmp_name });

    fsutil.removeTree(io, tmp_dir) catch {};
    errdefer fsutil.removeTree(io, tmp_dir) catch {};

    try out.print("  extract → {s}\n", .{tmp_dir});
    try fsutil.extract(io, cache_path, tmp_dir);

    // 单文件 .gz 解出来的名字带架构后缀（rust-analyzer-x86_64-unknown-linux-gnu），
    // 改成 registry 期望的名字，避免二进制名里拖一串 target triple。
    const bin_rel = try registry.binaryRelPath(arena, meta, tag, os, arch);
    if (fsutil.ArchiveKind.fromName(asset_name) == .gz) {
        try renameSingleFile(io, arena, tmp_dir, std.fs.path.basename(bin_rel));
    }

    // 5. 定位并授权二进制
    const bin_tmp = try fsutil.join(arena, &.{ tmp_dir, bin_rel });
    if (!fsutil.exists(io, bin_tmp)) return error.BinaryNotFound;

    {
        var bin_file = try Io.Dir.openFileAbsolute(io, bin_tmp, .{});
        defer bin_file.close(io);
        try bin_file.setPermissions(io, .fromMode(0o755));
    }

    // 6. 原子落位
    const final_name = try std.mem.concat(arena, u8, &.{ meta.name, "@", version });
    const final_dir = try fsutil.join(arena, &.{ servers_dir, final_name });
    if (fsutil.exists(io, final_dir)) try fsutil.removeTree(io, final_dir);
    try Io.Dir.renameAbsolute(tmp_dir, final_dir, io);

    const bin_abs = try fsutil.join(arena, &.{ final_dir, bin_rel });
    try out.print("  installed → {s}\n", .{bin_abs});

    // 7. 记录哈希
    const sha = try download.fileSha256Hex(io, cache_path);

    return .{
        .version = try arena.dupe(u8, version),
        .sha256 = try arena.dupe(u8, &sha),
        .path = final_dir,
        .bin = bin_abs,
        .installed_at = @intCast(@divTrunc(now_ns, std.time.ns_per_s)),
    };
}

/// 通过 `go install <package>@<version>` 安装，产物落在临时目录后原子落位。
fn installViaGo(
    io: Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    opts: Options,
    home: []const u8,
    out: *Io.Writer,
) !lock_mod.Entry {
    if (meta.package.len == 0) return error.UnsupportedInstallType;

    // 1. 工具链探测：没有 go 就别走下去了
    const probe = std.process.run(gpa, io, .{
        .argv = &.{ "go", "version" },
        .stdout_limit = Io.Limit.limited(1024),
        .stderr_limit = Io.Limit.limited(1024),
    }) catch |e| switch (e) {
        error.FileNotFound => return error.GoToolchainMissing,
        else => return e,
    };
    defer gpa.free(probe.stdout);
    defer gpa.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.GoToolchainMissing;

    const spec = if (opts.version) |v|
        try std.mem.concat(arena, u8, &.{ meta.package, "@", v })
    else
        try std.mem.concat(arena, u8, &.{ meta.package, "@latest" });
    try out.print("→ {s} ({s})\n", .{ meta.name, spec });

    // 2. 临时目录 + GOBIN
    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    try Io.Dir.cwd().createDirPath(io, servers_dir);

    const suffix = try std.fmt.allocPrint(arena, "{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
    const tmp_name = try std.mem.concat(arena, u8, &.{ ".tmp-", meta.name, "-", suffix });
    const tmp_dir = try fsutil.join(arena, &.{ servers_dir, tmp_name });

    fsutil.removeTree(io, tmp_dir) catch {};
    errdefer fsutil.removeTree(io, tmp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_dir);

    var child_env = std.process.Environ.Map.init(gpa);
    defer child_env.deinit();
    if (opts.env) |parent| try child_env.putAll(parent);
    try child_env.put("GOBIN", tmp_dir);

    // 3. go install
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "go", "install", spec },
        .environ_map = &child_env,
        .stdout_limit = Io.Limit.limited(16 * 1024),
        .stderr_limit = Io.Limit.limited(16 * 1024),
    }) catch |e| return e;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        try out.print("  go install: {s}\n", .{firstLine(res.stderr)});
        return error.GoInstallFailed;
    }

    // 4. 定位产物
    const bin_name = std.fs.path.basename(meta.binary_path);
    const bin_tmp = try fsutil.join(arena, &.{ tmp_dir, bin_name });
    if (!fsutil.exists(io, bin_tmp)) return error.BinaryNotFound;
    try makeExecutable(io, bin_tmp);

    // 5. 版本：跑一次 `<bin> version`
    const ver = detectBinaryVersion(arena, io, gpa, bin_tmp) catch try arena.dupe(u8, "unknown");

    return placePackage(io, arena, servers_dir, meta.name, tmp_dir, bin_name, ver, out);
}

/// 通过 `npm install --prefix <tmp> <pkg>@<ver>` 安装。
///
/// 与 go 一样是「装进临时目录再原子落位」，但产物布局是 npm 的：
/// 二进制在 `node_modules/.bin/<name>`（相对软链接），所以 bin_rel 比 go 深两层。
fn installViaNpm(
    io: Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    meta: registry.ServerMeta,
    opts: Options,
    home: []const u8,
    out: *Io.Writer,
) !lock_mod.Entry {
    if (meta.package.len == 0) return error.UnsupportedInstallType;

    // 1. 工具链探测：node/npm 是运行期依赖，缺了装上也跑不起来
    const probe = std.process.run(gpa, io, .{
        .argv = &.{ "npm", "--version" },
        .stdout_limit = Io.Limit.limited(1024),
        .stderr_limit = Io.Limit.limited(1024),
    }) catch |e| switch (e) {
        error.FileNotFound => return error.NpmToolchainMissing,
        else => return e,
    };
    defer gpa.free(probe.stdout);
    defer gpa.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.NpmToolchainMissing;

    const spec = if (opts.version) |v|
        try std.mem.concat(arena, u8, &.{ meta.package, "@", v })
    else
        try std.mem.concat(arena, u8, &.{ meta.package, "@latest" });
    try out.print("→ {s} ({s})\n", .{ meta.name, spec });

    // 2. 临时目录
    const servers_dir = try fsutil.join(arena, &.{ home, "servers" });
    try Io.Dir.cwd().createDirPath(io, servers_dir);

    const suffix = try std.fmt.allocPrint(arena, "{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
    const tmp_name = try std.mem.concat(arena, u8, &.{ ".tmp-", meta.name, "-", suffix });
    const tmp_dir = try fsutil.join(arena, &.{ servers_dir, tmp_name });

    fsutil.removeTree(io, tmp_dir) catch {};
    errdefer fsutil.removeTree(io, tmp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_dir);

    var child_env = std.process.Environ.Map.init(gpa);
    defer child_env.deinit();
    if (opts.env) |parent| try child_env.putAll(parent);
    // 走代理时显式告诉 npm，否则它只认自己的 npmrc，lspm 的 proxy 配置就失效了
    if (opts.proxy) |p| {
        try child_env.put("npm_config_proxy", p);
        try child_env.put("npm_config_https_proxy", p);
    }

    // 3. npm install。--no-save/--no-package-lock 避免它在临时目录里生成
    //    package.json / lock，只留下干净的 node_modules。
    const res = std.process.run(gpa, io, .{
        .argv = &.{
            "npm",              "install",           "--prefix",  tmp_dir,
            "--no-save",        "--no-package-lock", "--no-fund", "--no-audit",
            "--loglevel=error", spec,
        },
        .environ_map = &child_env,
        .stdout_limit = Io.Limit.limited(64 * 1024),
        .stderr_limit = Io.Limit.limited(64 * 1024),
    }) catch |e| return e;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        try out.print("  npm install: {s}\n", .{firstLine(res.stderr)});
        return error.NpmInstallFailed;
    }

    // 4. 定位 .bin 里的入口
    const bin_name = std.fs.path.basename(meta.binary_path);
    const bin_rel = try fsutil.join(arena, &.{ "node_modules", ".bin", bin_name });
    const bin_tmp = try fsutil.join(arena, &.{ tmp_dir, bin_rel });
    if (!fsutil.exists(io, bin_tmp)) return error.BinaryNotFound;
    try makeExecutable(io, bin_tmp);

    // 5. 版本：读包自己的 package.json，比再跑一次 `npm view` 准（离线也不出错）
    const ver = readNpmVersion(arena, io, tmp_dir, meta.package) catch
        try arena.dupe(u8, "unknown");

    return placePackage(io, arena, servers_dir, meta.name, tmp_dir, bin_rel, ver, out);
}

/// 读 `node_modules/<package>/package.json` 的 `version` 字段。
fn readNpmVersion(
    arena: std.mem.Allocator,
    io: Io,
    tmp_dir: []const u8,
    package: []const u8,
) ![]const u8 {
    const pj = try fsutil.join(arena, &.{ tmp_dir, "node_modules", package, "package.json" });
    const text = try fsutil.readFileAlloc(arena, io, pj);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const root = switch (parsed) {
        .object => |o| o,
        else => return error.VersionUnknown,
    };
    const raw = switch (root.get("version") orelse return error.VersionUnknown) {
        .string => |s| s,
        else => return error.VersionUnknown,
    };
    if (raw.len == 0) return error.VersionUnknown;
    return arena.dupe(u8, registry.normalizeVersion(raw));
}

/// 把临时目录原子落位成 `servers/<name>@<version>`，并算出锁条目。
/// `bin_rel` 是二进制相对临时目录的路径，落位后把前缀换成最终目录即可。
fn placePackage(
    io: Io,
    arena: std.mem.Allocator,
    servers_dir: []const u8,
    name: []const u8,
    tmp_dir: []const u8,
    bin_rel: []const u8,
    version: []const u8,
    out: *Io.Writer,
) !lock_mod.Entry {
    const final_name = try std.mem.concat(arena, u8, &.{ name, "@", version });
    const final_dir = try fsutil.join(arena, &.{ servers_dir, final_name });
    if (fsutil.exists(io, final_dir)) try fsutil.removeTree(io, final_dir);
    try Io.Dir.renameAbsolute(tmp_dir, final_dir, io);

    const bin_abs = try fsutil.join(arena, &.{ final_dir, bin_rel });
    try out.print("  installed → {s}\n", .{bin_abs});

    const sha = try download.fileSha256Hex(io, bin_abs);
    return .{
        .version = try arena.dupe(u8, version),
        .sha256 = try arena.dupe(u8, &sha),
        .path = final_dir,
        .bin = bin_abs,
        .installed_at = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s)),
    };
}

fn makeExecutable(io: Io, path: []const u8) !void {
    var f = try Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.setPermissions(io, .fromMode(0o755));
}

/// 取 `<bin> version` 输出里最后一个 token 作为版本（`gopls v0.16.2` → `0.16.2`）。
fn detectBinaryVersion(
    arena: std.mem.Allocator,
    io: Io,
    gpa: std.mem.Allocator,
    bin_path: []const u8,
) ![]const u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ bin_path, "version" },
        .stdout_limit = Io.Limit.limited(4096),
        .stderr_limit = Io.Limit.limited(4096),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.VersionUnknown;

    var it = std.mem.tokenizeAny(u8, firstLine(res.stdout), " \t");
    var last: []const u8 = "";
    while (it.next()) |tok| last = tok;
    if (last.len == 0) return error.VersionUnknown;
    return arena.dupe(u8, registry.normalizeVersion(last));
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t\r");
}

fn fileSize(io: Io, path: []const u8) !u64 {
    var file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const st = try file.stat(io);
    return st.size;
}

/// `.gz` 单文件解压后目录里只有一个文件，把它改名成 `want`（名字相同则不动）。
/// 只处理「目录里恰好一个普通文件」的情况，多个文件时保持原样交给后续定位。
fn renameSingleFile(
    io: Io,
    arena: std.mem.Allocator,
    dir_path: []const u8,
    want: []const u8,
) !void {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var only: ?[]const u8 = null;
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        count += 1;
        if (count > 1) return; // 不止一个文件，不猜
        only = try arena.dupe(u8, entry.name);
    }

    const name = only orelse return;
    if (std.mem.eql(u8, name, want)) return;

    const from = try fsutil.join(arena, &.{ dir_path, name });
    const to = try fsutil.join(arena, &.{ dir_path, want });
    try Io.Dir.renameAbsolute(from, to, io);
}

// ---------------------------------------------------------------------------
// 测试（不触网：仅验证拒绝路径）
// ---------------------------------------------------------------------------

const testing = std.testing;

test "build-from-source 类型被拒绝（不触网）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();

    var meta = try registry.find(arena, "zls");
    meta.install_type = .build_from_source;
    try testing.expectError(
        error.UnsupportedInstallType,
        install(testing.io, arena, testing.allocator, meta, .{}, "/tmp/lspm-test", &out_buf.writer),
    );
}

test "go-install 缺少 package 时被拒绝（不触网）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();

    var meta = try registry.find(arena, "zls");
    meta.install_type = .go_install;
    meta.package = "";
    try testing.expectError(
        error.UnsupportedInstallType,
        install(testing.io, arena, testing.allocator, meta, .{}, "/tmp/lspm-test", &out_buf.writer),
    );
}

test "npm-install 缺少 package 时被拒绝（不触网）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();

    var meta = try registry.find(arena, "pyright");
    meta.install_type = .npm_install;
    meta.package = "";
    try testing.expectError(
        error.UnsupportedInstallType,
        install(testing.io, arena, testing.allocator, meta, .{}, "/tmp/lspm-test", &out_buf.writer),
    );
}
