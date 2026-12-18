package cmd

import (
	"path/filepath"

	"github.com/spf13/cobra"

	"lspm/config"
	"lspm/model"
)

// loadConfig 把全局 flag 套到默认配置上。
func loadConfig() config.Config {
	cfg := config.Default()
	if storePath != "" {
		cfg.LspStorePath = storePath
		cfg.RegistryPath = filepath.Join(storePath, "registry")
	}
	return cfg
}

// loadRegistry 把 registry 读进 cfg.Registry。
//
// 默认行为：内置 registry（编译期内嵌）打底，再用 <store>/registry/*.json 同名覆盖。
// 如果命令行显式传了 --registry <dir>，则只读那个目录（调试/自定义用）。
func loadRegistry(cmd *cobra.Command, cfg *config.Config) error {
	if cmd.Root().PersistentFlags().Changed("registry") {
		cfg.RegistryPath = registryPath
		return model.ReadLspInfoFromRegistry(cfg.RegistryPath, &cfg.Registry)
	}
	servers, err := model.LoadRegistry(cfg.RegistryPath)
	if err != nil {
		return err
	}
	cfg.Registry = servers
	return nil
}
