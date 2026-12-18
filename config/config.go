package config

import (
	"context"
	"os"
	"path/filepath"
	"runtime"

	"lspm/model"
)

type Config struct {
	Os   string
	Arch string

	LspStorePath string
	RegistryPath string
	Registry     []model.Server

	Context context.Context
}

// Default 给出开箱可用的配置：~/.lspm 作为根目录，平台取当前进程。
func Default() Config {
	root := defaultStorePath()
	return Config{
		Os:           runtime.GOOS,
		Arch:         runtime.GOARCH,
		LspStorePath: root,
		RegistryPath: filepath.Join(root, "registry"),
		Context:      context.Background(),
	}
}

func defaultStorePath() string {
	if env := os.Getenv("LSPM_HOME"); env != "" {
		return env
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ".lspm"
	}
	return filepath.Join(home, ".lspm")
}

// Platform 把配置里的 os/arch 转成 model 能直接查表的平台标识。
func (c Config) Platform() model.Platform {
	return model.Platform{OS: c.Os, Arch: c.Arch}
}

// ServersDir 是已安装的 LSP 的家：<store>/servers/<name>@<version>/
func (c Config) ServersDir() string {
	return filepath.Join(c.LspStorePath, "servers")
}

// ServerDir 是某个 LSP 某个版本的安装目录。
func (c Config) ServerDir(name, version string) string {
	return filepath.Join(c.ServersDir(), name+"@"+version)
}

// CacheDir 放下载下来的压缩包，重装时可以直接命中哈希复用。
func (c Config) CacheDir() string {
	return filepath.Join(c.LspStorePath, "cache")
}

// LockPath 是全局版本锁：name → 当前生效的那一条安装记录。
func (c Config) LockPath() string {
	return filepath.Join(c.LspStorePath, "lock.json")
}

// BinDir 是给编辑器用的稳定入口目录：<store>/bin/<name> -> 当前版本二进制。
func (c Config) BinDir() string {
	return filepath.Join(c.LspStorePath, "bin")
}
