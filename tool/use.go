package tool

import (
	"fmt"
	"os"
	"path/filepath"
	"time"

	"lspm/config"
	"lspm/model"
)

// Use 把 lock 指向一个已经装在磁盘上的版本，并重建链接。不下载、不重装。
//
// 前提是 servers/<name>@<ver>/ 已经存在。优先读目录里的 .install-meta.json；
// 老安装没有元数据时，回退到 registry 按版本号推算二进制路径。
func Use(cfg config.Config, name, version string) (LockEntry, error) {
	if name == "" || version == "" {
		return LockEntry{}, fmt.Errorf("用法: lspm use <name>@<version>")
	}

	dir := cfg.ServerDir(name, version)
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return LockEntry{}, fmt.Errorf("%s@%s 还没安装（%s 不存在），先 install 再切", name, version, dir)
	}

	lock, err := LoadLock(cfg.LockPath())
	if err != nil {
		return LockEntry{}, err
	}

	entry, err := readMeta(dir)
	if err != nil || entry.BinPath == "" {
		entry, err = deriveEntry(cfg, name, version, dir)
		if err != nil {
			return LockEntry{}, err
		}
	}
	if _, err := os.Stat(entry.BinPath); err != nil {
		return LockEntry{}, fmt.Errorf("%s@%s 的二进制不存在: %s", name, version, entry.BinPath)
	}

	entry.Name = name
	entry.Version = version
	entry.Dir = dir
	entry.InstalledAt = time.Now()

	lock.Set(entry)
	if err := lock.Save(cfg.LockPath()); err != nil {
		return LockEntry{}, fmt.Errorf("写 lock.json 失败: %w", err)
	}
	if err := RebuildLinks(cfg, lock); err != nil {
		return LockEntry{}, err
	}
	return entry, nil
}

// deriveEntry 在缺少 .install-meta.json 时靠 registry 反推二进制路径。
func deriveEntry(cfg config.Config, name, version, dir string) (LockEntry, error) {
	server, ok := model.FindByName(cfg.Registry, name)
	if !ok {
		return LockEntry{}, fmt.Errorf("%s: 目录里缺少安装元数据，registry 里也查不到它，无法推算二进制路径", name)
	}
	plan, err := server.Resolve(version, cfg.Platform())
	if err != nil {
		return LockEntry{}, err
	}
	return LockEntry{
		Name:    name,
		Version: version,
		Method:  string(server.Method),
		BinPath: filepath.Join(dir, filepath.FromSlash(plan.BinaryPath)),
		Dir:     dir,
	}, nil
}
