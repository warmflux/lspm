package model

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"sort"

	builtinreg "lspm/registry"
)

// registry 条目的来源标记，展示用。
const (
	SourceBuiltin  = "builtin"  // 二进制内嵌
	SourceUser     = "user"     // 用户目录里新增的
	SourceOverride = "override" // 用户目录里覆盖了同名内置条目
)

// LoadRegistry 加载内置 registry，再用用户目录里的同名文件覆盖。
//
// 合并规则：
//   - 内置条目打底（编译期内嵌，永远可用，不依赖当前目录）
//   - 用户目录 <userDir>/*.json 里同名的条目整体替换内置条目
//   - 用户目录里不重名的条目直接追加
//   - 用户目录不存在不算错；文件内容坏了会报错并带上文件名
func LoadRegistry(userDir string) ([]Server, error) {
	servers, err := readEmbedded()
	if err != nil {
		return nil, err
	}
	byName := make(map[string]Server, len(servers))
	for _, s := range servers {
		byName[s.Name] = s
	}

	if userDir != "" {
		userServers, err := readUserDir(userDir)
		if err != nil {
			return nil, err
		}
		for _, s := range userServers {
			if _, existed := byName[s.Name]; existed {
				s.Source = SourceOverride
			} else {
				s.Source = SourceUser
			}
			byName[s.Name] = s
		}
	}

	out := make([]Server, 0, len(byName))
	for _, s := range byName {
		out = append(out, s)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// readEmbedded 读编译期内嵌的 registry。
func readEmbedded() ([]Server, error) {
	entries, err := fs.ReadDir(builtinreg.Builtin, ".")
	if err != nil {
		return nil, err
	}
	out := make([]Server, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".json" {
			continue
		}
		content, err := fs.ReadFile(builtinreg.Builtin, entry.Name())
		if err != nil {
			return nil, err
		}
		server, err := parseServerFile(entry.Name(), content)
		if err != nil {
			return nil, err
		}
		server.Source = SourceBuiltin
		out = append(out, server)
	}
	return out, nil
}

// readUserDir 读用户 registry 目录。目录不存在视为「没有用户条目」。
func readUserDir(dir string) ([]Server, error) {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	out := make([]Server, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".json" {
			continue
		}
		content, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			return nil, err
		}
		server, err := parseServerFile(entry.Name(), content)
		if err != nil {
			return nil, err
		}
		out = append(out, server)
	}
	return out, nil
}
