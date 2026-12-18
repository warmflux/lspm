package tool

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"lspm/model"
)

// runCommandInstall 在 tmpDir 里执行安装命令，返回产物二进制的绝对路径。
//
// 三种包管理器的「装到指定目录」方式各不相同，必须分别处理：
//
//	go-install  GOBIN=<tmpDir>          → 产物在 <tmpDir>/<name>
//	npm         --prefix <tmpDir>       → 产物在 <tmpDir>/bin/<name>
//	cargo       --root <tmpDir>         → 产物在 <tmpDir>/bin/<name>
//
// 统一收进 tmpDir 之后，后面的 chmod / 写 meta / 原子改名 / 写 lock 就和下载类完全共用。
func runCommandInstall(ctx context.Context, plan *model.Resolved, tmpDir string) (string, error) {
	if len(plan.Command) == 0 {
		return "", fmt.Errorf("没有可执行的安装命令")
	}

	args := append([]string{}, plan.Command...)
	env := os.Environ()
	switch plan.Method {
	case model.MethodGoInstall:
		env = append(env, "GOBIN="+tmpDir)
	case model.MethodNPM:
		args = append(args, "--prefix", tmpDir)
	case model.MethodCargo:
		args = append(args, "--root", tmpDir)
	}

	cmd := exec.CommandContext(ctx, args[0], args[1:]...)
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("执行 %s 失败: %w\n%s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}

	base := commandBinaryName(plan)
	candidates := []string{
		filepath.Join(tmpDir, base),
		filepath.Join(tmpDir, "bin", base),
	}
	if plan.BinaryPath != "" {
		candidates = append(candidates, filepath.Join(tmpDir, filepath.FromSlash(plan.BinaryPath)))
	}
	for _, c := range candidates {
		if fi, err := os.Stat(c); err == nil && !fi.IsDir() {
			return c, nil
		}
	}
	return "", fmt.Errorf("命令执行成功，但没在 %s 下找到产物 %q（registry 的 binaryPath 可能写错了）", tmpDir, base)
}

// commandBinaryName 取期望的二进制名：优先 binaryPath，否则取包名最后一段。
func commandBinaryName(plan *model.Resolved) string {
	if plan.BinaryPath != "" {
		return filepath.Base(filepath.FromSlash(plan.BinaryPath))
	}
	pkg := plan.Server.Package
	if i := strings.LastIndex(pkg, "/"); i >= 0 {
		pkg = pkg[i+1:]
	}
	return pkg
}
