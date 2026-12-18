package model

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
)

// Platform 用 GOOS/GOARCH 的短名描述目标平台，key 形如 "linux/amd64"。
type Platform struct {
	OS   string
	Arch string
}

// CurrentPlatform 返回当前进程所在平台。
func CurrentPlatform() Platform {
	return Platform{OS: runtime.GOOS, Arch: runtime.GOARCH}
}

// Key 是 registry 里 platforms 的键。
func (p Platform) Key() string {
	return p.OS + "/" + p.Arch
}

func (p Platform) String() string {
	return p.Key()
}

// Validate 防止拿空平台去查表，最后得到一个莫名其妙的「不支持」。
func (p Platform) Validate() error {
	if p.OS == "" || p.Arch == "" {
		return fmt.Errorf("平台信息不完整: os=%q arch=%q", p.OS, p.Arch)
	}
	return nil
}

// ParsePlatformKey 解析 "linux/amd64"。
func ParsePlatformKey(key string) (Platform, error) {
	osName, arch, ok := strings.Cut(key, "/")
	if !ok || osName == "" || arch == "" {
		return Platform{}, fmt.Errorf("平台格式应为 os/arch，实际是 %q", key)
	}
	return Platform{OS: osName, Arch: arch}, nil
}

// Resolved 是一次解析的完整结果：一个 LSP、一个版本、一个平台，到底该怎么装。
//
// 这就是那个「难受」的解药——URL、命令、哈希校验、二进制路径全在这一个结构里，
// 调用方不需要再回头去 registry 里翻字段。
type Resolved struct {
	Server   *Server
	Version  string
	Platform Platform
	Method   Method

	URL     string   // Method 为下载类时有值
	Command []string // Method 为包管理类时有值

	// SHA256 是期望哈希，形如 "sha256:<hex>" 或纯 hex。
	// 静态解析拿不到它，由上游 API（GitHub assets[].digest）或 checksum 文件填充；
	// 为空表示「没有可用的期望值」，此时 Verify 会拒绝校验而不是假装通过。
	SHA256 string

	Archive    ArchiveKind
	BinaryPath string
	Args       []string
	Env        map[string]string
}

// Resolve 把一个 Server 在指定版本、指定平台上解析成可执行的安装计划。
// 纯静态计算，不联网、不碰文件系统。
func (s *Server) Resolve(version string, p Platform) (*Resolved, error) {
	if err := p.Validate(); err != nil {
		return nil, err
	}
	if version == "" {
		return nil, fmt.Errorf("%s: 版本不能为空（registry 不锁版本，版本由上游决定）", s.Name)
	}

	rule := s.Platforms[p.Key()]
	r := &Resolved{
		Server:   s,
		Version:  version,
		Platform: p,
		Method:   s.Method,
		Args:     s.DefaultArgs,
		Env:      s.DefaultEnv,
	}

	switch s.Method {
	case MethodGithubRelease:
		asset := firstNonEmpty(rule.Asset, s.AssetTemplate)
		if asset == "" {
			return nil, fmt.Errorf("%s: 平台 %s 未配置资产名，且没有 assetTemplate", s.Name, p.Key())
		}
		asset = renderTemplate(asset, version, p)
		if rule.URL != "" {
			r.URL = renderTemplate(rule.URL, version, p)
		} else {
			if s.Repo == "" {
				return nil, fmt.Errorf("%s: github-release 缺少 repo", s.Name)
			}
			r.URL = fmt.Sprintf("https://github.com/%s/releases/download/%s/%s", s.Repo, version, asset)
		}
		r.Archive = archiveOf(rule.Archive, asset)

	case MethodArchiveURL, MethodBinaryURL:
		raw := firstNonEmpty(rule.URL, s.URL)
		if raw == "" {
			return nil, fmt.Errorf("%s: 平台 %s 没有可用的下载地址", s.Name, p.Key())
		}
		r.URL = renderTemplate(raw, version, p)
		if s.Method == MethodBinaryURL {
			r.Archive = ArchiveNone
		} else {
			r.Archive = archiveOf(rule.Archive, r.URL)
		}

	case MethodNPM:
		if s.Package == "" {
			return nil, fmt.Errorf("%s: npm 缺少 package", s.Name)
		}
		r.Command = []string{"npm", "install", "--global", s.Package + "@" + version}

	case MethodGoInstall:
		if s.Package == "" {
			return nil, fmt.Errorf("%s: go-install 缺少 package", s.Name)
		}
		// go 的模块版本必须是 v 开头，用户写 gopls@0.20.0 时补上
		if isDigitVersion(version) {
			version = "v" + version
			r.Version = version
		}
		r.Command = []string{"go", "install", s.Package + "@" + version}

	case MethodCargo:
		if s.Package == "" {
			return nil, fmt.Errorf("%s: cargo 缺少 package", s.Name)
		}
		r.Command = []string{"cargo", "install", s.Package, "--version", version}

	default:
		return nil, fmt.Errorf("%s: 未知 method %q", s.Name, s.Method)
	}

	r.BinaryPath = renderTemplate(firstNonEmpty(rule.Binary, s.BinaryPath), version, p)
	return r, nil
}

// Describe 输出人类可读的安装计划，给 --dry-run 和调试用。
func (r *Resolved) Describe() string {
	var b strings.Builder
	fmt.Fprintf(&b, "%s@%s (%s)\n", r.Server.Name, r.Version, r.Platform)
	fmt.Fprintf(&b, "  方式: %s\n", r.Method)
	if r.URL != "" {
		fmt.Fprintf(&b, "  下载: %s\n", r.URL)
	}
	if len(r.Command) > 0 {
		fmt.Fprintf(&b, "  命令: %s\n", strings.Join(r.Command, " "))
	}
	if r.Archive != "" {
		fmt.Fprintf(&b, "  压缩: %s\n", r.Archive)
	}
	if r.BinaryPath != "" {
		fmt.Fprintf(&b, "  二进制: %s\n", r.BinaryPath)
	}
	if r.SHA256 != "" {
		fmt.Fprintf(&b, "  哈希: %s\n", r.SHA256)
	} else {
		b.WriteString("  哈希: 待上游提供（下载后必须校验）\n")
	}
	return strings.TrimRight(b.String(), "\n")
}

// Verify 校验已下载文件的 sha256。expected 为空时直接报错——
// 「没有哈希」不等于「校验通过」，这是安全类代码最容易犯的错。
func (r *Resolved) Verify(path string) error {
	expected := NormalizeHash(r.SHA256)
	if expected == "" {
		return fmt.Errorf("%s@%s: 没有期望哈希，无法校验", r.Server.Name, r.Version)
	}
	actual, err := FileSHA256(path)
	if err != nil {
		return err
	}
	if actual != expected {
		return fmt.Errorf("%s@%s: 哈希不匹配\n  期望 %s\n  实际 %s", r.Server.Name, r.Version, expected, actual)
	}
	return nil
}

// FileSHA256 流式计算文件哈希，不把整个包读进内存。
func FileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()

	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// NormalizeHash 接受 "sha256:<hex>"、"<hex>" 两种写法，统一成小写 hex。
// 下载层和校验层必须用同一套规则，否则会出现「明明一样却报不匹配」。
func NormalizeHash(s string) string {
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(strings.ToLower(s), "sha256:")
	return s
}

// renderTemplate 替换 {{version}} {{os}} {{arch}}。
// 不认识的占位符原样保留，方便发现写错的模板。
func renderTemplate(tpl, version string, p Platform) string {
	if tpl == "" {
		return ""
	}
	r := strings.NewReplacer(
		"{{version}}", version,
		"{{os}}", p.OS,
		"{{arch}}", p.Arch,
	)
	return r.Replace(tpl)
}

// archiveOf 优先用显式声明，否则按文件名后缀推断。
func archiveOf(explicit, name string) ArchiveKind {
	if explicit != "" {
		return ArchiveKind(explicit)
	}
	lower := strings.ToLower(name)
	switch {
	case strings.HasSuffix(lower, ".zip"):
		return ArchiveZip
	case strings.HasSuffix(lower, ".tar.gz"), strings.HasSuffix(lower, ".tgz"):
		return ArchiveTarGz
	case strings.HasSuffix(lower, ".tar.xz"), strings.HasSuffix(lower, ".txz"):
		return ArchiveTarXz
	default:
		return ArchiveNone
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

// isDigitVersion 判断版本号是否以数字开头（即缺 v 前缀的 semver）。
func isDigitVersion(version string) bool {
	return version != "" && version[0] >= '0' && version[0] <= '9'
}
