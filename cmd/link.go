package cmd

import (
	"fmt"
	"path/filepath"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var linkCmd = &cobra.Command{
	Use:   "link",
	Short: "Rebuild stable bin links from lock.json",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		lock, err := tool.LoadLock(cfg.LockPath())
		if err != nil {
			return err
		}
		if err := tool.RebuildLinks(cfg, lock); err != nil {
			return err
		}
		fmt.Printf("已重建 %d 条入口 -> %s\n", len(lock.Servers), cfg.BinDir())
		for _, name := range lock.Names() {
			e, _ := lock.Get(name)
			fmt.Printf("  %s -> %s\n", filepath.Join(cfg.BinDir(), tool.LinkName(e)), e.BinPath)
		}
		return nil
	},
}

func init() {
	rootCmd.AddCommand(linkCmd)
}
