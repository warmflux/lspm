package tool

import (
	"bufio"
	"context"
	"encoding/json/v2"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"lspm/model"
)

// DefaultDoctorTimeout 是单次健康检查等待 initialize 响应的上限。
const DefaultDoctorTimeout = 5 * time.Second

// DoctorReport 是一个 LSP 的健康检查结果。
type DoctorReport struct {
	Name          string
	Version       string
	BinaryPath    string
	BinaryOK      bool // 二进制存在且可执行
	Handshake     bool // initialize 收到了合法响应
	ServerName    string
	ServerVersion string
	Capabilities  int
	Latency       time.Duration
	Err           error
}

// OK 二进制可用且握手成功才算通过。
func (r DoctorReport) OK() bool {
	return r.BinaryOK && r.Handshake
}

// Doctor 对指定名字（为空则检查 lock 里全部）做健康检查。
// registry 用来取每个 LSP 的 defaultArgs（有些 server 必须带参数才能启动，比如 --stdio）。
func Doctor(ctx context.Context, lock *Lock, registry []model.Server, names []string, timeout time.Duration) []DoctorReport {
	if len(names) == 0 {
		names = lock.Names()
	}
	reports := make([]DoctorReport, 0, len(names))
	for _, name := range names {
		entry, ok := lock.Get(name)
		if !ok {
			reports = append(reports, DoctorReport{Name: name, Err: fmt.Errorf("没有安装")})
			continue
		}
		var args []string
		if s, ok := model.FindByName(registry, name); ok {
			args = s.DefaultArgs
		}
		reports = append(reports, DoctorEntry(ctx, entry, args, timeout))
	}
	return reports
}

// DoctorEntry 检查一条 lock 记录：先看二进制，再真启动进程发 initialize。
func DoctorEntry(ctx context.Context, entry LockEntry, args []string, timeout time.Duration) DoctorReport {
	rep := DoctorReport{Name: entry.Name, Version: entry.Version, BinaryPath: entry.BinPath}

	fi, err := os.Stat(entry.BinPath)
	if err != nil || fi.IsDir() || fi.Mode().Perm()&0o111 == 0 {
		rep.Err = fmt.Errorf("二进制不存在或不可执行: %s", entry.BinPath)
		return rep
	}
	rep.BinaryOK = true

	if timeout <= 0 {
		timeout = DefaultDoctorTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	start := time.Now()
	name, version, caps, err := handshake(ctx, entry.BinPath, args)
	rep.Latency = time.Since(start)
	if err != nil {
		rep.Err = err
		return rep
	}
	rep.Handshake = true
	rep.ServerName = name
	rep.ServerVersion = version
	rep.Capabilities = caps
	return rep
}

// handshake 启动进程、发 initialize、读回响应，然后杀掉进程。
func handshake(ctx context.Context, bin string, args []string) (serverName, serverVersion string, caps int, err error) {
	cmd := exec.CommandContext(ctx, bin, args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return "", "", 0, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return "", "", 0, err
	}
	cmd.Stderr = io.Discard
	// 被 kill 后如果还有孙进程占着 stdout 管道，Wait 可能一直等；
	// WaitDelay 兜底：进程退出后最多再等这么久就强行收尾
	cmd.WaitDelay = 300 * time.Millisecond

	if err := cmd.Start(); err != nil {
		return "", "", 0, fmt.Errorf("启动失败: %w", err)
	}
	defer func() {
		_ = stdin.Close()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	}()

	req, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "initialize",
		"params": map[string]any{
			"processId":    os.Getpid(),
			"rootUri":      nil,
			"capabilities": map[string]any{},
		},
	})
	if err != nil {
		return "", "", 0, err
	}
	if _, err := fmt.Fprintf(stdin, "Content-Length: %d\r\n\r\n%s", len(req), req); err != nil {
		return "", "", 0, fmt.Errorf("写入 initialize 失败: %w", err)
	}

	// 读响应放在 goroutine 里，这样超时能及时返回
	r := bufio.NewReader(stdout)
	type readResult struct {
		data []byte
		err  error
	}
	ch := make(chan readResult, 1)
	go func() {
		for {
			raw, err := readLSPMessage(r)
			if err != nil {
				ch <- readResult{err: err}
				return
			}
			// 跳过通知等非响应消息（没有 id 或 id 不是 1 的）
			var probe struct {
				ID *int `json:"id"`
			}
			if json.Unmarshal(raw, &probe) == nil && probe.ID != nil && *probe.ID == 1 {
				ch <- readResult{data: raw}
				return
			}
		}
	}()

	select {
	case <-ctx.Done():
		return "", "", 0, fmt.Errorf("等待 initialize 响应超时（%s）", timeoutLabel(ctx))
	case res := <-ch:
		if res.err != nil {
			if ctx.Err() != nil {
				return "", "", 0, fmt.Errorf("等待 initialize 响应超时")
			}
			return "", "", 0, fmt.Errorf("读取响应失败: %w", res.err)
		}
		var resp struct {
			Result *struct {
				Capabilities map[string]any `json:"capabilities"`
				ServerInfo   *struct {
					Name    string `json:"name"`
					Version string `json:"version"`
				} `json:"serverInfo"`
			} `json:"result"`
			Error *struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal(res.data, &resp); err != nil {
			return "", "", 0, fmt.Errorf("解析响应失败: %w", err)
		}
		if resp.Error != nil {
			return "", "", 0, fmt.Errorf("服务端返回错误: %s", resp.Error.Message)
		}
		if resp.Result == nil {
			return "", "", 0, fmt.Errorf("响应里没有 result")
		}
		if resp.Result.ServerInfo != nil {
			serverName = resp.Result.ServerInfo.Name
			serverVersion = cleanServerVersion(resp.Result.ServerInfo.Version)
		}
		return serverName, serverVersion, len(resp.Result.Capabilities), nil
	}
}

// cleanServerVersion 有些 server（比如 gopls）把完整 build info JSON 塞进
// serverInfo.version，能解析出 Version 字段就取出来，省得一坨 JSON 撑爆表格。
func cleanServerVersion(v string) string {
	v = strings.TrimSpace(v)
	if !strings.HasPrefix(v, "{") {
		return v
	}
	var info struct {
		Version string `json:"Version"`
	}
	if json.Unmarshal([]byte(v), &info) == nil && info.Version != "" {
		return info.Version
	}
	return v
}

// readLSPMessage 读一条 LSP 消息：解析 Content-Length 头，再按长度读 body。
func readLSPMessage(r *bufio.Reader) ([]byte, error) {
	length := -1
	for {
		line, err := r.ReadString('\n')
		if err != nil {
			return nil, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			break
		}
		if k, v, ok := strings.Cut(line, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "Content-Length") {
			n, err := strconv.Atoi(strings.TrimSpace(v))
			if err != nil {
				return nil, fmt.Errorf("Content-Length 非法: %q", v)
			}
			length = n
		}
	}
	if length < 0 {
		return nil, fmt.Errorf("响应缺少 Content-Length 头")
	}
	buf := make([]byte, length)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

// timeoutLabel 从 ctx 的 deadline 反推配置的超时时长，只用于报错文案。
func timeoutLabel(ctx context.Context) string {
	if dl, ok := ctx.Deadline(); ok {
		if d := time.Until(dl); d > 0 {
			return d.Truncate(time.Millisecond).String()
		}
	}
	return "超时"
}
