package tool

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"lspm/config"
)

// RebuildResult 描述一次重建做了什么。
type RebuildResult struct {
	Recovered []string // lock 里原本没有、从磁盘找回来的
	Kept      []string // lock 里已有、磁盘仍有效的
	Skipped   []string // 被剔除的目录及原因
}

// RebuildLock 扫描 servers/ 重建 lock.json。
//
// 规则：每个 name 只保留一条生效记录——
//   - lock 里已有且磁盘上那个版本仍然有效 → 沿用；
//   - 否则取安装时间最新的有效版本；
//   - 二进制不存在的目录直接剔除（记进 Skipped）。
func RebuildLock(cfg config.Config) (*Lock, RebuildResult, error) {
	var res RebuildResult

	old, err := LoadLock(cfg.LockPath())
	if err != nil {
		// lock 损坏也要能重建：按空锁继续，但留一条提示
		old = NewLock()
		res.Skipped = append(res.Skipped, fmt.Sprintf("原 lock 无法读取，已按空锁重建: %v", err))
	}

	entries, err := os.ReadDir(cfg.ServersDir())
	if err != nil && !os.IsNotExist(err) {
		return nil, res, err
	}

	byName := map[string][]LockEntry{}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		dirName := ent.Name()
		if strings.HasPrefix(dirName, ".tmp-") {
			continue
		}
		name, version, ok := strings.Cut(dirName, "@")
		if !ok || name == "" || version == "" {
			continue
		}
		dir := filepath.Join(cfg.ServersDir(), dirName)

		entry, err := readMeta(dir)
		if err != nil || entry.BinPath == "" {
			// 没有元数据的老安装：靠 registry 推算二进制路径
			derived, derr := deriveEntry(cfg, name, version, dir)
			if derr != nil {
				res.Skipped = append(res.Skipped, fmt.Sprintf("%s: 缺少元数据且无法推算（%v）", dirName, derr))
				continue
			}
			entry = derived
		}
		if _, err := os.Stat(entry.BinPath); err != nil {
			res.Skipped = append(res.Skipped, fmt.Sprintf("%s: 二进制不存在（%s）", dirName, entry.BinPath))
			continue
		}
		entry.Name = name
		entry.Version = version
		entry.Dir = dir
		if entry.InstalledAt.IsZero() {
			if fi, err := os.Stat(dir); err == nil {
				entry.InstalledAt = fi.ModTime()
			}
		}
		byName[name] = append(byName[name], entry)
	}

	names := make([]string, 0, len(byName))
	for n := range byName {
		names = append(names, n)
	}
	sort.Strings(names)

	lock := NewLock()
	for _, name := range names {
		list := byName[name]
		pick := list[0]
		prev, hadPrev := old.Get(name)
		matchedPrev := false
		if hadPrev {
			for _, e := range list {
				if e.Version == prev.Version {
					pick = e
					matchedPrev = true
					break
				}
			}
		}
		if !matchedPrev {
			for _, e := range list[1:] {
				if e.InstalledAt.After(pick.InstalledAt) {
					pick = e
				}
			}
		}

		lock.Set(pick)
		if hadPrev {
			res.Kept = append(res.Kept, name+"@"+pick.Version)
		} else {
			res.Recovered = append(res.Recovered, name+"@"+pick.Version)
		}
	}

	if err := lock.Save(cfg.LockPath()); err != nil {
		return nil, res, fmt.Errorf("写 lock.json 失败: %w", err)
	}
	if err := RebuildLinks(cfg, lock); err != nil {
		return nil, res, err
	}
	return lock, res, nil
}
