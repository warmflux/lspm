package tool

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"lspm/config"
	"lspm/model"
)

func ParseSpec(spec string) (name, version string) {
	name, version, _ = strings.Cut(strings.TrimSpace(spec), "@")
	return name, version
}

// Installer 串起安装链路：查上游 → 下载校验（或执行安装命令）→ 落位 → 写 lock → 重建链接。
type Installer struct {
	Client     *GithubClient
	Downloader *Downloader
}

func NewInstaller() *Installer {
	return &Installer{
		Client:     NewGithubClient(),
		Downloader: NewDownloader(),
	}
}

// Plan 解析出安装计划。github-release 且 version 为空时，自动取上游最新版本。
func (ins *Installer) Plan(ctx context.Context, server *model.Server, version string, platform model.Platform) (*model.Resolved, error) {
	if server.Method == model.MethodGithubRelease {
		rel, err := ins.Client.FetchRelease(ctx, server.Repo, version)
		if err != nil {
			if isAPIDegradable(err) {
				return ins.planWithoutAPI(ctx, server, version, platform)
			}
			return nil, fmt.Errorf("%s: 查询上游失败: %w", server.Name, err)
		}
		if version == "" {
			version = rel.Tag // 没给版本就跟着上游最新正式版走
		}
		return server.ResolveFromRelease(rel, version, platform)
	}
	if version == "" {
		// 命令类没给版本：用各自的方式查最新版（go list / npm view / cargo search）
		latest, err := ins.LatestVersion(ctx, server)
		if err != nil {
			return nil, err
		}
		version = latest
	}
	return server.Resolve(version, platform)
}

// planWithoutAPI 是 API 这条路走不通时的降级路径：
// 用 github.com/releases/latest 的 302 跳转拿 tag（不消耗 API 配额），
// 再按 registry 里的资产模板拼下载地址。代价是拿不到 digest，只能记录本地哈希。
func (ins *Installer) planWithoutAPI(ctx context.Context, server *model.Server, version string, platform model.Platform) (*model.Resolved, error) {
	if version == "" {
		tag, err := latestTagViaWeb(ctx, server.Repo)
		if err != nil {
			return nil, fmt.Errorf("%s: GitHub API 不可用，改用网页跳转取最新版本也失败: %w", server.Name, err)
		}
		version = tag
	}
	fmt.Fprintf(os.Stderr, "警告: GitHub API 不可用（限流或网络问题），%s 降级为按 registry 模板拼下载地址（无 digest 校验）\n", server.Name)
	return server.Resolve(version, platform)
}

// isAPIDegradable 判断上游查询失败是否属于「API 这条路走不通，但网页域名可能还行」：
// 限流（403/429）或网络层错误（连接重置、EOF、超时）。404 这类业务错误不降级。
func isAPIDegradable(err error) bool {
	if errors.Is(err, ErrRateLimited) {
		return true
	}
	var uerr *url.Error
	return errors.As(err, &uerr)
}

// Install 装一个 LSP，返回写进 lock 的那条记录。
//
// 目录约定：
//
//	<store>/cache/<asset>              下载缓存，校验通过才会被复用
//	<store>/servers/<name>@<ver>/...   解压后的完整目录树（或命令安装的产物）
//	<store>/bin/<name>                 指向当前版本二进制的软链
//	<store>/lock.json                  name → 生效版本记录
//
// 注意是「整棵树」而不是只搬二进制：clangd 依赖同级的 lib/ 和 clang-tidy，
// 只把 bin/clangd 拎走它就跑不起来了。
func (ins *Installer) Install(ctx context.Context, server *model.Server, version string, platform model.Platform, cfg config.Config) (LockEntry, error) {
	var zero LockEntry

	// lock 先读：损坏要在下载之前就报出来，而不是装完了才发现写不进去
	lock, err := LoadLock(cfg.LockPath())
	if err != nil {
		return zero, err
	}

	plan, err := ins.Plan(ctx, server, version, platform)
	if err != nil {
		return zero, err
	}
	version = plan.Version

	if err := os.MkdirAll(cfg.ServersDir(), 0o755); err != nil {
		return zero, err
	}

	// 命令类：go install / npm / cargo
	if len(plan.Command) > 0 {
		return ins.installByCommand(ctx, plan, lock, cfg)
	}

	// 下载类
	if plan.URL == "" {
		return zero, fmt.Errorf("%s: 没有可用的下载地址", server.Name)
	}
	if plan.BinaryPath == "" {
		return zero, fmt.Errorf("%s: registry 没有配置 binaryPath", server.Name)
	}
	if err := os.MkdirAll(cfg.CacheDir(), 0o755); err != nil {
		return zero, err
	}

	assetName := fileNameFromURL(plan.URL)
	cachePath := filepath.Join(cfg.CacheDir(), assetName)

	actual, err := ins.Downloader.Download(ctx, plan.URL, cachePath, plan.SHA256)
	if err != nil {
		return zero, fmt.Errorf("%s@%s: %w", server.Name, version, err)
	}
	if plan.SHA256 == "" {
		fmt.Fprintf(os.Stderr, "警告: %s@%s 上游没有 digest，已记录本地哈希 %s\n", server.Name, version, actual)
	}

	// 解压到临时目录，全部就绪后再原子改名，中途失败不留半成品
	tmpDir, err := os.MkdirTemp(cfg.ServersDir(), ".tmp-"+server.Name+"-")
	if err != nil {
		return zero, err
	}
	defer os.RemoveAll(tmpDir)

	if plan.Archive == model.ArchiveNone {
		dst := filepath.Join(tmpDir, filepath.FromSlash(plan.BinaryPath))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return zero, err
		}
		if err := copyFile(cachePath, dst); err != nil {
			return zero, err
		}
	} else if err := Extract(cachePath, tmpDir, plan.Archive); err != nil {
		return zero, fmt.Errorf("%s@%s 解压 %s 失败: %w", server.Name, version, assetName, err)
	}

	binInTmp := filepath.Join(tmpDir, filepath.FromSlash(plan.BinaryPath))
	fi, err := os.Stat(binInTmp)
	if err != nil || fi.IsDir() {
		return zero, fmt.Errorf("%s@%s: 解压后找不到二进制 %q（registry 的 binaryPath 可能写错了）", server.Name, version, plan.BinaryPath)
	}
	if err := os.Chmod(binInTmp, 0o755); err != nil {
		return zero, err
	}
	return ins.finish(plan, lock, cfg, tmpDir, binInTmp, actual)
}

// installByCommand 走 go install / npm / cargo：在临时目录里执行命令，产物就地产出，
// 之后和下载类共用同一套落位与收尾。
func (ins *Installer) installByCommand(ctx context.Context, plan *model.Resolved, lock *Lock, cfg config.Config) (LockEntry, error) {
	var zero LockEntry

	tmpDir, err := os.MkdirTemp(cfg.ServersDir(), ".tmp-"+plan.Server.Name+"-")
	if err != nil {
		return zero, err
	}
	defer os.RemoveAll(tmpDir)

	binInTmp, err := runCommandInstall(ctx, plan, tmpDir)
	if err != nil {
		return zero, fmt.Errorf("%s@%s: %w", plan.Server.Name, plan.Version, err)
	}
	if err := os.Chmod(binInTmp, 0o755); err != nil {
		return zero, err
	}
	// 命令安装没有上游 digest，sha 记空
	return ins.finish(plan, lock, cfg, tmpDir, binInTmp, "")
}

// finish 是两条安装路径共用的收尾：写 meta → 原子落位 → 写 lock → 重建链接。
func (ins *Installer) finish(plan *model.Resolved, lock *Lock, cfg config.Config, tmpDir, binInTmp, sha string) (LockEntry, error) {
	var zero LockEntry

	rel, err := filepath.Rel(tmpDir, binInTmp)
	if err != nil {
		return zero, err
	}
	target := cfg.ServerDir(plan.Server.Name, plan.Version)
	entry := LockEntry{
		Name:        plan.Server.Name,
		Version:     plan.Version,
		Method:      string(plan.Method),
		SHA256:      sha,
		BinPath:     filepath.Join(target, rel),
		Dir:         target,
		InstalledAt: time.Now(),
	}
	// 元数据写进临时目录再一起改名，保证正式目录里永远有它
	if err := writeMeta(tmpDir, entry); err != nil {
		return zero, fmt.Errorf("写安装元数据失败: %w", err)
	}
	if err := os.RemoveAll(target); err != nil {
		return zero, err
	}
	if err := os.Rename(tmpDir, target); err != nil {
		return zero, fmt.Errorf("落位失败: %w", err)
	}

	lock.Set(entry)
	if err := lock.Save(cfg.LockPath()); err != nil {
		return zero, fmt.Errorf("写 lock.json 失败: %w", err)
	}
	if err := RebuildLinks(cfg, lock); err != nil {
		return zero, err
	}
	return entry, nil
}

func fileNameFromURL(raw string) string {
	if u, err := url.Parse(raw); err == nil && u.Path != "" {
		return path.Base(u.Path)
	}
	return path.Base(raw)
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()

	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}
