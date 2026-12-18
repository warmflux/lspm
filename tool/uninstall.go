package tool

import (
	"fmt"
	"os"

	"lspm/config"
)

// UninstallResult 描述一次卸载做了什么。
type UninstallResult struct {
	Name     string
	Version  string
	Dir      string
	Unlinked bool // 是否同时从 lock 里移除了记录（删的是当前生效版本才会）
}

// Uninstall 删除某个 LSP 的指定版本目录，并在它是当前生效版本时清理 lock 与链接。
//
// 顺序很重要：先改 lock，再删目录。
// 反过来（先删目录后写 lock 失败）会留下指向不存在目录的记录，list 里显示「失效」；
// 现在最坏情况是留个孤儿目录，gc 能收。
func Uninstall(cfg config.Config, name, version string) (UninstallResult, error) {
	if name == "" || version == "" {
		return UninstallResult{}, fmt.Errorf("uninstall 需要 name 和 version")
	}

	lock, err := LoadLock(cfg.LockPath())
	if err != nil {
		return UninstallResult{}, err
	}

	dir := cfg.ServerDir(name, version)
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return UninstallResult{}, fmt.Errorf("%s@%s 没有安装（%s 不存在）", name, version, dir)
	}

	unlinked := false
	if e, ok := lock.Get(name); ok && e.Version == version {
		lock.Remove(name)
		if err := lock.Save(cfg.LockPath()); err != nil {
			return UninstallResult{}, fmt.Errorf("更新 lock.json 失败: %w", err)
		}
		unlinked = true
	}

	if err := os.RemoveAll(dir); err != nil {
		return UninstallResult{}, fmt.Errorf("删除 %s 失败: %w", dir, err)
	}
	if err := RebuildLinks(cfg, lock); err != nil {
		return UninstallResult{}, err
	}
	return UninstallResult{Name: name, Version: version, Dir: dir, Unlinked: unlinked}, nil
}
