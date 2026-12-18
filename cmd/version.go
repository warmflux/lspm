package cmd

import (
	"fmt"

	"github.com/spf13/cobra"
)

var versionCmd = &cobra.Command{
	Use:   "version",
	Short: "Print the version number of lspm",
	Long:  `All software has versions. This is lspm's`,
	Run: func(cmd *cobra.Command, args []string) {
		fmt.Println("lspm v0.1")
	},
}

func init() {
	rootCmd.AddCommand(versionCmd)
}
