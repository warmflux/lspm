package model

import (
	"encoding/json/v2"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
)

// Method 决定一个 LSP 怎么拿到手：下载压缩包，还是执行一条安装命令。
type Method string

const (
	MethodGithubRelease Method = "github-release" // GitHub Releases 里的附件
	MethodArchiveURL    Method = "archive-url"    // 固定的压缩包地址
	MethodBinaryURL     Method = "binary-url"     // 直接下一个可执行文件，不解压
	MethodNPM           Method = "npm"
	MethodGoInstall     Method = "go-install"
	MethodCargo         Method = "cargo"
)

// ArchiveKind 压缩包类型。none 表示下载物本身就是可执行文件。
type ArchiveKind string

const (
	ArchiveZip   ArchiveKind = "zip"
	ArchiveTarGz ArchiveKind = "tar.gz"
	ArchiveTarXz ArchiveKind = "tar.xz"
	ArchiveNone  ArchiveKind = "none"
)

// PlatformRule 是「某个平台上的具体资产」，优先级高于 AssetTemplate。
//
// 上游命名毫无规律：clangd 叫 clangd-linux-<v>.zip，zls 叫 zls-x86_64-linux.tar.xz，
// 有的还带 x86_64-pc-windows-msvc 这种三元组。模板解决不了，必须允许逐平台覆盖。
type PlatformRule struct {
	Asset   string `json:"asset,omitempty"`   // 资产文件名，支持 {{version}}
	URL     string `json:"url,omitempty"`     // 完整 URL；给了就不再拼
	Archive string `json:"archive,omitempty"` // 覆盖压缩包类型
	Binary  string `json:"binary,omitempty"`  // 覆盖解压后二进制相对路径
}

// Server 是一个 LSP 的静态元数据：怎么装、装完长什么样。
//
// 这里刻意不放「版本列表」和「每个版本的哈希」。版本是上游的事，registry 一锁版本
// 就必然过期；哈希跟着版本走，写死在 registry 里只会变成陈年假数据。二者都在
// 安装时向上游 API 现取（GitHub 的 assets[].digest 就是 sha256），见 resolve.go。
type Server struct {
	Name          string                  `json:"name"`
	DisplayName   string                  `json:"displayName,omitempty"`
	Method        Method                  `json:"method"`
	Repo          string                  `json:"repo,omitempty"`          // github-release: owner/repo
	URL           string                  `json:"url,omitempty"`           // archive-url / binary-url
	Package       string                  `json:"package,omitempty"`       // npm / go-install / cargo 的包名
	AssetTemplate string                  `json:"assetTemplate,omitempty"` // 通用资产名模板，支持 {{version}} {{os}} {{arch}}
	Platforms     map[string]PlatformRule `json:"platforms,omitempty"`     // key: "linux/amd64"
	BinaryPath    string                  `json:"binaryPath,omitempty"`    // 解压后二进制相对路径，支持 {{version}}
	DefaultArgs   []string                `json:"defaultArgs,omitempty"`
	DefaultEnv    map[string]string       `json:"defaultEnv,omitempty"`

	// Source 标记来源（builtin / user / override），只用于展示，不参与序列化
	Source string `json:"-"`
}

// Registry 是全局加载后的 registry。
var Registry []Server

// ReadLspInfoFromRegistry 读取 dir 下所有 .json，每个文件描述一个 LSP。
// 目录由调用方给出，不依赖进程当前工作目录。
func ReadLspInfoFromRegistry(dir string, registry *[]Server) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".json" {
			continue
		}
		content, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			return err
		}
		server, err := parseServerFile(entry.Name(), content)
		if err != nil {
			return err
		}
		server.Source = SourceUser // 从目录读出来的都算「外部/用户」来源
		*registry = append(*registry, server)
	}
	sort.Slice(*registry, func(i, j int) bool { return (*registry)[i].Name < (*registry)[j].Name })
	return nil
}

// parseServerFile 反序列化 + 校验单个 registry 文件。
func parseServerFile(name string, content []byte) (Server, error) {
	var server Server
	if err := json.Unmarshal(content, &server); err != nil {
		return Server{}, fmt.Errorf("%s: %w", name, err)
	}
	if err := server.Validate(); err != nil {
		return Server{}, fmt.Errorf("%s: %w", name, err)
	}
	return server, nil
}

// Validate 在加载时就拦下写错的 registry，而不是等到安装到一半才炸。
func (s *Server) Validate() error {
	if s.Name == "" {
		return errors.New("缺少 name")
	}
	switch s.Method {
	case MethodGithubRelease:
		if s.Repo == "" && s.URL == "" {
			return fmt.Errorf("%s: github-release 需要 repo", s.Name)
		}
		if s.AssetTemplate == "" && len(s.Platforms) == 0 {
			return fmt.Errorf("%s: github-release 需要 assetTemplate 或 platforms", s.Name)
		}
	case MethodArchiveURL, MethodBinaryURL:
		if s.URL == "" && len(s.Platforms) == 0 {
			return fmt.Errorf("%s: %s 需要 url 或 platforms", s.Name, s.Method)
		}
	case MethodNPM, MethodGoInstall, MethodCargo:
		if s.Package == "" {
			return fmt.Errorf("%s: %s 需要 package", s.Name, s.Method)
		}
	case "":
		return fmt.Errorf("%s: 缺少 method", s.Name)
	default:
		return fmt.Errorf("%s: 未知 method %q", s.Name, s.Method)
	}
	for key := range s.Platforms {
		if _, err := ParsePlatformKey(key); err != nil {
			return fmt.Errorf("%s: platforms[%q]: %w", s.Name, key, err)
		}
	}
	return nil
}

// FindByName 按名字查 registry。
func FindByName(registry []Server, name string) (*Server, bool) {
	for i := range registry {
		if registry[i].Name == name {
			return &registry[i], true
		}
	}
	return nil, false
}

// PrintRegistry 打印 registry 概览：名字、获取方式、支持平台。
func PrintRegistry(registry []Server) {
	for _, s := range registry {
		platforms := make([]string, 0, len(s.Platforms))
		for key := range s.Platforms {
			platforms = append(platforms, key)
		}
		sort.Strings(platforms)
		fmt.Printf("%-12s %-16s %s\n", s.Name, s.Method, joinOrDash(platforms))
	}
}

func joinOrDash(items []string) string {
	if len(items) == 0 {
		return "-"
	}
	out := ""
	for i, item := range items {
		if i > 0 {
			out += ","
		}
		out += item
	}
	return out
}
