//! 平台识别：仅支持 Linux amd64 / arm64（PLAN.md 强制规范：纯 Linux 优先）。

const std = @import("std");
const builtin = @import("builtin");

pub const Os = enum {
    linux,

    pub fn token(self: Os) []const u8 {
        return switch (self) {
            .linux => "linux",
        };
    }
};

pub const Arch = enum {
    amd64,
    arm64,

    /// 默认资产命名中使用的架构标识。
    pub fn token(self: Arch) []const u8 {
        return switch (self) {
            .amd64 => "amd64",
            .arm64 => "arm64",
        };
    }

    /// 别名：不同上游资产用不同写法（x86_64 / x64 / amd64）。
    pub fn aliases(self: Arch) []const []const u8 {
        return switch (self) {
            .amd64 => &.{ "amd64", "x86_64", "x64" },
            .arm64 => &.{ "arm64", "aarch64" },
        };
    }
};

pub const Error = error{ UnsupportedOs, UnsupportedArch };

pub fn currentOs() Error!Os {
    return switch (builtin.os.tag) {
        .linux => .linux,
        else => error.UnsupportedOs,
    };
}

pub fn currentArch() Error!Arch {
    return switch (builtin.cpu.arch) {
        .x86_64 => .amd64,
        .aarch64 => .arm64,
        else => error.UnsupportedArch,
    };
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

test "当前平台可识别" {
    const os = try currentOs();
    try std.testing.expectEqual(Os.linux, os);
    try std.testing.expectEqualStrings("linux", os.token());

    const arch = try currentArch();
    const expected: []const u8 = switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => unreachable,
    };
    try std.testing.expectEqualStrings(expected, arch.token());
}

test "架构别名覆盖上游常见写法" {
    try std.testing.expectEqual(@as(usize, 3), Arch.amd64.aliases().len);
    try std.testing.expectEqualStrings("x86_64", Arch.amd64.aliases()[1]);
    try std.testing.expectEqualStrings("aarch64", Arch.arm64.aliases()[1]);
}
