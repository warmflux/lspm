package tool

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"lspm/model"
)

const (
	defaultRetries   = 3
	defaultRetryBase = time.Second
	partSuffix       = ".part"
)

// Downloader 是下载器的可调参数版本。零值不是好选择，用 NewDownloader 或直接调 Download。
type Downloader struct {
	Client    *http.Client
	Retries   int
	RetryBase time.Duration
	NoResume  bool // true 时不续传，残片直接丢

	Progress    bool      // 是否画进度条
	ProgressOut io.Writer // 进度条输出目标；nil 表示 os.Stderr
}

func NewDownloader() *Downloader {
	return &Downloader{
		Client:    defaultDownloadClient(),
		Retries:   defaultRetries,
		RetryBase: defaultRetryBase,
		Progress:  isTerminalWriter(os.Stderr), // 只在终端里画，管道/CI 下保持安静
	}
}

// defaultDownloadClient 不设 Client.Timeout——那是对整个请求的硬超时，
// 117MB 的包下到一半就被它掐了。超时应该落在「连不上」和「不回响应头」上。
func defaultDownloadClient() *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			Proxy: http.ProxyFromEnvironment,
			DialContext: (&net.Dialer{
				Timeout:   15 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
			TLSHandshakeTimeout:   15 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
		},
	}
}

// Download 把 url 下到 dst，边下边算 sha256，校验通过才原子落盘。
//
// 返回实际算出的 sha256（小写 hex）。expectSHA 为空时跳过比对，
// 只把算出来的哈希交回去，由调用方决定是否记录。
func Download(ctx context.Context, url, dst, expectSHA string) (string, error) {
	return NewDownloader().Download(ctx, url, dst, expectSHA)
}

func (d *Downloader) Download(ctx context.Context, url, dst, expectSHA string) (string, error) {
	if url == "" {
		return "", errors.New("下载地址为空")
	}
	if dst == "" {
		return "", errors.New("目标路径为空")
	}
	expect := model.NormalizeHash(expectSHA)

	// 缓存命中：目标文件已在且哈希对得上，连网都不用上
	if expect != "" {
		if actual, err := model.FileSHA256(dst); err == nil && actual == expect {
			return actual, nil
		}
	}

	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return "", fmt.Errorf("创建目录失败: %w", err)
	}

	partPath := dst + partSuffix
	retries := d.Retries
	if retries <= 0 {
		retries = defaultRetries
	}
	base := d.RetryBase
	if base <= 0 {
		base = defaultRetryBase
	}

	var lastErr error
	for attempt := 1; attempt <= retries; attempt++ {
		actual, retryable, err := d.downloadOnce(ctx, url, partPath, expect)
		if err == nil {
			if err := os.Rename(partPath, dst); err != nil {
				return "", fmt.Errorf("落盘失败: %w", err)
			}
			return actual, nil
		}
		lastErr = err
		if !retryable {
			_ = os.Remove(partPath)
			break
		}
		if attempt == retries {
			break
		}
		wait := base << (attempt - 1)
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(wait):
		}
	}
	return "", lastErr
}

// downloadOnce 是一次尝试。retryable 表示「换个时机再试可能就好了」，
// 只有它返回 false 时外层才会放弃重试。
func (d *Downloader) downloadOnce(ctx context.Context, url, partPath, expect string) (sha string, retryable bool, err error) {
	offset, hasher, err := resumeState(partPath, d.NoResume)
	if err != nil {
		return "", false, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return "", false, err
	}
	req.Header.Set("User-Agent", userAgent)
	if offset > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}

	client := d.Client
	if client == nil {
		client = defaultDownloadClient()
	}
	resp, err := client.Do(req)
	if err != nil {
		// 网络层错误：残片留着，下次接着续
		return "", true, fmt.Errorf("下载失败: %w", err)
	}
	defer resp.Body.Close()

	switch {
	case resp.StatusCode == http.StatusRequestedRangeNotSatisfiable:
		// 残片比远端文件还大，说明它已经废了，删掉重来
		_ = os.Remove(partPath)
		return "", true, errors.New("断点位置无效，已丢弃残片重试")
	case resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500:
		return "", true, fmt.Errorf("下载失败: 服务器返回 %d", resp.StatusCode)
	case resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent:
		return "", false, fmt.Errorf("下载失败: 服务器返回 %d", resp.StatusCode)
	}

	// 服务端不认 Range，只能从头下：把已有内容清掉，哈希也要重置
	if offset > 0 && resp.StatusCode == http.StatusOK {
		offset = 0
		hasher.Reset()
		if err := os.Truncate(partPath, 0); err != nil {
			return "", false, err
		}
	}

	flags := os.O_CREATE | os.O_WRONLY
	if offset == 0 {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(partPath, flags, 0o644)
	if err != nil {
		return "", false, fmt.Errorf("打开临时文件失败: %w", err)
	}
	defer f.Close()
	if offset > 0 {
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return "", false, err
		}
	}

	// TeeReader：边写盘边喂哈希，不把整个包读进内存
	dstWriter := io.Writer(f)
	var prog *progress
	if d.Progress {
		out := d.ProgressOut
		if out == nil {
			out = os.Stderr
		}
		prog = newProgress(out, offset, contentTotal(resp))
		dstWriter = io.MultiWriter(f, prog)
	}
	written, err := io.Copy(dstWriter, io.TeeReader(resp.Body, hasher))
	if err != nil {
		// 传到一半断了：保留 .part，下次 Range 续传
		if prog != nil {
			prog.Abort()
		}
		return "", true, fmt.Errorf("传输中断（已收 %d 字节）: %w", offset+written, err)
	}
	// 服务端声明了长度却没收够，不能当成成功
	if resp.ContentLength >= 0 && written != resp.ContentLength {
		if prog != nil {
			prog.Abort()
		}
		return "", true, fmt.Errorf("下载不完整: 期望 %d 字节，实际 %d 字节", resp.ContentLength, written)
	}
	if prog != nil {
		prog.Finish()
	}
	if err := f.Sync(); err != nil {
		return "", true, err
	}

	actual := hex.EncodeToString(hasher.Sum(nil))
	if expect != "" && actual != expect {
		// 哈希对不上说明内容已经脏了，残片没有续传价值，删掉
		_ = os.Remove(partPath)
		return "", true, fmt.Errorf("哈希不匹配\n  期望 %s\n  实际 %s", expect, actual)
	}
	return actual, false, nil
}

// resumeState 决定从哪个偏移继续，并把已存在的前缀先喂进哈希。
func resumeState(partPath string, noResume bool) (int64, hash.Hash, error) {
	hasher := sha256.New()
	if noResume {
		_ = os.Remove(partPath)
		return 0, hasher, nil
	}
	f, err := os.Open(partPath)
	if err != nil {
		return 0, hasher, nil // 没有残片，从头开始
	}
	defer f.Close()

	n, err := io.Copy(hasher, f)
	if err != nil {
		return 0, hasher, fmt.Errorf("读取残片失败: %w", err)
	}
	return n, hasher, nil
}

// contentTotal 推断本次下载的总字节数：206 从 Content-Range 里取总长，200 用 Content-Length。
// 拿不到返回 -1，进度条就只显示已下载量。
func contentTotal(resp *http.Response) int64 {
	if resp.StatusCode == http.StatusPartialContent {
		if cr := resp.Header.Get("Content-Range"); cr != "" {
			if i := strings.LastIndex(cr, "/"); i >= 0 {
				if n, err := strconv.ParseInt(strings.TrimSpace(cr[i+1:]), 10, 64); err == nil {
					return n
				}
			}
		}
	}
	return resp.ContentLength
}
