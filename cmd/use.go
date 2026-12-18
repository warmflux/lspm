package cmd

import (
	"fmt"
	"path/filepath"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var useCmd = &cobra.Command{
	Use:   "use <name>@<version>",
	Short: "Switch the active version of an installed lsp",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, version := tool.ParseSpec(args[0])
		if version == "" {
			return fmt.Errorf("用法: lspm use <name>@<version>")
		}

		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return fmt.Errorf("读取 registry 失败: %w", err)
		}
		lock, err := tool.LoadLock(cfg.LockPath())
		if err != nil {
			return err
		}
		old, had := lock.Get(name)

		entry, err := tool.Use(cfg, name, version)
		if err != nil {
			return err
		}

		if had && old.Version != entry.Version {
			fmt.Printf("%s: %s -> %s\n", name, old.Version, entry.Version)
			fmt.Printf("旧版本目录 %s 仍在磁盘上；不需要的话 lspm uninstall %s@%s 或 lspm gc\n", old.Dir, name, old.Version)
		} else {
			fmt.Printf("%s 当前版本 %s\n", name, entry.Version)
		}
		fmt.Printf("入口: %s\n", filepath.Join(cfg.BinDir(), tool.LinkName(entry)))
		return nil
	},
}

func init() {
	rootCmd.AddCommand(useCmd)
}
