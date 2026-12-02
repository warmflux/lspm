//! 下载与校验：HTTP 拉取、SHA256 校验、GitHub Release 版本查询。

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    HttpStatus,
    /// release API 返回 404：指定的 tag 在上游不存在。
    /// 与 `HttpStatus` 分开，才能告诉用户「版本号写错了」而不是「下载失败」。
    ReleaseNotFound,
    ChecksumMismatch,
    MissingTagName,
    ResponseTooLarge,
} || std.mem.Allocator.Error;

pub const user_agent = "lspm/" ++ @import("cli.zig").version;

/// 计算 SHA256 并编码为小写 hex。
pub fn sha256Hex(data: []const u8, out: *[64]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    out.* = std.fmt.bytesToHex(digest, .lower);
}

/// 流式计算文件 SHA256（不把整个文件读进内存）。
pub fn fileSha256Hex(io: Io, path: []const u8) ![64]u8 {
    var file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try reader.interface.readSliceShort(&chunk);
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// 建立 HTTP 客户端；`proxy` 非空时同时用作 http/https 代理。
/// 代理串交给 std 解析，支持 `http://user:pass@host:port`、`socks5://host:port` 等写法。
fn newClient(
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.mem.Allocator,
    proxy: ?[]const u8,
) !std.http.Client {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    if (proxy) |p| {
        if (p.len > 0) {
            // 用只含代理变量的临时环境表，保证配置里的 proxy 覆盖外部 http_proxy
            var env = std.process.Environ.Map.init(arena);
            try env.put("http_proxy", p);
            try env.put("https_proxy", p);
            try client.initDefaultProxies(arena, &env);
        }
    }
    return client;
}

const ua_headers = [_]std.http.Header{
    .{ .name = "user-agent", .value = user_agent },
    .{ .name = "accept", .value = "application/vnd.github+json" },
};

/// 下载 `url` 到 `dest_path`；`expected_sha256` 非空时校验。
/// 失败自动重试（默认 3 次）。
///
/// 实际写入的是 `dest_path.part`，校验通过后才原子改名成 `dest_path`：
/// 这样半截文件永远不会被当成「已下载好的缓存」复用，也支持中断后续传。
///
/// `discard_partial` 为真时先删掉旧 `.part` 再下（`--no-cache` 走这条路）。
/// 残片名只取资产名、不含版本，跨版本可能串味：一个来路不明的半截文件
/// 会让续传分支反复拿到错位内容，三次重试全部耗尽才报 `RangeNotHonored`。
pub fn fetchToFile(
    io: Io,
    gpa: std.mem.Allocator,
    url: []const u8,
    dest_path: []const u8,
    discard_partial: bool,
    expected_sha256: ?[]const u8,
    retries: u8,
    proxy: ?[]const u8,
    out: ?*Io.Writer,
) !void {
    const part_path = try std.fmt.allocPrint(gpa, "{s}.part", .{dest_path});
    defer gpa.free(part_path);

    if (discard_partial) deleteQuiet(io, part_path);

    var attempt: u8 = 0;
    while (attempt < retries) : (attempt += 1) {
        fetchOnce(io, gpa, url, part_path, proxy, out) catch |err| {
            // 服务器不认 Range：残文件内容不可信，删掉从头来
            if (err == error.RangeNotHonored) deleteQuiet(io, part_path);
            if (attempt + 1 == retries) return err;
            continue;
        };

        if (expected_sha256) |want| {
            const got = fileSha256Hex(io, part_path) catch |e| {
                if (attempt + 1 == retries) return e;
                continue;
            };
            if (!std.mem.eql(u8, &got, want)) {
                // 校验失败可能是续传拼接错了，整份丢弃重下
                deleteQuiet(io, part_path);
                if (attempt + 1 == retries) return error.ChecksumMismatch;
                continue;
            }
        }

        try Io.Dir.renameAbsolute(part_path, dest_path, io);
        return;
    }
}

fn deleteQuiet(io: Io, path: []const u8) void {
    Io.Dir.deleteFileAbsolute(io, path) catch {};
}

/// 返回已有文件的字节数；不存在或读不到返回 0。
fn existingSize(io: Io, path: []const u8) u64 {
    var f = Io.Dir.openFileAbsolute(io, path, .{}) catch return 0;
    defer f.close(io);
    const st = f.stat(io) catch return 0;
    return st.size;
}

fn fetchOnce(
    io: Io,
    gpa: std.mem.Allocator,
    url: []const u8,
    dest_path: []const u8,
    proxy: ?[]const u8,
    out: ?*Io.Writer,
) !void {
    if (std.fs.path.dirname(dest_path)) |dir| {
        try Io.Dir.cwd().createDirPath(io, dir);
    }

    // 已有残文件则尝试续传；服务器不认 Range 时由调用方删除重来
    const resume_from = existingSize(io, dest_path);
    const resuming = resume_from > 0;

    var file = try Io.Dir.createFileAbsolute(io, dest_path, .{ .truncate = !resuming });
    defer file.close(io);

    var write_buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &write_buf);
    // 从残文件末尾接着写
    if (resuming) fw.pos = resume_from;

    var range_buf: [64]u8 = undefined;
    var headers: [3]std.http.Header = undefined;
    headers[0] = ua_headers[0];
    headers[1] = ua_headers[1];
    var header_count: usize = ua_headers.len;
    if (resuming) {
        const range_value = try std.fmt.bufPrint(&range_buf, "bytes={d}-", .{resume_from});
        headers[2] = .{ .name = "range", .value = range_value };
        header_count = 3;
        if (out) |w| try w.print("  resume 从第 {d} 字节继续\n", .{resume_from});
    }

    // 代理解析的少量分配要活到 client 用完为止，所以 arena 在 client 之后释放
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var client = try newClient(gpa, io, arena_state.allocator(), proxy);
    defer client.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &fw.interface,
        .extra_headers = headers[0..header_count],
    });
    try fw.interface.flush();

    if (resuming) {
        // 206 才是真正的续传；回 200 说明服务端忽略了 Range，内容会错位
        if (result.status != .partial_content) return error.RangeNotHonored;
    } else if (result.status != .ok) {
        return error.HttpStatus;
    }
}

/// 拉取文本响应（用于 GitHub API）。
/// 404 单独映射成 `ReleaseNotFound`，其余非 200 仍是 `HttpStatus`。
pub fn fetchAlloc(
    io: Io,
    gpa: std.mem.Allocator,
    url: []const u8,
    limit: usize,
    proxy: ?[]const u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var client = try newClient(gpa, io, arena_state.allocator(), proxy);
    defer client.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &aw.writer,
        .extra_headers = &ua_headers,
    });
    if (result.status == .not_found) return error.ReleaseNotFound;
    if (result.status != .ok) return error.HttpStatus;
    if (aw.written().len > limit) return error.ResponseTooLarge;
    return aw.toOwnedSlice();
}

/// release 中的单个资产。
pub const Asset = struct {
    name: []const u8,
    /// GitHub 提供的 `sha256:<hex>` 摘要；老仓库可能为 null。
    digest: ?[]const u8 = null,
};

/// 一次 release 查询的结果。
pub const Release = struct {
    tag: []const u8,
    assets: []const Asset,

    /// 按文件名找资产。
    pub fn find(self: Release, asset_name: []const u8) ?Asset {
        for (self.assets) |a| {
            if (std.mem.eql(u8, a.name, asset_name)) return a;
        }
        return null;
    }
};

/// 查询 release 元数据。`tag` 为 null 时取 latest。
pub fn releaseInfo(
    io: Io,
    arena: std.mem.Allocator,
    repo: []const u8,
    tag: ?[]const u8,
    proxy: ?[]const u8,
) !Release {
    // 中间数据用局部 arena，函数结束即释放，只把结果拷进调用方 arena。
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    const url = if (tag) |t|
        try std.mem.concat(tmp, u8, &.{ "https://api.github.com/repos/", repo, "/releases/tags/", t })
    else
        try std.mem.concat(tmp, u8, &.{ "https://api.github.com/repos/", repo, "/releases/latest" });

    const body = try fetchAlloc(io, tmp, url, 8 * 1024 * 1024, proxy);
    const parsed = try std.json.parseFromSlice(std.json.Value, tmp, body, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.MissingTagName,
    };

    const tag_str = switch (obj.get("tag_name") orelse return error.MissingTagName) {
        .string => |x| x,
        else => return error.MissingTagName,
    };

    var assets: std.ArrayList(Asset) = .empty;
    if (obj.get("assets")) |a| switch (a) {
        .array => |arr| {
            for (arr.items) |item| {
                if (item != .object) continue;
                const name = switch (item.object.get("name") orelse continue) {
                    .string => |x| x,
                    else => continue,
                };
                const digest: ?[]const u8 = switch (item.object.get("digest") orelse .null) {
                    .string => |x| try arena.dupe(u8, x),
                    else => null,
                };
                try assets.append(arena, .{ .name = try arena.dupe(u8, name), .digest = digest });
            }
        },
        else => {},
    };

    return .{
        .tag = try arena.dupe(u8, tag_str),
        .assets = try assets.toOwnedSlice(arena),
    };
}

/// 查询最新 release 的 tag（如 `3.19.2`、`v0.17.0`）。
pub fn latestReleaseTag(
    io: Io,
    arena: std.mem.Allocator,
    repo: []const u8,
    proxy: ?[]const u8,
) ![]const u8 {
    const rel = try releaseInfo(io, arena, repo, null, proxy);
    return rel.tag;
}

/// 从 `sha256:<hex>` 中取出十六进制摘要；格式不符返回 null。
pub fn digestHex(digest: []const u8) ?[]const u8 {
    const prefix = "sha256:";
    if (!std.mem.startsWith(u8, digest, prefix)) return null;
    const hex = digest[prefix.len..];
    if (hex.len != 64) return null;
    return hex;
}

/// 组装 GitHub release 资产下载地址。
pub fn releaseAssetUrl(
    arena: std.mem.Allocator,
    repo: []const u8,
    tag: []const u8,
    asset_name: []const u8,
) ![]const u8 {
    return std.mem.concat(arena, u8, &.{
        "https://github.com/", repo, "/releases/download/", tag, "/", asset_name,
    });
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "SHA256 已知向量" {
    var hex: [64]u8 = undefined;
    sha256Hex("abc", &hex);
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &hex,
    );

    sha256Hex("", &hex);
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &hex,
    );
}

test "文件 SHA256 与内存计算结果一致" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data = "hello lspm";
    try tmp.dir.writeFile(io, .{ .sub_path = "f.bin", .data = data });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPathFile(io, "f.bin", &path_buf)];

    const got = try fileSha256Hex(io, path);
    var want: [64]u8 = undefined;
    sha256Hex(data, &want);
    try testing.expectEqualStrings(&want, &got);
}

test "digestHex 解析 sha256 前缀" {
    const hex = "93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947";
    var buf: [71]u8 = undefined;
    const full = try std.fmt.bufPrint(&buf, "sha256:{s}", .{hex});
    try testing.expectEqualStrings(hex, digestHex(full).?);

    try testing.expect(digestHex("md5:abc") == null);
    try testing.expect(digestHex("sha256:short") == null);
}

test "资产 URL 拼接" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = try releaseAssetUrl(
        arena,
        "LuaLS/lua-language-server",
        "3.19.2",
        "lua-language-server-3.19.2-linux-x64.tar.gz",
    );
    try testing.expectEqualStrings(
        "https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-x64.tar.gz",
        url,
    );
}
