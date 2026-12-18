package cmd

import (
	"fmt"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var gcCache bool

var gcCmd = &cobra.Command{
	Use:   "gc",
	Short: "Remove version dirs not referenced by lock.json",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		res, err := tool.GC(cfg, gcCache)
		if err != nil {
			return err
		}
		if len(res.RemovedDirs) == 0 && len(res.RemovedCache) == 0 {
			fmt.Println("没有可清理的内容")
			return nil
		}
		for _, p := range res.RemovedDirs {
			fmt.Printf("删除目录 %s\n", p)
		}
		for _, p := range res.RemovedCache {
			fmt.Printf("删除缓存 %s\n", p)
		}
		fmt.Printf("共释放 %s\n", humanSize(res.FreedBytes))
		return nil
	},
}

func humanSize(n int64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	div, exp := int64(unit), 0
	for m := n / unit; m >= unit; m /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %ciB", float64(n)/float64(div), "KMGTPE"[exp])
}

func init() {
	gcCmd.Flags().BoolVar(&gcCache, "cache", false, "同时清空下载缓存 cache/")
	rootCmd.AddCommand(gcCmd)
}
