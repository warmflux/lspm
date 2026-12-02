//! 程序入口：初始化 Io / 分配器，转交 `cli.run`，统一处理退出码。

const std = @import("std");
const lspm = @import("lspm");

pub fn main(init: std.process.Init) !void {
    // 进程级临时分配：整进程生命周期，退出时由运行时统一释放。
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    // stdout / stderr 各自绑定定长缓冲，退出前显式 flush。
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const err = &stderr_file_writer.interface;

    const code = lspm.cli.run(.{
        .io = init.io,
        .gpa = init.gpa,
        .arena = arena,
        .env = init.environ_map.*,
        .out = out,
        .err = err,
    }, argv) catch |e| blk: {
        // 未预期的错误统一在此收敛，不把 Zig 错误栈抛给用户。
        err.print("lspm: 未预期的错误: {s}\n", .{@errorName(e)}) catch {};
        break :blk lspm.cli.ExitCode.failure;
    };

    out.flush() catch {};
    err.flush() catch {};

    if (code != 0) std.process.exit(code);
}
