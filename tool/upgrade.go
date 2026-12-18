package tool

import (
	"context"
	"encoding/json/v2"
	"fmt"
	"os/exec"
	"strings"

	"lspm/model"
)

// LatestVersion 查询某个 LSP 的最新版本。不同安装方式查法不同：
//
//	github-release  GitHub releases/latest 的 tag_name
//	go-install      go list -m -json <pkg>@latest
//	npm             npm view <pkg> version
//	cargo           cargo search <pkg> --limit 1
func (ins *Installer) LatestVersion(ctx context.Context, server *model.Server) (string, error) {
	switch server.Method {
	case model.MethodGithubRelease:
		rel, err := ins.Client.FetchRelease(ctx, server.Repo, "")
		if err != nil {
			return "", fmt.Errorf("%s: 查询上游失败: %w", server.Name, err)
		}
		return rel.Tag, nil
	case model.MethodGoInstall:
		return goLatest(ctx, server)
	case model.MethodNPM:
		return npmLatest(ctx, server)
	case model.MethodCargo:
		return cargoLatest(ctx, server)
	default:
		return "", fmt.Errorf("%s: 暂不支持查询 %s 的最新版本", server.Name, server.Method)
	}
}

// SameVersion 比较两个版本号，忽略 v 前缀差异（v1.2.3 与 1.2.3 视为同一版本）。
func SameVersion(a, b string) bool {
	return strings.TrimPrefix(a, "v") == strings.TrimPrefix(b, "v")
}

func goLatest(ctx context.Context, server *model.Server) (string, error) {
	out, err := runCapture(ctx, "go", "list", "-m", "-json", server.Package+"@latest")
	if err != nil {
		return "", fmt.Errorf("%s: go list 查询最新版本失败: %w", server.Name, err)
	}
	var info struct {
		Version string `json:"Version"`
	}
	if err := json.Unmarshal([]byte(out), &info); err != nil {
		return "", fmt.Errorf("%s: 解析 go list 输出失败: %w", server.Name, err)
	}
	if info.Version == "" {
		return "", fmt.Errorf("%s: go list 没返回版本号", server.Name)
	}
	return info.Version, nil
}

func npmLatest(ctx context.Context, server *model.Server) (string, error) {
	out, err := runCapture(ctx, "npm", "view", server.Package, "version")
	if err != nil {
		return "", fmt.Errorf("%s: npm view 查询最新版本失败: %w", server.Name, err)
	}
	// 某些包会输出多行（历史版本），取最后一行非空
	lines := strings.Fields(strings.TrimSpace(out))
	if len(lines) == 0 {
		return "", fmt.Errorf("%s: npm view 没返回版本号", server.Name)
	}
	return lines[len(lines)-1], nil
}

func cargoLatest(ctx context.Context, server *model.Server) (string, error) {
	out, err := runCapture(ctx, "cargo", "search", server.Package, "--limit", "1")
	if err != nil {
		return "", fmt.Errorf("%s: cargo search 查询最新版本失败: %w", server.Name, err)
	}
	// 输出形如：rust-analyzer = "0.3.2000"    # ...
	for _, line := range strings.Split(out, "\n") {
		name, rest, ok := strings.Cut(line, "=")
		if !ok || strings.TrimSpace(name) != server.Package {
			continue
		}
		rest = strings.TrimSpace(rest)
		if !strings.HasPrefix(rest, `"`) {
			continue
		}
		if end := strings.Index(rest[1:], `"`); end >= 0 {
			return rest[1 : 1+end], nil
		}
	}
	return "", fmt.Errorf("%s: cargo search 没解析出版本号", server.Name)
}

// runCapture 执行外部命令并返回 stdout；失败时把 stderr 一起带进错误。
func runCapture(ctx context.Context, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	var stdout, stderr strings.Builder
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg != "" {
			return "", fmt.Errorf("%w: %s", err, msg)
		}
		return "", err
	}
	return stdout.String(), nil
}
