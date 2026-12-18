package cmd

import (
	"os"

	"github.com/spf13/cobra"
)

var (
	registryPath string
	storePath    string
)

var rootCmd = &cobra.Command{
	Use:   "lspm",
	Short: "lpsm is a very small and simple lsp manage tool",
	Long:  `lspm is a tool to install, check, update, manage lsp in your local machine`,
	// 运行期错误不该甩一屏 flag 列表，cobra 自己会打印 "Error: ..."
	SilenceUsage: true,
	Run: func(cmd *cobra.Command, args []string) {
		_ = cmd.Help()
	},
}

func Execute() {
	if err := rootCmd.Execute(); err != nil {
		os.Exit(1)
	}
}

func init() {
	rootCmd.PersistentFlags().StringVar(&registryPath, "registry", "", "只读指定 registry 目录（调试用；默认内置 + <store>/registry 覆盖）")
	rootCmd.PersistentFlags().StringVar(&storePath, "store", "", "安装根目录（默认 ~/.lspm）")
}
