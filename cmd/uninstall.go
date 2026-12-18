package cmd

import (
	"bufio"
	"fmt"
	"os"
	"strings"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var uninstallYes bool

var uninstallCmd = &cobra.Command{
	Use:   "uninstall <name>[@version]",
	Short: "Remove an installed lsp",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, version := tool.ParseSpec(args[0])
		cfg := loadConfig()

		// 不写版本就删当前生效的那一版
		if version == "" {
			lock, err := tool.LoadLock(cfg.LockPath())
			if err != nil {
				return err
			}
			e, ok := lock.Get(name)
			if !ok {
				return fmt.Errorf("%s 没有安装", name)
			}
			version = e.Version
		}

		if !uninstallYes {
			if !isTerminal(os.Stdin) {
				return fmt.Errorf("非交互环境，请加 --yes 确认删除 %s@%s", name, version)
			}
			fmt.Printf("确认删除 %s@%s ? [y/N] ", name, version)
			line, _ := bufio.NewReader(os.Stdin).ReadString('\n')
			if ans := strings.ToLower(strings.TrimSpace(line)); ans != "y" && ans != "yes" {
				fmt.Println("已取消")
				return nil
			}
		}

		res, err := tool.Uninstall(cfg, name, version)
		if err != nil {
			return err
		}
		fmt.Printf("已删除 %s@%s（%s）\n", res.Name, res.Version, res.Dir)
		if res.Unlinked {
			fmt.Printf("已从 lock 移除并清理入口 %s\n", cfg.BinDir())
		} else {
			fmt.Println("删的不是当前生效版本，lock 与入口保持不变")
		}
		return nil
	},
}

func isTerminal(f *os.File) bool {
	fi, err := f.Stat()
	if err != nil {
		return false
	}
	return fi.Mode()&os.ModeCharDevice != 0
}

func init() {
	uninstallCmd.Flags().BoolVarP(&uninstallYes, "yes", "y", false, "跳过确认")
	rootCmd.AddCommand(uninstallCmd)
}
