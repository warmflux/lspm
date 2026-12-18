package cmd

import (
	"fmt"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var lockCmd = &cobra.Command{
	Use:   "lock",
	Short: "Rebuild lock.json from what is on disk",
	Long:  "扫描 servers/ 重建 lock.json：沿用仍有效的记录、找回丢失的记录、剔除二进制缺失的目录",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return fmt.Errorf("读取 registry 失败: %w", err)
		}

		lock, res, err := tool.RebuildLock(cfg)
		if err != nil {
			return err
		}
		for _, s := range res.Skipped {
			fmt.Printf("剔除 %s\n", s)
		}
		for _, r := range res.Recovered {
			fmt.Printf("找回 %s\n", r)
		}
		for _, k := range res.Kept {
			fmt.Printf("保留 %s\n", k)
		}
		fmt.Printf("lock.json 已重建，共 %d 条记录 -> %s\n", len(lock.Servers), cfg.LockPath())
		return nil
	},
}

func init() {
	rootCmd.AddCommand(lockCmd)
}
