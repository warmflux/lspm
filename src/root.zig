//! lspm 库导出面。
//!
//! 按 PLAN.md §3.1 的分层约定，只在这里对外暴露模块；内部模块之间直接
//! `@import("xxx.zig")`，单向依赖，不反向。

const std = @import("std");

pub const cli = @import("cli.zig");
pub const platform = @import("platform.zig");
pub const yaml_min = @import("yaml_min.zig");
pub const registry = @import("registry.zig");
pub const fsutil = @import("fsutil.zig");
pub const download = @import("download.zig");
pub const lock = @import("lock.zig");
pub const install = @import("install.zig");
pub const jsonw = @import("jsonw.zig");
pub const config = @import("config.zig");
pub const resolve = @import("resolve.zig");
pub const doctor = @import("doctor.zig");
pub const gc = @import("gc.zig");
pub const upgrade = @import("upgrade.zig");
pub const workspace = @import("workspace.zig");
pub const completions = @import("completions.zig");
pub const rebuild = @import("rebuild.zig");
pub const link = @import("link.zig");

/// 版本号唯一来源，`lspm version` 与后续 `--version` 均取自此处。
pub const version = cli.version;

test {
    // 确保所有导出声明的测试块被收集执行。
    std.testing.refAllDecls(@This());
}
