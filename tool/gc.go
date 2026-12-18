package tool

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"lspm/config"
)

// GCResult 描述一次清理回收了什么。
type GCResult struct {
	RemovedDirs  []string
	RemovedCache []string
	FreedBytes   int64
}

// GC 清理 lock 没引用的版本目录和残留的 .tmp-* 临时目录。
// cleanCache 为 true 时把 cache/ 下的压缩包也清掉——它们随时能重新下载。
func GC(cfg config.Config, cleanCache bool) (GCResult, error) {
	lock, err := LoadLock(cfg.LockPath())
	if err != nil {
		return GCResult{}, err
	}

	// lock 里记的是完整路径，这里比对目录名（<name>@<version>）
	referenced := make(map[string]bool, len(lock.Servers))
	for _, e := range lock.Servers {
		referenced[filepath.Base(e.Dir)] = true
	}

	var res GCResult
	entries, err := os.ReadDir(cfg.ServersDir())
	if err != nil && !os.IsNotExist(err) {
		return res, err
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		name := ent.Name()
		isTemp := strings.HasPrefix(name, ".tmp-")
		if !isTemp && referenced[name] {
			continue
		}
		p := filepath.Join(cfg.ServersDir(), name)
		size := pathSize(p)
		if err := os.RemoveAll(p); err != nil {
			return res, fmt.Errorf("清理 %s 失败: %w", p, err)
		}
		res.RemovedDirs = append(res.RemovedDirs, p)
		res.FreedBytes += size
	}
	sort.Strings(res.RemovedDirs)

	if cleanCache {
		cacheEntries, err := os.ReadDir(cfg.CacheDir())
		if err != nil && !os.IsNotExist(err) {
			return res, err
		}
		for _, ent := range cacheEntries {
			p := filepath.Join(cfg.CacheDir(), ent.Name())
			size := pathSize(p)
			if err := os.RemoveAll(p); err != nil {
				return res, fmt.Errorf("清理 %s 失败: %w", p, err)
			}
			res.RemovedCache = append(res.RemovedCache, p)
			res.FreedBytes += size
		}
	}
	return res, nil
}

func pathSize(path string) int64 {
	fi, err := os.Stat(path)
	if err != nil {
		return 0
	}
	if !fi.IsDir() {
		return fi.Size()
	}
	var total int64
	_ = filepath.WalkDir(path, func(_ string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.Type().IsRegular() {
			if info, err := d.Info(); err == nil {
				total += info.Size()
			}
		}
		return nil
	})
	return total
}
