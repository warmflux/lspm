package cmd

import (
	"fmt"
	"time"

	"github.com/spf13/cobra"

	"lspm/tool"
)

var doctorTimeout time.Duration

var doctorCmd = &cobra.Command{
	Use:   "doctor [name...]",
	Short: "Check that installed lsp can start and answer initialize",
	Long:  "逐个启动已安装的 LSP，发 initialize 并等待响应（默认 5 秒超时），判定是否真的可用",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return err
		}
		lock, err := tool.LoadLock(cfg.LockPath())
		if err != nil {
			return err
		}
		if len(lock.Servers) == 0 {
			fmt.Println("还没有安装任何 LSP")
			return nil
		}

		reports := tool.Doctor(cmd.Context(), lock, cfg.Registry, args, doctorTimeout)

		fmt.Printf("%-16s %-10s %-5s %-5s %-22s %s\n", "NAME", "VERSION", "BIN", "LSP", "SERVER", "TIME")
		failed := 0
		for _, r := range reports {
			bin, lsp := "ok", "ok"
			if !r.BinaryOK {
				bin = "FAIL"
			}
			if !r.Handshake {
				lsp = "FAIL"
			}
			server := "-"
			if r.ServerName != "" {
				server = r.ServerName + " " + r.ServerVersion
			}
			server = truncateDisplay(server, 28)
			fmt.Printf("%-16s %-10s %-5s %-5s %-22s %s\n",
				r.Name, r.Version, bin, lsp, server, r.Latency.Truncate(time.Millisecond))
			if r.Err != nil {
				fmt.Printf("    %v\n", r.Err)
			}
			if !r.OK() {
				failed++
			}
		}
		if failed > 0 {
			return fmt.Errorf("%d 个 LSP 未通过健康检查", failed)
		}
		return nil
	},
}

func init() {
	doctorCmd.Flags().DurationVar(&doctorTimeout, "timeout", tool.DefaultDoctorTimeout, "等待 initialize 响应的超时时间")
	rootCmd.AddCommand(doctorCmd)
}

// truncateDisplay 截断过长的显示字段，避免个别 server 的版本号撑爆表格。
func truncateDisplay(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max-3]) + "..."
}
