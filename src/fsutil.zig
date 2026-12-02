//! 文件系统工具：路径解析、目录管理、归档解压（含路径穿越防护）。

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    MissingHomeDir,
    UnsupportedArchive,
    UnsafeArchivePath,
    ArchiveTooDeep,
} || std.mem.Allocator.Error;

pub const ArchiveKind = enum {
    tar_gz,
    tar_xz,
    zip,
    /// 单个 gzip 压缩的可执行文件（rust-analyzer 这种）。
    /// 解压后就是二进制本身，没有目录结构。
    gz,

    /// 按文件扩展名判断归档类型。
    /// `.tar.gz` 必须先于 `.gz` 判断，否则会被误判成单文件。
    pub fn fromName(name: []const u8) ?ArchiveKind {
        if (std.mem.endsWith(u8, name, ".tar.gz") or std.mem.endsWith(u8, name, ".tgz")) return .tar_gz;
        if (std.mem.endsWith(u8, name, ".tar.xz") or std.mem.endsWith(u8, name, ".txz")) return .tar_xz;
        if (std.mem.endsWith(u8, name, ".zip")) return .zip;
        if (std.mem.endsWith(u8, name, ".gz")) return .gz;
        return null;
    }
};

/// lspm 数据根目录：`$LSPM_HOME`，否则 `$HOME/.lspm`。
pub fn lspmHome(arena: std.mem.Allocator, env: std.process.Environ.Map) Error![]const u8 {
    return resolveHome(arena, env.get("LSPM_HOME"), env.get("HOME"));
}

/// 纯函数版本，便于测试：显式传入两个候选值。
pub fn resolveHome(
    arena: std.mem.Allocator,
    lspm_home: ?[]const u8,
    home: ?[]const u8,
) Error![]const u8 {
    if (lspm_home) |v| {
        if (v.len > 0) return arena.dupe(u8, v);
    }
    const h = home orelse return error.MissingHomeDir;
    if (h.len == 0) return error.MissingHomeDir;
    return std.mem.concat(arena, u8, &.{ h, "/.lspm" });
}

/// 拼接路径片段。
pub fn join(arena: std.mem.Allocator, parts: []const []const u8) Error![]const u8 {
    return std.mem.join(arena, "/", parts);
}

/// 归档内路径是否安全：拒绝绝对路径、`..` 段、Windows 盘符与反斜杠。
pub fn isSafeRelPath(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '/' or name[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (name.len >= 2 and name[1] == ':') return false;

    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// 解压归档到目标目录。先做一遍路径校验，再实际落盘。
pub fn extract(io: Io, archive_path: []const u8, dest_dir: []const u8) !void {
    const kind = ArchiveKind.fromName(archive_path) orelse return error.UnsupportedArchive;

    try Io.Dir.cwd().createDirPath(io, dest_dir);
    var dest = try Io.Dir.cwd().openDir(io, dest_dir, .{});
    defer dest.close(io);

    var file = try Io.Dir.openFileAbsolute(io, archive_path, .{});
    defer file.close(io);

    var read_buf: [64 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);

    switch (kind) {
        .tar_gz, .tar_xz => {
            // 第一遍：仅校验条目路径。
            try validateTar(&fr, kind);
            try fr.seekTo(0);
            // 第二遍：真正解压。
            switch (kind) {
                .tar_gz => {
                    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
                    var decomp = std.compress.flate.Decompress.init(&fr.interface, .gzip, &flate_buf);
                    try std.tar.extract(io, dest, &decomp.reader, .{});
                },
                .tar_xz => {
                    var decomp = try std.compress.xz.Decompress.init(&fr.interface, std.heap.page_allocator, &.{});
                    try std.tar.extract(io, dest, &decomp.reader, .{});
                },
                else => unreachable,
            }
        },
        // std.zip 的 getFilename 已拒绝绝对路径与 `..` 段，无需额外校验。
        .zip => try std.zip.extract(dest, &fr, .{}),
        // 单文件 gzip：解出来就是二进制本身，文件名去掉 `.gz`
        .gz => {
            const base = std.fs.path.basename(archive_path);
            const out_name = base[0 .. base.len - ".gz".len];
            if (out_name.len == 0 or !isSafeRelPath(out_name)) return error.UnsafeArchivePath;

            var out = try dest.createFile(io, out_name, .{ .truncate = true });
            defer out.close(io);

            var write_buf: [64 * 1024]u8 = undefined;
            var fw = out.writer(io, &write_buf);

            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var decomp = std.compress.flate.Decompress.init(&fr.interface, .gzip, &flate_buf);
            _ = try decomp.reader.streamRemaining(&fw.interface);
            try fw.interface.flush();
        },
    }
}

fn validateTar(fr: *Io.File.Reader, kind: ArchiveKind) !void {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;

    switch (kind) {
        .tar_gz => {
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var decomp = std.compress.flate.Decompress.init(&fr.interface, .gzip, &flate_buf);
            var it = std.tar.Iterator.init(&decomp.reader, .{
                .file_name_buffer = &name_buf,
                .link_name_buffer = &link_buf,
            });
            while (try it.next()) |entry| {
                if (!isSafeRelPath(entry.name)) return error.UnsafeArchivePath;
            }
        },
        .tar_xz => {
            var decomp = try std.compress.xz.Decompress.init(&fr.interface, std.heap.page_allocator, &.{});
            var it = std.tar.Iterator.init(&decomp.reader, .{
                .file_name_buffer = &name_buf,
                .link_name_buffer = &link_buf,
            });
            while (try it.next()) |entry| {
                if (!isSafeRelPath(entry.name)) return error.UnsafeArchivePath;
            }
        },
        else => unreachable,
    }
}

/// 路径是否存在。
pub fn exists(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

/// 递归删除目录树；不存在视为成功。
pub fn removeTree(io: Io, path: []const u8) !void {
    try Io.Dir.cwd().deleteTree(io, path);
}

/// 读取整个文件到 `arena`。
pub fn readFileAlloc(arena: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    var file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    return reader.interface.allocRemaining(arena, .unlimited);
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "归档类型识别" {
    try testing.expectEqual(ArchiveKind.tar_gz, ArchiveKind.fromName("a.tar.gz").?);
    try testing.expectEqual(ArchiveKind.tar_gz, ArchiveKind.fromName("a.tgz").?);
    try testing.expectEqual(ArchiveKind.tar_xz, ArchiveKind.fromName("zls-x86_64-linux.tar.xz").?);
    try testing.expectEqual(ArchiveKind.zip, ArchiveKind.fromName("clangd-linux-23.1.0.zip").?);
    try testing.expect(ArchiveKind.fromName("a.7z") == null);

    // 单文件 gzip；`.tar.gz` 必须仍然优先判成 tar_gz
    try testing.expectEqual(ArchiveKind.gz, ArchiveKind.fromName("rust-analyzer-x86_64-unknown-linux-gnu.gz").?);
    try testing.expectEqual(ArchiveKind.tar_gz, ArchiveKind.fromName("lua.tar.gz").?);
}

test "路径穿越防护" {
    try testing.expect(isSafeRelPath("bin/lua-language-server"));
    try testing.expect(isSafeRelPath("a/b/c.txt"));
    try testing.expect(!isSafeRelPath("../etc/passwd"));
    try testing.expect(!isSafeRelPath("a/../../etc/passwd"));
    try testing.expect(!isSafeRelPath("/etc/passwd"));
    try testing.expect(!isSafeRelPath("C:/windows"));
    try testing.expect(!isSafeRelPath("a\\b"));
    try testing.expect(!isSafeRelPath(""));
}

test "resolveHome 遵循 LSPM_HOME 与 HOME" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try resolveHome(arena, "/opt/lspm", "/home/u");
    try testing.expectEqualStrings("/opt/lspm", a);

    const b = try resolveHome(arena, null, "/home/u");
    try testing.expectEqualStrings("/home/u/.lspm", b);

    const c = try resolveHome(arena, "", "/home/u");
    try testing.expectEqualStrings("/home/u/.lspm", c);

    try testing.expectError(error.MissingHomeDir, resolveHome(arena, null, null));
}

test "join 拼接" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const p = try join(arena, &.{ "/home/u/.lspm", "servers", "zls@0.17.0" });
    try testing.expectEqualStrings("/home/u/.lspm/servers/zls@0.17.0", p);
}

test "extract 拒绝不支持的归档与损坏内容" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    // 不支持的扩展名
    try tmp.dir.writeFile(io, .{ .sub_path = "a.7z", .data = "x" });
    var f_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bad_ext = f_buf[0..try tmp.dir.realPathFile(io, "a.7z", &f_buf)];
    try testing.expectError(error.UnsupportedArchive, extract(io, bad_ext, dir_path));

    // 损坏的 tar.gz：必须报错而不是静默成功
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.tar.gz", .data = "this is not gzip" });
    var g_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bad_gz = g_buf[0..try tmp.dir.realPathFile(io, "bad.tar.gz", &g_buf)];
    const result = extract(io, bad_gz, dir_path);
    if (result) |_| return error.ExpectedExtractFailure else |_| {}
}

test "extract 解开单文件 gzip 并去掉 .gz 后缀" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // "hello-lspm" 的 gzip 流（gzip -n，时间戳为 0，字节固定）
    const gz_bytes = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0xcb, 0x48,
        0xcd, 0xc9, 0xc9, 0xd7, 0xcd, 0x29, 0x2e, 0xc8, 0x05, 0x00, 0xe7, 0xd7,
        0x94, 0x07, 0x0a, 0x00, 0x00, 0x00,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "ra-x86_64.gz", .data = &gz_bytes });

    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.heap.page_allocator.dupe(u8, src_buf[0..try tmp.dir.realPathFile(io, "ra-x86_64.gz", &src_buf)]);
    defer std.heap.page_allocator.free(src);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = try std.heap.page_allocator.dupe(u8, dir_buf[0..try tmp.dir.realPath(io, &dir_buf)]);
    defer std.heap.page_allocator.free(dest);

    try extract(io, src, dest);

    // 输出文件名 = 去掉 .gz
    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = out_buf[0..try tmp.dir.realPathFile(io, "ra-x86_64", &out_buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const content = try readFileAlloc(arena_state.allocator(), io, out_path);
    try testing.expectEqualStrings("hello-lspm", content);
}

test "extract 拒绝损坏的单文件 gzip" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.gz", .data = "not gzip at all" });

    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.heap.page_allocator.dupe(u8, src_buf[0..try tmp.dir.realPathFile(io, "bad.gz", &src_buf)]);
    defer std.heap.page_allocator.free(src);

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = try std.heap.page_allocator.dupe(u8, dir_buf[0..try tmp.dir.realPath(io, &dir_buf)]);
    defer std.heap.page_allocator.free(dest);

    // 具体错误名取决于 std 的实现（BadGzipHeader / TruncatedInput 等），
    // 这里只要求「必须失败」，不能静默产出空文件。
    if (extract(io, src, dest)) |_| return error.ExpectedExtractFailure else |_| {}
}

test "readFileAlloc 读回文件内容" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "abc" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPathFile(io, "x.txt", &buf)];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("abc", try readFileAlloc(arena_state.allocator(), io, path));
}
