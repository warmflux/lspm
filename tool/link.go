package tool

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"

	"lspm/config"
)

// LinkName 是 <store>/bin 下的入口名：用二进制真实文件名，而不是 server 名。
//
// 编辑器插件通常按二进制名找可执行文件（比如 basedpyright-langserver），
// 用 server 名（basedpyright）建链接它们就认不出来。
func LinkName(entry LockEntry) string {
	return filepath.Base(entry.BinPath)
}

// RebuildLinks 按 lock 重建 <store>/bin/<linkName> 软链。
//
// 编辑器配置只接受一条绝对路径，而 servers/<name>@<ver>/… 每次升级都会变。
// 有了这条稳定入口，升级/切版本之后编辑器配置不用动。
func RebuildLinks(cfg config.Config, lock *Lock) error {
	binDir := cfg.BinDir()
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		return err
	}

	wanted := make(map[string]string, len(lock.Servers))
	for _, e := range lock.Servers {
		wanted[LinkName(e)] = e.BinPath
	}

	// 清掉 lock 里已经没有的旧链接。只动符号链接，用户自己放的文件不碰。
	entries, err := os.ReadDir(binDir)
	if err != nil {
		return err
	}
	for _, ent := range entries {
		if _, ok := wanted[ent.Name()]; ok {
			continue
		}
		p := filepath.Join(binDir, ent.Name())
		fi, err := os.Lstat(p)
		if err != nil {
			continue
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			_ = os.Remove(p)
		}
	}

	names := make([]string, 0, len(wanted))
	for n := range wanted {
		names = append(names, n)
	}
	sort.Strings(names)

	for _, name := range names {
		if err := replaceSymlink(wanted[name], filepath.Join(binDir, name)); err != nil {
			return fmt.Errorf("创建链接 %s 失败: %w", name, err)
		}
	}
	return nil
}

// replaceSymlink 原子替换：先建临时链接再 rename，避免中间出现「链接不存在」的窗口。
func replaceSymlink(target, link string) error {
	tmp := link + ".tmp"
	_ = os.Remove(tmp)
	if err := os.Symlink(target, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, link)
}
