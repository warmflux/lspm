package cmd

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var listCmd = &cobra.Command{
	Use:   "list",
	Short: "List installed lsp",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		lock, err := tool.LoadLock(cfg.LockPath())
		if err != nil {
			return err
		}
		if len(lock.Servers) == 0 {
			fmt.Println("还没有安装任何 LSP")
			return nil
		}

		fmt.Printf("%-16s %-10s %-12s %-6s %s\n", "NAME", "VERSION", "SHA256", "状态", "BINARY")
		for _, name := range lock.Names() {
			e, _ := lock.Get(name)
			state := "ok"
			if fi, err := os.Stat(e.BinPath); err != nil || fi.IsDir() || fi.Mode().Perm()&0o111 == 0 {
				state = "失效"
			}
			sha := e.SHA256
			if len(sha) > 12 {
				sha = sha[:12]
			}
			fmt.Printf("%-16s %-10s %-12s %-6s %s\n", e.Name, e.Version, sha, state, e.BinPath)
		}
		return nil
	},
}

func init() {
	rootCmd.AddCommand(listCmd)
}
