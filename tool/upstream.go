package tool

import (
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"lspm/model"
)

const (
	// DefaultAPIBase 留成变量是为了测试能换成 httptest 的地址。
	DefaultAPIBase = "https://api.github.com"
	apiVersion     = "2022-11-28"
	userAgent      = "lspm/0.1"
)

// ErrNotFound 表示上游没有这个 repo 或 tag，调用方可以据此回退。
var ErrNotFound = errors.New("GitHub 上没找到")

// ErrRateLimited 表示 api.github.com 的匿名配额用完了（403/429 且 X-RateLimit-Remaining: 0）。
var ErrRateLimited = errors.New("GitHub API 限额用完")

// GithubClient 是最小可用的 GitHub Releases 客户端。
type GithubClient struct {
	BaseURL string
	HTTP    *http.Client
	Token   string
}

// NewGithubClient 从环境变量取 token。没有 token 也能用，只是限额 60 次/小时。
func NewGithubClient() *GithubClient {
	return &GithubClient{
		BaseURL: DefaultAPIBase,
		HTTP:    &http.Client{Timeout: 30 * time.Second},
		Token:   firstEnv("GITHUB_TOKEN", "GH_TOKEN"),
	}
}

// FetchRelease 取 release 元数据。tag 为空取最新正式版。
func (c *GithubClient) FetchRelease(ctx context.Context, repo, tag string) (*model.Release, error) {
	if repo == "" {
		return nil, errors.New("repo 不能为空，格式 owner/repo")
	}
	if tag == "" {
		return c.getRelease(ctx, fmt.Sprintf("/repos/%s/releases/latest", repo))
	}

	rel, err := c.getRelease(ctx, fmt.Sprintf("/repos/%s/releases/tags/%s", repo, tag))
	if err == nil {
		return rel, nil
	}
	// tag 的 v 前缀常常不一致：用户写 23.1.0，上游是 v23.1.0。
	// 只有「没找到」才值得换写法重试，网络错误重试没有意义。
	if !errors.Is(err, ErrNotFound) {
		return nil, err
	}
	alt := altTag(tag)
	if alt == "" || alt == tag {
		return nil, err
	}
	return c.getRelease(ctx, fmt.Sprintf("/repos/%s/releases/tags/%s", repo, alt))
}

func (c *GithubClient) getRelease(ctx context.Context, path string) (*model.Release, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.BaseURL+path, nil)
	if err != nil {
		return nil, err
	}
	// 这三个头缺一个都可能被拒：Accept 决定响应格式，Version 决定字段集合
	// （digest 就是新版才有的），User-Agent 是 GitHub 强制要求的。
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", apiVersion)
	req.Header.Set("User-Agent", userAgent)
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}

	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, fmt.Errorf("请求 GitHub 失败: %w", err)
	}
	defer resp.Body.Close()

	switch {
	case resp.StatusCode == http.StatusNotFound:
		return nil, fmt.Errorf("%s: %w", path, ErrNotFound)
	case resp.StatusCode == http.StatusForbidden, resp.StatusCode == http.StatusTooManyRequests:
		return nil, rateLimitError(resp)
	case resp.StatusCode != http.StatusOK:
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return nil, fmt.Errorf("GitHub 返回 %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, fmt.Errorf("读取响应失败: %w", err)
	}

	var rel model.Release
	if err := json.Unmarshal(body, &rel); err != nil {
		return nil, fmt.Errorf("解析 release JSON 失败: %w", err)
	}
	return &rel, nil
}

// rateLimitError 把 403/429 翻译成人话，省得每次都要去翻文档。
func rateLimitError(resp *http.Response) error {
	if resp.Header.Get("X-RateLimit-Remaining") != "0" {
		return fmt.Errorf("GitHub 拒绝请求（%d），可能是 token 无效或权限不足", resp.StatusCode)
	}
	msg := "限额用完了"
	if reset, err := strconv.ParseInt(resp.Header.Get("X-RateLimit-Reset"), 10, 64); err == nil {
		wait := time.Until(time.Unix(reset, 0)).Truncate(time.Second)
		msg = fmt.Sprintf("限额用完了，%s 后恢复", wait)
	}
	return fmt.Errorf("%w：%s（设置 GITHUB_TOKEN 可把 60 次/时提到 5000）", ErrRateLimited, msg)
}

// latestTagViaWeb 通过 github.com 的 /releases/latest 302 跳转拿最新 tag。
// 走的是网页域名，不消耗 api.github.com 的 60 次/小时配额。
func latestTagViaWeb(ctx context.Context, repo string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, "https://github.com/"+repo+"/releases/latest", nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", userAgent)
	client := &http.Client{
		Timeout: 15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse // 只要 Location，不跟过去
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	tag := ParseTagFromLocation(resp.Header.Get("Location"))
	if tag == "" {
		return "", fmt.Errorf("跳转里没有 tag（HTTP %d）", resp.StatusCode)
	}
	return tag, nil
}

// ParseTagFromLocation 从 https://github.com/o/r/releases/tag/<tag> 里抠出 tag。
func ParseTagFromLocation(loc string) string {
	i := strings.LastIndex(loc, "/tag/")
	if i < 0 {
		return ""
	}
	tag := loc[i+len("/tag/"):]
	if j := strings.IndexAny(tag, "?#"); j >= 0 {
		tag = tag[:j]
	}
	return tag
}

// altTag 在 v 前缀上加或去掉，换一种写法再试。
func altTag(tag string) string {
	if strings.HasPrefix(tag, "v") {
		return strings.TrimPrefix(tag, "v")
	}
	return "v" + tag
}

func firstEnv(keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			return v
		}
	}
	return ""
}
