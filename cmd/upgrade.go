package cmd

import (
	"fmt"

	"github.com/spf13/cobra"

	"lspm/model"
	"lspm/tool"
)

var (
	upgradeAll bool
	upgradeDry bool
)

var upgradeCmd = &cobra.Command{
	Use:   "upgrade [name...]",
	Short: "Upgrade installed lsp to the latest version",
	Long:  "查上游最新版本 → 对比 lock → 有新版就复用 install 流程重装",
	RunE: func(cmd *cobra.Command, args []string) error {
		if len(args) == 0 && !upgradeAll {
			return fmt.Errorf("用法: lspm upgrade <name>... 或 lspm upgrade --all")
		}

		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return fmt.Errorf("读取 registry 失败: %w", err)
		}
		lock, err := tool.LoadLock(cfg.LockPath())
		if err != nil {
			return err
		}

		names := args
		if upgradeAll {
			names = lock.Names()
		}
		if len(names) == 0 {
			return fmt.Errorf("还没有安装任何 LSP")
		}

		inst := tool.NewInstaller()
		ctx := cmd.Context()
		for _, name := range names {
			server, ok := model.FindByName(cfg.Registry, name)
			if !ok {
				return fmt.Errorf("registry 里没有 %q", name)
			}
			cur, ok := lock.Get(name)
			if !ok {
				return fmt.Errorf("%s 没有安装，先 lspm install -n %s", name, name)
			}

			latest, err := inst.LatestVersion(ctx, server)
			if err != nil {
				return err
			}
			if tool.SameVersion(cur.Version, latest) {
				fmt.Printf("%s 已是最新（%s）\n", name, cur.Version)
				continue
			}
			if upgradeDry {
				fmt.Printf("%s: %s -> %s\n", name, cur.Version, latest)
				continue
			}

			entry, err := inst.Install(ctx, server, latest, cfg.Platform(), cfg)
			if err != nil {
				return err
			}
			fmt.Printf("%s: %s -> %s\n", name, cur.Version, entry.Version)
			fmt.Printf("  旧版本目录 %s 仍在磁盘上；不需要的话 lspm gc\n", cur.Dir)
		}
		return nil
	},
}

func init() {
	upgradeCmd.Flags().BoolVar(&upgradeAll, "all", false, "升级所有已安装的 LSP")
	upgradeCmd.Flags().BoolVar(&upgradeDry, "dry-run", false, "只检查不安装")
	rootCmd.AddCommand(upgradeCmd)
}
