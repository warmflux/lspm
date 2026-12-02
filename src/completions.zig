//! Shell 补全脚本生成。
//!
//! 只输出到 stdout，由用户自行 `source` 或写入补全目录，lspm 不碰用户的 shell 配置。
//! LSP 名称列表在编译期取自 registry，所以补全结果和内置清单永远一致。

const std = @import("std");
const Io = std.Io;

const registry = @import("registry.zig");

pub const Shell = enum {
    bash,
    zsh,
    fish,

    pub fn fromArg(arg: []const u8) ?Shell {
        const info = @typeInfo(Shell).@"enum";
        inline for (info.field_names, info.field_values) |name, value| {
            if (std.mem.eql(u8, arg, name)) return @enumFromInt(value);
        }
        return null;
    }

    /// 各 shell 的安装提示，写在脚本头部注释里。
    pub fn hint(self: Shell) []const u8 {
        return switch (self) {
            .bash => "# 用法: lspm completions bash > /etc/bash_completion.d/lspm\n" ++
                "#   或: source <(lspm completions bash)",
            .zsh => "# 用法: lspm completions zsh > \"${fpath[1]}/_lspm\"\n" ++
                "#   或: source <(lspm completions zsh)",
            .fish => "# 用法: lspm completions fish > ~/.config/fish/completions/lspm.fish",
        };
    }
};

const commands = [_]struct { name: []const u8, desc: []const u8 }{
    .{ .name = "install", .desc = "安装指定 LSP" },
    .{ .name = "use", .desc = "切换到已安装的另一个版本" },
    .{ .name = "list", .desc = "列出已安装的 LSP" },
    .{ .name = "resolve", .desc = "解析 LSP 启动信息" },
    .{ .name = "uninstall", .desc = "卸载 LSP" },
    .{ .name = "lock", .desc = "校验并刷新版本锁文件" },
    .{ .name = "link", .desc = "重建稳定入口软链接" },
    .{ .name = "doctor", .desc = "检查已安装 LSP 能否正常启动" },
    .{ .name = "upgrade", .desc = "升级到上游最新版本" },
    .{ .name = "gc", .desc = "清理孤儿版本与过期缓存" },
    .{ .name = "version", .desc = "显示版本" },
    .{ .name = "completions", .desc = "生成 shell 补全脚本" },
    .{ .name = "help", .desc = "显示帮助" },
};

fn commandNames(arena: std.mem.Allocator) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (commands, 0..) |c, i| {
        if (i > 0) try list.append(arena, ' ');
        try list.appendSlice(arena, c.name);
    }
    return list.toOwnedSlice(arena);
}

fn serverNames(arena: std.mem.Allocator) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (registry.names, 0..) |n, i| {
        if (i > 0) try list.append(arena, ' ');
        try list.appendSlice(arena, n);
    }
    return list.toOwnedSlice(arena);
}

pub fn write(w: *Io.Writer, arena: std.mem.Allocator, shell: Shell) !void {
    const cmds = try commandNames(arena);
    const servers = try serverNames(arena);

    switch (shell) {
        .bash => try writeBash(w, cmds, servers),
        .zsh => try writeZsh(w, cmds, servers),
        .fish => try writeFish(w, servers),
    }
}

fn writeBash(w: *Io.Writer, cmds: []const u8, servers: []const u8) !void {
    try w.print(
        \\# bash completion for lspm
        \\# 由 `lspm completions bash` 生成，请勿手改
        \\
        \\_lspm_servers="{s}"
        \\_lspm_commands="{s}"
        \\
        \\_lspm() {{
        \\    local cur prev
        \\    cur="${{COMP_WORDS[COMP_CWORD]}}"
        \\    prev="${{COMP_WORDS[COMP_CWORD-1]}}"
        \\
        \\    if [ "$COMP_CWORD" -eq 1 ]; then
        \\        COMPREPLY=( $(compgen -W "$_lspm_commands" -- "$cur") )
        \\        return 0
        \\    fi
        \\
        \\    case "${{COMP_WORDS[1]}}" in
        \\        install)
        \\            if [ "$prev" = "--version" ]; then COMPREPLY=(); return 0; fi
        \\            COMPREPLY=( $(compgen -W "$_lspm_servers --version --no-cache" -- "$cur") )
        \\            ;;
        \\        resolve)
        \\            if [ "$prev" = "--format" ]; then
        \\                COMPREPLY=( $(compgen -W "json text" -- "$cur") )
        \\                return 0
        \\            fi
        \\            COMPREPLY=( $(compgen -W "$_lspm_servers --format" -- "$cur") )
        \\            ;;
        \\        uninstall|doctor|use)
        \\            COMPREPLY=( $(compgen -W "$_lspm_servers" -- "$cur") )
        \\            ;;
        \\        upgrade)
        \\            COMPREPLY=( $(compgen -W "$_lspm_servers --all --dry-run" -- "$cur") )
        \\            ;;
        \\        gc)
        \\            COMPREPLY=( $(compgen -W "--force -y" -- "$cur") )
        \\            ;;
        \\        completions)
        \\            COMPREPLY=( $(compgen -W "bash zsh fish" -- "$cur") )
        \\            ;;
        \\        *)
        \\            COMPREPLY=()
        \\            ;;
        \\    esac
        \\}}
        \\
        \\complete -F _lspm lspm
        \\
    , .{ servers, cmds });
}

fn writeZsh(w: *Io.Writer, cmds: []const u8, servers: []const u8) !void {
    _ = cmds;
    try w.print(
        \\#compdef lspm
        \\# 由 `lspm completions zsh` 生成，请勿手改
        \\
        \\_lspm_servers=({s})
        \\
        \\_lspm() {{
        \\    local -a subcommands
        \\    subcommands=(
        \\
    , .{servers});

    for (commands) |c| {
        try w.print("        '{s}:{s}'\n", .{ c.name, c.desc });
    }

    try w.writeAll(
        \\    )
        \\
        \\    if (( CURRENT == 2 )); then
        \\        _describe 'command' subcommands
        \\        return
        \\    fi
        \\
        \\    case $words[2] in
        \\        install)
        \\            _arguments '--version[指定版本]:version:' '--no-cache[不使用缓存]' '*:lsp:(${_lspm_servers})'
        \\            ;;
        \\        resolve)
        \\            _arguments '--format[输出格式]:format:(json text)' '*:lsp:(${_lspm_servers})'
        \\            ;;
        \\        uninstall|doctor|use)
        \\            _arguments '*:lsp:(${_lspm_servers})'
        \\            ;;
        \\        upgrade)
        \\            _arguments '--all[全部]' '--dry-run[只检查不执行]' '*:lsp:(${_lspm_servers})'
        \\            ;;
        \\        gc)
        \\            _arguments '--force[实际删除]' '-y[同 --force]'
        \\            ;;
        \\        completions)
        \\            _arguments '1:shell:(bash zsh fish)'
        \\            ;;
        \\    esac
        \\}
        \\
        \\_lspm "$@"
        \\
    );
}

fn writeFish(w: *Io.Writer, servers: []const u8) !void {
    try w.writeAll(
        \\# fish completion for lspm
        \\# 由 `lspm completions fish` 生成，请勿手改
        \\
        \\function __lspm_no_subcommand
        \\    for i in (commandline -opc)
        \\        if contains -- $i install use list resolve uninstall lock doctor upgrade gc version completions help
        \\            return 1
        \\        end
        \\    end
        \\    return 0
        \\end
        \\
        \\complete -c lspm -f
        \\
    );

    for (commands) |c| {
        try w.print(
            "complete -c lspm -n __lspm_no_subcommand -a {s} -d '{s}'\n",
            .{ c.name, c.desc },
        );
    }

    try w.print(
        \\
        \\complete -c lspm -n '__fish_seen_subcommand_from install uninstall doctor use' -a "{s}"
        \\complete -c lspm -n '__fish_seen_subcommand_from resolve upgrade' -a "{s}"
        \\complete -c lspm -n '__fish_seen_subcommand_from install' -l version -d '指定版本' -r
        \\complete -c lspm -n '__fish_seen_subcommand_from install' -l no-cache -d '不使用缓存'
        \\complete -c lspm -n '__fish_seen_subcommand_from resolve' -l format -d '输出格式' -xa 'json text'
        \\complete -c lspm -n '__fish_seen_subcommand_from upgrade' -l all -d '全部升级'
        \\complete -c lspm -n '__fish_seen_subcommand_from upgrade' -l dry-run -d '只检查不执行'
        \\complete -c lspm -n '__fish_seen_subcommand_from gc' -l force -d '实际删除'
        \\complete -c lspm -n '__fish_seen_subcommand_from completions' -a 'bash zsh fish'
        \\
    , .{ servers, servers });
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

fn render(arena: std.mem.Allocator, shell: Shell) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try write(&aw.writer, arena, shell);
    return aw.written();
}

test "bash 补全包含全部命令与 LSP 名" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try render(arena, .bash);
    try testing.expect(std.mem.indexOf(u8, out, "complete -F _lspm lspm") != null);
    for (registry.names) |n| {
        try testing.expect(std.mem.indexOf(u8, out, n) != null);
    }
    try testing.expect(std.mem.indexOf(u8, out, "uninstall") != null);
}

test "zsh 补全带 #compdef 与子命令描述" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try render(arena, .zsh);
    try testing.expect(std.mem.startsWith(u8, out, "#compdef lspm"));
    try testing.expect(std.mem.indexOf(u8, out, "'install:安装指定 LSP'") != null);
}

test "fish 补全包含 subcommand 判定函数" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try render(arena, .fish);
    try testing.expect(std.mem.indexOf(u8, out, "function __lspm_no_subcommand") != null);
    try testing.expect(std.mem.indexOf(u8, out, "complete -c lspm -f") != null);
}

test "Shell.fromArg 大小写敏感且拒绝未知值" {
    try testing.expectEqual(Shell.bash, Shell.fromArg("bash").?);
    try testing.expectEqual(Shell.zsh, Shell.fromArg("zsh").?);
    try testing.expectEqual(Shell.fish, Shell.fromArg("fish").?);
    try testing.expect(Shell.fromArg("powershell") == null);
    try testing.expect(Shell.fromArg("Bash") == null);
}
