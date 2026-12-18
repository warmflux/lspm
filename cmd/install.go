package cmd

import (
	"fmt"
	"path/filepath"

	"github.com/spf13/cobra"

	"lspm/model"
	"lspm/tool"
)

var (
	lspNV  []string
	dryRun bool
)

var installCmd = &cobra.Command{
	Use:   "install",
	Short: "Install the lsp",
	Long:  "Install the lsp by name, format: lspName[@version]; 不写版本就装上游最新正式版",
	RunE: func(cmd *cobra.Command, args []string) error {
		if len(lspNV) == 0 {
			return fmt.Errorf("用法: lspm install -n clangd@23.1.0 [gopls@v0.20.0 ...]")
		}

		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return fmt.Errorf("读取 registry 失败: %w", err)
		}

		inst := tool.NewInstaller()
		ctx := cmd.Context()

		for _, spec := range lspNV {
			name, version := tool.ParseSpec(spec)
			if name == "" {
				return fmt.Errorf("安装项 %q 缺少 LSP 名称", spec)
			}
			server, ok := model.FindByName(cfg.Registry, name)
			if !ok {
				return fmt.Errorf("registry 里没有 %q", name)
			}

			if dryRun {
				plan, err := inst.Plan(ctx, server, version, cfg.Platform())
				if err != nil {
					return err
				}
				fmt.Println(plan.Describe())
				continue
			}

			entry, err := inst.Install(ctx, server, version, cfg.Platform(), cfg)
			if err != nil {
				return err
			}
			fmt.Printf("已安装 %s@%s\n  二进制: %s\n  入口:   %s\n",
				entry.Name, entry.Version, entry.BinPath, filepath.Join(cfg.BinDir(), tool.LinkName(entry)))
		}
		return nil
	},
}

func init() {
	installCmd.Flags().StringArrayVarP(&lspNV, "name", "n", []string{}, "lsp 名称与版本，格式 name@version")
	installCmd.Flags().BoolVar(&dryRun, "dry-run", false, "只打印解析结果，不下载")
	_ = installCmd.MarkFlagRequired("name")

	rootCmd.AddCommand(installCmd)
}
