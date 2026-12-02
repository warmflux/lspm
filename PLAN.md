# LSP 管理器 (lspm) — Linux 端从零开发落地计划书（Zig 版）

> 本文件由原《LSP管理器(lspm) Linux端从零开发落地计划书》（Go 版）改写而来。
> 实现语言由 **Go 1.23+** 改为 **Zig 0.17.1**，其余产品目标、命令体系、数据格式、阶段划分保持一致。
> 项目根目录：`/home/warmflux/program/lspm`

---

## 0. 与 Go 版的差异对照

| 维度 | Go 原方案 | Zig 方案 | 说明 |
|---|---|---|---|
| 语言/工具链 | Go 1.23+ | Zig 0.17.1（`minimum_zig_version = "0.17.1"`） | 见 `build.zig.zon` |
| 依赖管理 | `go.mod` / `go.sum` | `build.zig` / `build.zig.zon` | 已存在 |
| CLI 框架 | `cobra` | **手写子命令分发**（零依赖），必要时引入 `zig-clap` | 命令数固定且少，不值得为框架付出依赖成本 |
| 包组织 | `internal/` + `pkg/` 可见性隔离 | 单一模块 `src/` 子目录，**单向 import 约定**分层 | Zig 无包级私有，靠架构纪律而非编译器 |
| YAML 解析 | `gopkg.in/yaml.v3` | `zig-yaml` 依赖 **或** 内置最小 YAML 子集解析器 | 见 §8 风险项 |
| JSON 输出 | `encoding/json` | `std.json` | 内置，无依赖 |
| HTTP 下载 | `net/http` | `std.http.Client` | 内置；断点续传用 `Range` 头 |
| 哈希校验 | `crypto/sha256` | `std.crypto.hash.sha2.Sha256` | 内置 |
| 解压 | `archive/tar` + `compress/gzip` + `archive/zip` | `std.tar` + `std.compress.flate` + `std.zip` | 全部内置 |
| 内置元数据 | 运行时读 `registry/*.yaml` | **`@embedFile` 编译期内嵌**，单二进制零外部文件 | Zig 的核心优势 |
| 交叉编译 | `GOOS/GOARCH` | `zig build -Dtarget=<arch>-linux-musl` | 静态链接，无 glibc 依赖 |
| 内存 | GC | **显式 allocator**（Arena / GPA），`defer` / `errdefer` 释放 | 无运行时，无 GC 停顿 |
| 测试 | `go test` | `zig build test` + `std.testing.fuzz` | 内置 |
| 产物体积 | ~10 MB 起 | 预期 1–3 MB（`ReleaseSmall`） | 无运行时 |

---

## 一、项目整体定位

### 核心定位

独立跨编辑器的 LSP 生命周期管理 CLI 工具，首发仅适配 Linux，不绑定任何编辑器（Neovim / Helix / Zed 通用）。解决现有工具痛点：Mason 强耦合 Neovim、版本管理混乱、无统一配置、跨编辑器无法通用。

### 核心职责（边界清晰，不越界）

- **负责**：LSP 下载、编译、版本锁定、哈希校验、环境隔离、启动参数、全局/个人配置管理
- **不负责**：编辑器专属逻辑（`root_dir`、快捷键、`on_attach`、协议能力配置）

### 技术栈选型

- **开发语言**：Zig 0.17.1 — 单二进制、零运行时、交叉编译为一等公民、标准库自带 HTTP/TLS/压缩/哈希/JSON
- **配置文件格式**：YAML（可读性优于 JSON，适合人工编辑）
- **锁文件格式**：JSON（机器读写，`std.json` 内置）
- **数据存储**：本地文件，无数据库
- **目标环境**：Linux (amd64 / arm64)，musl 静态链接

### 最终迭代目标

| 阶段 | 目标 |
|---|---|
| 基础版 | LSP 检索、下载、安装、版本锁定、本地隔离存储 |
| 进阶版 | 配置解析、参数合并、环境变量管理、健康校验 |
| 成熟版 | 编辑器适配、镜像源、版本升级、垃圾回收 |

---

## 二、技术实现决策（Zig 专属）

### 2.1 能力 → 标准库映射

| 能力 | Zig 实现 | 备注 |
|---|---|---|
| CLI 参数解析 | `init.minimal.args.toSlice(arena)` + 手写 dispatch | 0.17 起 `main` 签名为 `fn main(init: std.process.Init)` |
| I/O 抽象 | `std.Io` / `std.Io.Writer` / `std.Io.File.Writer` | 0.15+ "Writergate"：writer 必须显式绑定缓冲区并 `flush()` |
| HTTP 客户端 | `std.http.Client` | 需注入 `Io` 实例；TLS 走内置 |
| 下载流式落盘 | `Io.File.Writer` + 定长缓冲分块 | **禁止整包读入内存** |
| SHA256 | `std.crypto.hash.sha2.Sha256` | 流式 `update` + `final` |
| tar.gz | `std.tar` + `std.compress.flate` | 解压后过滤路径（防 `../` 穿越） |
| zip | `std.zip` | 同上 |
| 文件系统 | `std.fs`（`cwd().makePath`、`Dir.walk`、`rename`） | 权限用 `std.fs.File.Permissions` |
| JSON | `std.json`（解析 + `std.json.Stringify` 输出） | 锁文件与 `resolve` 输出 |
| 日志 | `std.log`（`std.log.scoped(.install)`） | 输出到 stderr |
| 单元测试 | `zig build test` | 每模块 `test` 块，网络逻辑抽成纯函数以便 mock |
| 模糊测试 | `std.testing.fuzz` | 用于 YAML / registry 解析健壮性 |

### 2.2 分配器策略

| 用途 | 分配器 | 生命周期 |
|---|---|---|
| 进程级长期数据（配置树、registry 缓存） | `std.heap.smp_allocator` 或 `init.arena` | 整个进程 |
| 单条命令的临时数据 | 独立 `ArenaAllocator` | 命令结束统一 `deinit` |
| 下载/解压缓冲 | 栈上定长数组（如 64 KiB） | 函数作用域 |
| 测试 | `std.testing.allocator` | 自动检测泄漏 |

规则：**任何 `alloc` 必须有对应 `defer free` 或 `errdefer free`；不允许隐式泄漏。**

### 2.3 错误处理约定

- 全部用 `error{}` 集合 + `try` 传播，**不使用 panic 处理可恢复错误**（`unreachable` 仅用于逻辑不变量）
- 面向用户的错误信息统一在 `cli.zig` 顶层 `catch` 处格式化，附 `exit code`
- 自定义错误集：`error.{ RegistryNotFound, DownloadFailed, ChecksumMismatch, UnsupportedArch, InstallCorrupted, ConfigInvalid }`

### 2.4 内置元数据：`@embedFile`

Zig 把 registry YAML 直接编进二进制：

```zig
const builtin_registry = .{
    .{ .name = "gopls",   .yaml = @embedFile("../registry/gopls.yaml") },
    .{ .name = "clangd",  .yaml = @embedFile("../registry/clangd.yaml") },
    .{ .name = "pyright", .yaml = @embedFile("../registry/pyright.yaml") },
};
```

好处：单文件分发、无 CWD 依赖、启动即用；用户自定义 registry 目录作为可选覆盖（进阶版）。

---

## 三、项目目录架构

### 3.1 仓库结构

```
lspm/
├── build.zig                 # 构建脚本（已存在，需扩展：跨编译矩阵、test step、embed 路径）
├── build.zig.zon             # 包清单 / 依赖（已存在）
├── src/
│   ├── main.zig              # 程序入口：初始化 Io / allocator，转交 cli.run
│   ├── root.zig              # 库导出（供 test 与后续嵌入使用）
│   ├── cli.zig               # 子命令分发、help、version、参数校验、顶层错误格式化
│   ├── registry.zig          # 内置/自定义 registry 元数据解析与查询
│   ├── install.zig           # 安装编排：下载 → 校验 → 解压 → 落位 → 写锁
│   ├── config.zig            # 用户配置加载 + 与默认配置增量合并
│   ├── lock.zig              # lock.json 读写、版本记录
│   ├── resolve.zig           # 解析最终启动参数，输出标准 JSON
│   ├── download.zig          # HTTP 下载、Range 续传、重试、SHA256 校验
│   ├── fsutil.zig            # 目录创建、权限、解压、原子 rename、临时目录
│   ├── platform.zig          # 架构识别（linux-amd64 / linux-arm64）
│   └── yaml_min.zig          # （可选）最小 YAML 子集解析器，替代外部依赖
├── src/registry/             # 内置 LSP 元数据（编译期内嵌）
│   ├── lua-language-server.yaml
│   ├── clangd.yaml
│   ├── zls.yaml
│   └── gopls.yaml
├── configs/                  # 默认配置模板（config.example.yaml）
└── README.md
```

**分层约定（单向 import，禁止反向）**

```
cli      → install / config / lock / resolve / registry
install  → download / fsutil / platform / lock / registry
resolve  → config / lock / registry
config   → registry
download / fsutil / platform → 仅 std
```

Zig 不提供包级私有，此约定靠 code review 保证；`build.zig` 中可把 `download` / `fsutil` / `platform` 拆成独立 module，用 `.imports` 显式限制可见性（进阶做法）。

### 3.2 本地用户存储目录（Linux 固定）

```
~/.lspm/
├── servers/                  # 所有 LSP 隔离安装目录
│   ├── gopls@v0.16.0/
│   │   ├── bin/gopls
│   │   └── .install-meta.json
│   └── clangd@v18.1.0/
├── lock.json                 # 全局版本锁、哈希、安装时间
├── config.yaml               # 用户自定义配置
└── cache/                    # 下载临时文件（可清理）
```

路径解析：优先 `$LSPM_HOME`，否则 `$HOME/.lspm`。

---

## 四、分阶段迭代计划

### 阶段一：项目初始化 & 基础 CLI 框架（1 天，必做前置）

**目标**：可编译、可运行、命令骨架齐备。

**实现要点**

1. 扩展现有 `build.zig`：保留 `lspm` module + `lspm` exe + `test` step；新增 `-Dtarget` 说明与 `release` 快捷 step
2. `src/main.zig` 收敛为引导层（约 20 行）：
   - 取 `init.arena.allocator()`、`init.io`、`init.minimal.args.toSlice(arena)`
   - 调用 `cli.run(...)`，统一 `catch` 打印错误并设置退出码
3. `src/cli.zig`：手写子命令表 + 顶层 `--help` / `--version`
4. 建立 `src/root.zig` 导出面，测试可 `@import("lspm")`

**命令骨架（预留，后续迭代填充）**

```bash
lspm install <name> [--version <v>]    # 安装指定 LSP
lspm list                              # 列出已安装 LSP
lspm resolve <name> [--format json]    # 解析 LSP 启动信息
lspm uninstall <name> [--version <v>]  # 卸载
lspm lock                              # 刷新版本锁文件
lspm doctor                            # （进阶）健康检测
lspm version | --version
lspm help    | --help
```

**骨架示意**

```zig
// src/main.zig
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const code = cli.run(init.io, arena, args) catch |err| {
        std.log.err("{s}", .{@errorName(err)});
        return std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
}

// src/cli.zig
const Command = enum { install, list, resolve, uninstall, lock, doctor, version, help };
pub fn run(io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !u8 { ... }
```

**验收标准**

- `zig build` 产出 `zig-out/bin/lspm`
- `lspm --help`、`lspm version` 正常输出，退出码 0
- 未知子命令输出用法提示，退出码 2
- `zig build test` 通过

**Zig 注意**

- 0.17 的 `main` 不再是 `pub fn main() !void`，必须接收 `std.process.Init`
- 所有 `stdout` 写入需 `var buf: [1024]u8 = undefined; var w = Io.File.Writer.init(.stdout(), io, &buf);` 并 `flush()`

---

### 阶段二：核心能力 —— LSP 下载 & 安装（核心里程碑）

**目标**：`lspm install gopls` 一键完成下载 → 校验 → 解压 → 安装 → 写锁。

#### 1. 底层工具能力

| 模块 | 实现 |
|---|---|
| `platform.zig` | `builtin.os.tag == .linux`，`builtin.cpu.arch` 映射 `amd64` / `arm64`；不匹配则 `error.UnsupportedArch` |
| `download.zig` | `std.http.Client` GET；`Range: bytes=<off>-` 续传；指数退避重试（3 次，1s/2s/4s）；超时 30s；分块 64 KiB 流式写 `cache/` |
| 哈希校验 | 下载同时 `Sha256.update`，`final` 后与 registry 期望值比对，不匹配 → `error.ChecksumMismatch` 并删除临时文件 |
| `fsutil.zig` 解压 | `.tar.gz` → `std.tar.pipeToFileSystem` + `std.compress.flate`；`.zip` → `std.zip`。**必须过滤绝对路径与 `..` 段** |
| 目录管理 | `std.fs.cwd().makePath` 创建 `~/.lspm/servers/<name>@<ver>/bin` |

#### 2. Registry 元数据结构（单 LSP 标准配置）

```yaml
# registry/gopls.yaml
name: gopls
display_name: Go Language Server
os_support: [linux]
install_type: github-release      # github-release | archive-url | build-from-source（进阶）
repo: golang/tools
asset_template: "gopls-{{os}}-{{arch}}.tar.gz"
checksum_type: sha256
binary_path: "gopls"              # 解压后二进制相对路径
default_args: []
default_env:
  GO111MODULE: "on"
```

解析后结构体：

```zig
pub const ServerMeta = struct {
    name: []const u8,
    display_name: []const u8,
    os_support: []const []const u8,
    install_type: InstallType,
    repo: []const u8,
    asset_template: []const u8,
    checksum_type: []const u8,
    binary_path: []const u8,
    default_args: []const []const u8,
    default_env: []const EnvPair,
};
```

#### 3. 安装核心流程

```
读 registry → 解析架构 → 渲染下载 URL
  → 查 cache 是否已有完整包（复用）
  → 下载（续传/重试）→ SHA256 校验
  → 解压到临时目录 servers/.tmp-<rand>/
  → 定位 binary_path，chmod 0755，原子 rename 到 servers/<name>@<ver>/bin/
  → 写 lock.json（版本、哈希、路径、时间戳）
  → 清理临时目录与缓存
```

**关键约束：全流程 `errdefer` 清理**，任何一步失败都不留半成品目录。

#### 验收标准

- `lspm install gopls` 自动完成下载、校验、安装
- 目录结构完整，二进制可执行（`./bin/gopls version` 可跑）
- `lock.json` 生成正确记录
- 断网 / 哈希不匹配 / 磁盘满 → 明确报错、非零退出码、无残留目录

**Zig 注意**

- `std.http.Client` 需 `Io`，且响应体读取是 `Reader` / `Writer` 流式接口
- `std.tar` / `std.zip` 的解压 API 在 0.17 有变动，落地前先读 `$(zig env | jq -r .std_dir)/tar.zig` 确认签名
- 二进制落位用 `Dir.rename` 保证原子性，不要 `copy + delete`

---

### 阶段三：配置系统落地（参数、环境变量管理）

**目标**：区分「进程启动参数」与「LSP 协议 settings」，双层配置增量合并。

#### 1. 双层配置模型（优先级低 → 高）

1. **底层**：registry 默认配置（`default_args` / `default_env`）
2. **上层**：用户配置 `~/.lspm/config.yaml`（可单项覆盖）

#### 2. 用户配置结构

```yaml
# ~/.lspm/config.yaml
global:
  proxy: ""
  auto_check_update: false

servers:
  gopls:
    version: latest
    env:
      GOPROXY: "https://goproxy.cn"
    args: ["-log", "info"]        # 进程 CLI 参数
    settings:                     # LSP 协议配置，交给编辑器下发
      staticcheck: true
      hoverKind: "FullDocumentation"

  clangd:
    args: ["--background-index", "--clang-tidy"]
```

#### 3. 合并逻辑

```zig
pub const MergedConfig = struct {
    args: []const []const u8,      // registry.default_args ⊕ user.args（用户优先，整体替换）
    env: EnvMap,                   // 键级增量合并，用户值覆盖同键
    settings: std.json.Value,      // 原样透传，lspm 不解释语义
};
```

规则：
- `args`：用户给了就整体替换默认值（数组不做逐项拼接，避免顺序歧义）
- `env`：**键级合并**，用户覆盖同名键，未提及的默认键保留
- `settings`：完全不解释，作为不透明 JSON 透传

#### 验收标准

- 可为不同 LSP 单独配置 env / args / settings
- 配置修改后下次命令立即生效（无守护进程、无缓存失效问题）
- `resolve` 输出中 `args` 与 `settings` 严格分离，不混用

**Zig 注意**

- YAML → 结构体建议走 `std.json.Value` 中间层再映射，减少对 YAML 库 API 的耦合
- 若引入 `zig-yaml` 不稳定，退回 `yaml_min.zig`：仅支持 `key: value`、缩进嵌套、`[a, b]` 行内数组、`#` 注释，覆盖本文件全部语法

---

### 阶段四：Resolve 解析输出（对接所有编辑器）

**目标**：统一输出标准 JSON，供 Neovim / Helix / Zed 直接消费。

```bash
lspm resolve gopls --format json
```

#### 输出结构（固定规范，永久兼容）

```json
{
  "name": "gopls",
  "version": "v0.16.0",
  "bin_path": "/home/xxx/.lspm/servers/gopls@v0.16.0/bin/gopls",
  "args": ["-log", "info"],
  "env": {"GOPROXY": "https://goproxy.cn", "GO111MODULE": "on"},
  "settings": {"staticcheck": true},
  "install_valid": true
}
```

字段约定：
- `install_valid`：`bin_path` 存在且可执行（`access(X_OK)`）才为 `true`
- 未安装时退出码 1，JSON 仍输出 `install_valid: false`（便于脚本判断）
- `settings` 为不透明对象，无配置时输出 `{}`

**Zig 注意**

- 输出用 `std.json.Stringify` 直接写到缓冲 writer，避免中间 `std.json.Value` 分配
- 字段顺序稳定（结构体字段顺序即输出顺序），便于测试快照比对

#### 验收标准

- 输出结构化 JSON，可被 `jq` 解析
- 编辑器可直接读取字段启动 LSP 进程
- 未安装 / 二进制缺失场景行为符合上述约定

---

### 阶段五：配套命令完善（可用版成型）

| 命令 | 行为 |
|---|---|
| `lspm list` | 扫描 `servers/`，输出 name / version / 安装时间 / 二进制是否有效（表格 + `--format json`） |
| `lspm uninstall <name> [--version]` | 删除版本目录，清理 `lock.json` 记录；未指定 version 时交互确认 |
| `lspm lock` | 重建 `lock.json`：扫描实际安装目录，重算哈希，剔除失效记录 |
| 异常处理 | 下载失败 / 文件损坏 / 权限不足 / 网络超时 → 分类提示 + 非零退出码 |

**验收标准**

- 三个命令与阶段二产物闭环可用
- `lock.json` 与实际磁盘状态一致（`lspm lock` 幂等）
- 所有失败路径均有可读提示，无裸 `error` 名

---

## 五、进阶迭代计划（基础版完成后）

| 能力 | 设计要点 |
|---|---|
| 源码编译安装 | `install_type: build-from-source`；`cargo install` / `go install` / `npm i -g` 调用外部工具链，产物收敛到 `servers/<name>@<ver>/bin` |
| 工作区局部配置 | 从 CWD 向上查找 `.lspm.yaml`，优先级高于用户配置；`resolve` 增加 `--cwd` 参数 |
| 健康检测 | `lspm doctor`：启动进程 → 发 `initialize` → 等响应 → 5s 超时 kill，判定可用性 |
| 版本升级 | `lspm upgrade [name] [--all]`：查 GitHub latest → 对比 lock → 复用 install 流程 |
| 版本切换 | `lspm use <name>@<version>`：只改 lock 指向并重建链接，不下载不重装；前提是 `servers/<name>@<ver>/` 已存在 |
| 垃圾回收 | `lspm gc`：清理非 lock 引用的版本目录与 `cache/` |
| 镜像源 | `global.mirror` + `asset_template` 变量渲染，支持 GitHub 代理前缀 |
| 自定义 registry | `~/.lspm/registry/*.yaml` 覆盖内置（同名优先用户） |
| Shell 补全 | 生成 bash / zsh / fish 补全脚本 |

---

## 六、开发规范 & 避坑准则

### 强制规范

1. **纯 Linux 优先**：所有开发、测试仅适配 Linux，暂不兼容 Windows / macOS；非 Linux 目标直接编译期 `@compileError` 或运行期报错
2. **严格分层**：`download` / `config` / `resolve` 解耦，import 方向单向（见 §3.1）
3. **无全局硬编码**：版本、参数、路径、镜像全部可配置；`~/.lspm` 可由 `$LSPM_HOME` 覆盖
4. **边界严格**：lspm 只管进程启动，绝不接管编辑器逻辑
5. **显式内存**：每个 `alloc` 配 `defer` / `errdefer`；`zig build test` 在 `std.testing.allocator` 下零泄漏
6. **零警告**：`zig build -Doptimize=ReleaseSafe` 无 warning 方可提交

### 核心避坑点

| 坑 | 规避方式 |
|---|---|
| 混淆「进程 CLI 参数」与「LSP 协议 settings」 | 数据结构层面拆成 `args` 与 `settings` 两个字段，禁止合并 |
| 版本覆盖导致旧版本被破坏 | 目录强制 `servers/<name>@<version>/`，原子 rename 落位 |
| 损坏 / 被篡改的二进制 | 强制 SHA256 校验，不匹配即中止并删缓存 |
| 配置合并清空默认值 | 增量覆盖语义：`env` 键级合并，`args` 用户优先整体替换 |
| tar / zip 路径穿越（`../`、绝对路径） | 解压前逐条校验 entry 路径，越界直接拒绝 |
| 下载整包进内存 | 64 KiB 定长缓冲流式写盘，峰值内存恒定 |
| Zig 版本漂移导致编译失败 | `build.zig.zon` 锁定 `minimum_zig_version`；CI 固定 0.17.1 |
| 0.15+ I/O API 变更（Writergate） | 所有 writer 显式绑定缓冲并 `flush()`；不依赖旧 `std.io` 接口 |
| 中断残留半成品目录 | 全程 `errdefer` + 临时目录 + 原子 rename |

---

## 七、最小可用版本（MVP）交付清单

- [ ] 完整 CLI 命令框架（install / list / resolve / uninstall / lock / version / help）
- [ ] Linux 下 LSP 自动下载、SHA256 校验、解压、安装
- [ ] 多 LSP 独立版本隔离存储（`servers/<name>@<version>/`）
- [ ] 双层配置管理（registry 默认 + 用户 `config.yaml` 增量合并）
- [ ] 标准化 JSON 解析输出（编辑器可直接对接）
- [ ] `lock.json` 版本锁文件保障稳定性
- [ ] `zig build` / `zig build test` 全绿，`ReleaseSafe` 零警告

---

## 八、风险与待验证项

| 项 | 风险 | 应对 |
|---|---|---|
| `zig-yaml` 依赖 | 维护状态与 0.17 兼容性未知 | 优先自研 `yaml_min.zig`（语法子集已覆盖全部需求），零外部依赖 |
| `std.http.Client` 0.17 API | 0.15+ 重构频繁，签名可能变化 | 阶段二开工前先读 `std/http/Client.zig` 现状，封装 `download.zig` 单点适配 |
| `std.tar` / `std.zip` API | 同上 | 同上，封装在 `fsutil.zig` 内，不外泄 |
| GitHub Release 资产命名 | 各 LSP 命名不统一，`asset_template` 无法通用 | 每个 registry 单独声明 `asset_template`；提供 `--dry-run` 打印解析出的 URL |
| Zig 生态版本不兼容 | 0.17.1 较新，第三方库普遍滞后 | 原则：**能用标准库就不引依赖**；MVP 阶段目标零第三方依赖 |
| 网络环境（GitHub 可达性） | 国内直连不稳 | 阶段二即支持 `global.proxy`，进阶版加镜像前缀 |

---

## 九、建议实施顺序（里程碑）

| 里程碑 | 内容 | 验收 |
|---|---|---|
| M1 | 阶段一：CLI 骨架 | `zig build && ./zig-out/bin/lspm --help` |
| M2 | 阶段二：单 LSP 端到端安装 | `lspm install gopls` 成功 + `lock.json` 正确 |
| M3 | 阶段三：配置合并 | 用户 `config.yaml` 生效，`resolve` 字段正确 |
| M4 | 阶段四：JSON 输出 | Neovim 侧 `vim.lsp.start` 可直接消费 |
| M5 | 阶段五：list / uninstall / lock | 三命令闭环，异常路径全覆盖 |


---

## 十、实施进度（滚动更新）

### 已完成

| 阶段 | 状态 | 说明 |
|---|---|---|
| 阶段一 CLI 骨架 | ✅ | `main.zig` + `cli.zig`，help/version/未知命令/退出码 0/1/2 全部就位 |
| 阶段二 下载安装 | ✅ | `platform` / `yaml_min` / `registry` / `fsutil` / `download` / `lock` / `install` 全部实现并测试 |
| 阶段五 配套命令 | ✅ | `list` / `uninstall` / `lock` / `doctor` / `gc` / `upgrade` 全部实现 |
| 阶段三 配置合并 | ✅ | `config.zig`：`~/.lspm/config.yaml` 双层合并（args 整体替换 / env 键级覆盖 / settings 透传） |
| 阶段四 resolve JSON | ✅ | `resolve.zig` + `jsonw.zig`：标准 JSON 输出，字段顺序固定，未安装退出码 1 |
| 进阶：工作区配置 | ✅ | `workspace.zig`：从 CWD 向上找 `.lspm.yaml`，三层合并（registry ← 全局 ← 工作区） |
| 进阶：Shell 补全 | ✅ | `completions.zig`：bash / zsh / fish，LSP 名单编译期取自 registry |
| 进阶：断点续传 | ✅ | `Range` 续传 + `.part` 临时文件 + 校验后才原子改名 |
| 进阶：自定义 registry | ✅ | `~/.lspm/registry/*.yaml` 按 name 覆盖内置；坏文件只告警不阻断 |
| 进阶：`.gz` 单文件 | ✅ | 支持非 tar 的 gzip 资产（解压后即二进制），据此新增 rust-analyzer |
| 进阶：`lock --rebuild` | ✅ | 扫描 `servers/` 从磁盘重建丢失的记录，缓存还在则复算 sha256 |
| 进阶：`npm-install` | ✅ | `npm install --prefix <tmp>` + 读包 `package.json` 取版本；据此纳入 bashls / pyright / basedpyright / json / yaml / emmet / tailwindcss |
| 进阶：`link` 稳定入口 | ✅ | `~/.lspm/bin/<name>` → 当前版本二进制的软链接，给编辑器配置用；install/uninstall/upgrade/lock 后自动重建 |
| 进阶：`bin_links` 多入口 | ✅ | 一个 npm 包暴露多个 server 名（json/css/html 同属 `vscode-langservers-extracted`），只登记一条、其余走别名链接，避免同一包装三份 |
| 进阶：`use` 版本切换 | ✅ | `lspm use <name>@<version>` 只改 lock 指向 + 重建链接，不下载不重装；复用 `rebuild.adopt()` 的目录还原逻辑 |

测试：`zig build test` 125/125 通过（Debug，含 `std.testing.allocator` 泄漏检查）。

端到端实测（2026-12-02，`LSPM_HOME=<项目>/.e2e/home`）：

| LSP | 归档 / 方式 | 结果 |
|---|---|---|
| lua-language-server 3.19.2 | `.tar.gz` | 下载 3.6 MB → 校验 → 解压 → 安装 → 二进制 `--version` 输出 `3.19.2` |
| zls 0.17.0 | `.tar.xz` | 下载 3.9 MB → 解压 → 二进制 `--version` 输出 `0.17.0` |
| clangd 23.1.0 | `.zip` | 下载 118 MB → 解压 → 二进制 `--version` 输出 `clangd version 23.1.0` |
| gopls 0.24.0 | `go install` | 5 秒完成 → 二进制 `version` 输出 `golang.org/x/tools/gopls v0.24.0` |
| rust-analyzer 2026-11-30 | `.gz` 单文件 | 下载 15.8 MB → 解压改名 → 二进制 `--version` 输出 `rust-analyzer 0.3.3138-standalone` |

`doctor` 实测：四个 LSP 全部 `OK` 并打印版本行；手动移走 zls 二进制后显示 `MISSING` 且退出码 1。
`gc` 实测：识别孤儿版本目录与 `.tmp-*` 残留 → dry-run 列出 → `--force` 删除 → 再跑「无需清理」。
`upgrade` 实测：`--all --dry-run` 四个 LSP 全部「已是最新」（gopls 走 `go list -m` 查模块版本）；把 lock 里 zls 改成 0.16.0 后 dry-run 显示「→ 0.17.0」，实际执行后重装成功、lock 更新。
digest 校验实测：三个 GitHub LSP 的 lock 哈希与 API `assets[].digest` **逐一相符**（lua-ls `93ad326b…`、zls `dfa4514e…`、clangd `e53b1a96…`）；人为改坏缓存 1 字节后重装，提示「cache 校验失败，重新下载」并自动恢复正确哈希。
镜像源实测：`global.mirror` 设为 `https://mirror.invalid/` 后 URL 变为 `https://mirror.invalid/https://github.com/...`，失败时提示「域名解析失败（DNS），检查网络或镜像地址」。
代理实测：`global.proxy: http://127.0.0.1:1` → 0.02 秒「连接被拒绝」（证明请求确实走了代理而非直连）；清空配置后 `https_proxy` 环境变量同样生效；两者都为空时直连正常。
断点续传实测：把缓存截断到 1 MB 并改名 `*.part` 后重装 → 打印「resume 从第 1048576 字节继续」→ 续传后哈希校验通过、`.part` 自动消失；把 `.part` 换成 1 MB 全零（内容错误）→ 校验失败后整份丢弃重下，最终仍安装成功且无残留。
残片清理实测：残片名只取资产名、不含版本，跨版本会串味。装 zls 0.16.1 时撞上一个 339 字节的脏 `.part`，续传拿错位内容、三次重试全耗尽才报 `RangeNotHonored`；清掉 `.part` 后一次就过。修法：`fetchToFile` 加 `discard_partial` 开关，`install` 侧传 `!reuse_cache || cache_dirty`。三条路径实测——脏残片 + `--no-cache` → 无 resume、一次成功；脏缓存 + 脏残片 → 打印「cache 校验失败，重新下载」后成功；只有残片没有正式缓存 → 仍先 resume，校验不过再丢弃重下，最终文件 sha 与 lock 一致。
工作区配置实测：`.e2e/ws-proj/.lspm.yaml` 里的 `args`/`env`/`settings` 在项目根与 `src/deep/` 三层子目录下均生效；同时存在全局 `config.yaml` 时，`ZLS_MODE` 取工作区值、`GLOBAL_ONLY` 从全局保留、`settings` 整体替换。
Shell 补全实测：`completions bash` 通过 `bash -n` 语法检查；模拟 Tab 后一级命令、`install z` → `zls`、`install --` → 两个选项、`resolve --format` → `json text`、`completions` → `bash zsh fish` 均正确。zsh/fish 本机未安装，仅做输出内容检查，未做语法校验。
锁文件健壮性实测：把 `lock.json` 改成非法 JSON / `[]` / `{"servers":42}` / 单条记录非对象 → 均报 `LockCorrupt` 并打印「锁文件已损坏…建议先备份」，**不再静默返回空锁**（原实现会在此后的 `save()` 里把所有记录抹掉）。
配置容错实测：`config.yaml` 用 tab 缩进 → 打印「警告: 配置文件解析失败（TabIndentNotAllowed），本次按空配置处理」，命令仍正常执行。
npm-install 实测：`bash-language-server` → `5.8.1`、`pyright` → `1.1.414`，产物落在 `servers/<name>@<ver>/node_modules/.bin/<name>`；`list` 显示 VALID=yes；`doctor` 两者均 OK（pyright 走 `probe: none` 静态校验，因为它传 `--version` 只会得到 "Connection input stream is not set" 并退出 1）；删掉 `lock.json` 后 `lock --rebuild` 能凭目录结构恢复两条记录，且 sha256 与原锁**逐字节一致**；`upgrade --dry-run` 走 `npm view` 正确报「已是最新」。
npm 全量实测（node 系 6 个 server）：`yaml-language-server` 2.0.0、`emmet-language-server` 2.8.0、`tailwindcss-language-server` 0.16.0、`json-language-server` 4.10.0，全部 `doctor` OK。
**踩坑**：`@zed-industries/vscode-langservers-extracted` 4.10.8 那次 npm 发布是坏的——`files` 只声明 `packages/` 和 `bin/`，但 bin 脚本 `require('../lib/json-language-server/node/jsonServerMain.js')`，而 `lib/` 没进包（`packages/` 里只有 `html`），装完直接 `Cannot find module` 退出 1。改用官方 `vscode-langservers-extracted`（Zed 自己也是用它，4.10.0）后正常。
Neovim 端到端实测：`clangd` / `gopls` / `lua_ls` / `rust_analyzer` / `bashls` / `pyright` 六个 server 的 `cmd` 全部指向 `~/.lspm/...`，`initialized=true`，`textDocument/documentSymbol` 分别返回 3/3/3/3/2/2 个符号（clangd/gopls/lua_ls/rust_analyzer 的 `server_info` 分别自报 23.1.0 / v0.24.0 / sumneko.lua 3.19.2 / 0.3.3138-standalone）。

### 版本从哪来：registry 不锁版本，实时查上游

registry 的 YAML 里**没有版本字段**，版本永远是安装时现查的：

| 场景 | 走的端点 | 结果 |
|---|---|---|
| 不带 `--version` | `GET /repos/<repo>/releases/latest` | 上游最新**正式版**（跳过 prerelease） |
| `--version X` | `GET /repos/<repo>/releases/tags/X` | 该 tag 原样，**不区分 prerelease** |
| `lspm upgrade` | 同 `releases/latest` | 只跟正式版 |

`--version` 写不写 `v` 前缀都行：404 时用 `registry.altTag()` 换另一种写法再试一次，
两种都不存在才报 `VersionNotFound`（提示「带不带 v 前缀都试过了」）。

装到 `servers/<name>@<ver>/`，所以**多版本可以在磁盘上并存**；但 lock 是
`name → 一条记录` 的映射，`~/.lspm/bin/<name>` 只指向其中一个。

切换用 `lspm use <name>@<version>`：只改 lock 指向 + 重建链接，**不下载、不重装**，
前提是那个版本目录已经在 `servers/` 下。它复用 `rebuild.zig` 里从目录还原 entry
的逻辑（`adopt()` → `locateBinary()` + `shaFor()`），所以切换后 `list` / `resolve` /
`doctor` 看到的都是新版本；sha256 若还能在 `cache/` 里找到安装包就复算，否则记 `-`。

注意这只是「切换」，不是「共存管理」：lock 里一个名字始终只有一条记录，
被切走的旧版本目录会变成孤儿，`lspm gc` 会把它删掉。想保住旧版本就别跑 gc。

装不到的情况只有一类：**上游根本没发 release**。比如 zls 的 master 开发构建走
CI artifacts，不是 release，lspm 只认 release，这类装不了。只要上游发了 tag
（哪怕标成 prerelease），`--version` 就能装。

实测（2026-12-02）：zls 上游 release 列表最新是 `0.17.0`，没有 `0.18.0`，
`--version 0.18.0` 明确报「指定的版本在上游不存在」；`--version 0.16.1` 下载
4016540 字节、安装成功，`list` 显示 `0.16.1`。

`use` 实测（同一 home 下装两版）：`servers/` 里同时有 `zls@0.16.1` 和 `zls@0.17.0`，
lock 只记 `0.17.0`；`lspm use zls@0.16.1` 输出「zls 0.17.0 → 0.16.1」并提示旧目录
仍占着磁盘，`bin/zls` 与 lock 同步改指 `0.16.1`，`list` 显示 `0.16.1`；切回
`0.17.0` 正常，重复切同一版提示「已经是 0.17.0」；`use zls@0.99.0` 报「未安装」
并给出安装命令，`use no-such-lsp@1.0.0` 报「未知 LSP」，两者退出码均为 1。

### 编辑器集成：为什么需要 `~/.lspm/bin`

编辑器的 LSP 配置只接受一条**绝对路径**，而 `servers/<name>@<ver>/…` 每次升级都会变。
`lspm link` 把「当前版本」收敛成一条不变的路径：

```
~/.lspm/bin/<name>  ->  ~/.lspm/servers/<name>@<ver>/…   （符号链接）
```

`install` / `uninstall` / `upgrade` / `lock` 结束时都会自动重建，所以升级后
编辑器配置不用动。实测 `lspm link` 输出 14 条入口，`env -i PATH=/usr/bin:/bin`
（模拟不继承 shell 初始化的进程）下逐个发 LSP `initialize` 全部握手成功：

| 入口 | capabilities | serverInfo |
|---|---|---|
| zls | 22 | zls 0.17.0 |
| rust-analyzer | 27 | rust-analyzer 0.3.3138-standalone |
| gopls | 24 | gopls v0.24.0 |
| clangd | 31 | clangd 23.1.0 |
| lua-language-server | 24 | sumneko.lua 3.19.2 |
| bash-language-server | 11 | （未上报） |
| pyright | 16 | （未上报） |
| basedpyright | 21 | basedpyright 1.40.2 |
| json-language-server | 11 | （未上报） |
| vscode-css-language-server | 15 | （未上报） |
| vscode-html-language-server | 16 | （未上报） |
| yaml-language-server | 16 | yaml-language-server 2.0.0 |
| emmet-language-server | 2 | （未上报） |
| tailwindcss-language-server | 8 | （未上报） |

后 6 个是 Zed 原本自己用 npm 装到 `~/.local/share/zed/languages/` 下的 node 系
server。其中 css / html 和 json 是**同一个 npm 包**，如果按 server 名逐个登记，
同一个 90 MB 的包会被装三份。所以 registry 里只登记 `json-language-server` 一条，
另外两个用 `bin_links` 声明成别名：

```yaml
bin_links:
  vscode-css-language-server: vscode-css-language-server
  vscode-html-language-server: vscode-html-language-server
```

`link` 会在 `~/.lspm/bin/` 下补建这两个名字的软链接，指向同一份安装里的不同文件；
`resolve vscode-css-language-server` 命中别名时会把 `bin_path` 换成
`…/node_modules/.bin/vscode-css-language-server`，`install_valid` 重新判定。

**Zed（WSL 远程）**：远程模式下 LSP 进程跑在 WSL 里，且 WSL 侧的
`~/.config/zed/settings.json`（server settings）优先级高于 Windows 侧配置，
所以路径必须写在那里。实测日志确认切换生效：

```
切换前  binary path: "/home/warmflux/.local/share/zed/remote_extensions/work/zig/zls-0.17.0/zls"
切换后  binary path: "/home/warmflux/.lspm/bin/zls"
        "Starting ZLS      0.17.0 @ '/home/warmflux/.lspm/bin/zls'"
```

node 系 server 的启动方式不一样，日志里能看出 Zed 是用「自己的 node 运行时 +
脚本路径」拼命令的：

```
切到 lspm 前  binary path: "/home/warmflux/.local/share/mise/installs/node/24/bin/node"
              args: ["/home/warmflux/.local/share/zed/languages/yaml-language-server/…", "--stdio"]
切到 lspm 后  binary path: "/home/warmflux/.lspm/bin/yaml-language-server"
              args: ["--stdio"]
```

实测进程表确认：

```
46534  /home/warmflux/.lspm/bin/zls
92268  node /home/warmflux/.lspm/bin/yaml-language-server --stdio
```

Zed 侧还关掉了自己的 LSP 获取行为：`rust-analyzer` 加
`ignore_system_version: true`（不再查 PATH、不再下载自带版本）、
`suggest_extensions: false`、`auto_install_extensions: {}`、
`auto_update_extensions` 里把 lua/zig/java/html/emmet 锁版本。
WSL 侧 `settings.json` 共 14 条 `lsp.<name>.binary.path`，全部指向 `~/.lspm/bin/<name>`。

另外把 `~/.lspm/bin` 前置进了 `PATH`（`.bashrc` 里一个幂等 `case` 守卫，
`.bash_profile` 已 source `.bashrc`，改一处即可），终端里可以直接敲
`zls --version` / `yaml-language-server --stdio`。

唯一例外是 Java 的 `jdtls`：它不是单文件分发（带 Python 启动器的大压缩包），
lspm registry 暂未纳入，仍由 java 扩展自行下载。

`resolve` 实测：`lspm resolve zls` 输出可被 `python3 -c json.load` 解析，用户配置的 args/env/settings 全部生效；未安装的 `clangd` 输出 `install_valid:false` 且退出码 1。

网络：`api.github.com` / `github.com` 直连正常，clangd 118 MB 约 37 秒（~3.1 MB/s）；偶发单次慢（lua-ls 曾 2 分 20 秒），重试即恢复。

> 注：早期 e2e 曾用 `/tmp/lspm-e2e`，该路径位于 tmpfs，WSL 重启后内容被内核清空（`/tmp` 自身时间戳与 systemd-private 目录同期即为证据）。已改用项目内 `.e2e/`，并在 `.gitignore` 中忽略，避免把「tmpfs 被清空」误判为程序缺陷。

### 装 lspm 本体：用 `--prefix`，别手工 copy

lspm 不管理自己，每次升级后要把二进制重新装到 `PATH` 上：

```sh
zig build -Doptimize=ReleaseFast --prefix ~/.local   # → ~/.local/bin/lspm
```

漏了这步很难查：`~/.local/bin/lspm` 里还是旧的内嵌 registry，
`catalog.find("<新条目>")` 查不到就回落到默认探活，于是拿 `--version`
去跑那些「一启动就要建 LSP 连接」的 node server，doctor 报 FAILED
外加一整段 `Connection input stream is not set` 崩溃栈（tailwindcss
还会因为打印整行压缩代码超过 4KB 缓冲而报 `StreamTooLong`）。
现在这种「registry 里查不到」的情况会先打一条警告，直接指向真因。

### 与原计划的偏差（重要）

1. **registry 目录移入 `src/`**：Zig 的 `@embedFile` 只能引用模块根目录内的文件，`src/registry/*.yaml` 才能编译期内嵌。
2. **gopls 改走 `go install`**：`golang/tools` 的 GitHub release **不挂二进制资产**（assets=0，实测），已改为 `install_type: go-install` + `package: golang.org/x/tools/gopls`，安装到临时 `GOBIN` 后原子落位，版本从 `<bin> version` 输出末段解析。
3. ~~pyright 未纳入 registry~~ → **已纳入**：新增 `install_type: npm-install`，走 `npm install --prefix <tmp> <pkg>@<ver>`，产物在 `node_modules/.bin/<name>`，版本直接读包自己的 `package.json`。bash-language-server / pyright / basedpyright 都已登记（basedpyright 是 Zed v0.204 起的默认 Python server，pyright 只是默认关闭的可选项，故分开登记）。代价是需要 node/npm 运行时，与「单二进制零依赖」的目标有冲突，所以它是可选项而非默认路径。
4. **新增 zls / lua-language-server 作为主力验证目标**：二者有稳定的 `.tar.xz` / `.tar.gz` 资产，是当前最合适的回归用例；clangd 覆盖 `.zip` 分支。
5. ~~zip 解压暂未实现~~ → **已支持**：`std.zip` 的 `getFilename` 已内置绝对路径与 `..` 校验，直接调用 `std.zip.extract` 即可；clangd 现已可装（registry 的 `binary_path` 需注意上游用下划线 `clangd_{{version}}/bin/clangd`）。
6. ~~SHA256 只记录不比对~~ → **已改为强校验**：一次 `/releases/{latest|tags/<tag>}` 调用同时取 tag 与 `assets[].digest`，下载后必须与 `sha256:<hex>` 匹配，不匹配则重试、最终失败；缓存命中时同样校验，脏缓存会被丢弃重下。老仓库若无 digest 字段则降级为「仅记录本地哈希」并打印提示。
7. ~~断点续传未实现~~ → **已实现**：下载写入 `*.part`，中断后按已有字节数发 `Range` 续传；服务端回 200（忽略 Range）或哈希不符时整份丢弃重下；校验通过才原子改名成正式缓存名，因此半截文件不可能被当成完整缓存复用。
8. **Zig 0.17 API 差异**（与旧版教程不同的点）：
   - `main(init: std.process.Init)`；`init.arena` / `init.gpa` / `init.io` / `init.environ_map`
   - 环境变量不再有 `std.posix.getenv`，统一走 `std.process.Environ.Map`
   - 文件系统与 I/O 在 `std.Io.Dir` / `std.Io.File`，所有 writer 必须显式绑缓冲并 `flush()`
   - `std.mem.trimRight` → `trimEnd`；`std.time.*` 时间戳 → `Io.Timestamp.now(io, .real)`
   - `@typeInfo(T).@"enum"` 用 `field_names` / `field_values`，不再有 `fields`


### 剩余待办（进阶版）

| 项 | 说明 |
|---|---|
| 非 Linux 平台 | `platform.Os` 只有 `.linux`；macOS / Windows 未支持 |
| arm64 实测 | 代码路径完整（`arch_map`），但只在 x86_64 上跑过 |
| `build-from-source` | 真正需要编译的 LSP（`cargo install` 类）；npm 已由 `npm-install` 覆盖 |
| `jdtls` | Java 语言服务器不是单文件分发（带 Python 启动器的大压缩包），暂未纳入 registry |
| `doctor` 并行探测 | 现在是串行 5 秒超时，LSP 多时偏慢 |
| zsh / fish 补全校验 | 本机未装这两个 shell，生成脚本只做了内容检查 |

> 已完成：HTTP 代理（`global.proxy` 注入 `std.http.Client`，含环境变量回退）、
> `go-install` 安装路径与 `upgrade` 的模块版本查询、
> `npm-install` 安装路径（`npm install --prefix` + 读 `package.json` 取版本，
> `upgrade` 走 `npm view <pkg> version`，registry 可用 `probe: none` 声明无版本开关）、
> `doctor` 双探活（`--version` / `version` 子命令）+ 静态校验兜底、
> 锁文件损坏检测（`LockCorrupt` 不再静默清空）、配置解析失败警告、
> 工作区局部配置（`.lspm.yaml` 向上查找 + 三层合并）、
> Shell 补全（bash / zsh / fish）、断点续传（`Range` + `.part`）、
> 自定义 registry 覆盖、`.gz` 单文件资产、`lock --rebuild`（含 npm 软链接二进制）、
> `link` 稳定入口（`~/.lspm/bin`，供编辑器配置）、
> 版本号 `v` 前缀自动重试与准确的错误提示。
