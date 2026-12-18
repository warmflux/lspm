package cmd

import (
	"encoding/json/jsontext"
	"encoding/json/v2"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/spf13/cobra"

	"lspm/model"
)

var registryCmd = &cobra.Command{
	Use:   "registry",
	Short: "Inspect the registry (builtin + user overrides)",
}

var registryListCmd = &cobra.Command{
	Use:   "list",
	Short: "List all lsp in the registry",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return err
		}
		fmt.Printf("%-16s %-16s %-8s %s\n", "NAME", "METHOD", "SOURCE", "PLATFORMS")
		for _, s := range cfg.Registry {
			platforms := make([]string, 0, len(s.Platforms))
			for k := range s.Platforms {
				platforms = append(platforms, k)
			}
			sort.Strings(platforms)
			p := "-"
			if len(platforms) > 0 {
				p = strings.Join(platforms, ",")
			}
			fmt.Printf("%-16s %-16s %-8s %s\n", s.Name, s.Method, sourceLabel(s.Source), p)
		}
		fmt.Printf("\n用户 registry 目录: %s（放 <name>.json 可覆盖同名内置条目）\n", cfg.RegistryPath)
		return nil
	},
}

var registryShowCmd = &cobra.Command{
	Use:   "show <name>",
	Short: "Show the full metadata of one lsp",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg := loadConfig()
		if err := loadRegistry(cmd, &cfg); err != nil {
			return err
		}
		s, ok := model.FindByName(cfg.Registry, args[0])
		if !ok {
			return fmt.Errorf("registry 里没有 %q", args[0])
		}
		fmt.Printf("# 来源: %s\n", sourceLabel(s.Source))
		enc := jsontext.NewEncoder(os.Stdout, jsontext.WithIndent("  "))
		if err := json.MarshalEncode(enc, s); err != nil {
			return err
		}
		fmt.Println()
		return nil
	},
}

func sourceLabel(source string) string {
	switch source {
	case model.SourceBuiltin:
		return "内置"
	case model.SourceUser:
		return "用户"
	case model.SourceOverride:
		return "覆盖"
	default:
		return source
	}
}

func init() {
	registryCmd.AddCommand(registryListCmd, registryShowCmd)
	rootCmd.AddCommand(registryCmd)
}
