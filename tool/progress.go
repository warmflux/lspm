package tool

import (
	"fmt"
	"io"
	"os"
	"strings"
	"time"
)

const (
	progressBarWidth = 24
	progressInterval = 100 * time.Millisecond
)

// isTerminalWriter 判断 writer 是不是终端；不是终端就不画进度条，免得污染管道输出。
func isTerminalWriter(w io.Writer) bool {
	f, ok := w.(*os.File)
	if !ok {
		return false
	}
	fi, err := f.Stat()
	if err != nil {
		return false
	}
	return fi.Mode()&os.ModeCharDevice != 0
}

// progress 在 out 上画单行进度条（\r 原地刷新）。是否启用由调用方决定。
type progress struct {
	out       io.Writer
	total     int64 // 总字节；<= 0 表示未知（只显示已下载量）
	current   int64 // 已完成字节，含续传偏移
	start     time.Time
	lastPaint time.Time
	lastLen   int // 上一帧长度，用来补空格清掉残留字符
	done      bool
}

func newProgress(out io.Writer, already, total int64) *progress {
	return &progress{
		out:       out,
		total:     total,
		current:   already,
		start:     time.Now(),
		lastPaint: time.Now(),
	}
}

// Write 让 progress 满足 io.Writer，挂在下载流上即可统计。
func (p *progress) Write(b []byte) (int, error) {
	p.current += int64(len(b))
	if time.Since(p.lastPaint) >= progressInterval {
		p.paint(false)
		p.lastPaint = time.Now()
	}
	return len(b), nil
}

// Finish 画最终一帧并换行。
func (p *progress) Finish() {
	if p.done {
		return
	}
	p.done = true
	p.paint(true)
}

// Abort 失败路径：换行，避免后面的错误信息接在进度条尾巴上。
func (p *progress) Abort() {
	if p.done {
		return
	}
	p.done = true
	fmt.Fprint(p.out, "\n")
}

func (p *progress) paint(final bool) {
	elapsed := time.Since(p.start).Seconds()
	var speed float64
	if elapsed > 0 {
		speed = float64(p.current) / elapsed
	}

	var b strings.Builder
	b.WriteString("\r")
	if p.total > 0 {
		ratio := float64(p.current) / float64(p.total)
		if ratio > 1 {
			ratio = 1
		}
		filled := int(ratio * progressBarWidth)
		fmt.Fprintf(&b, "%3.0f%% [", ratio*100)
		b.WriteString(strings.Repeat("█", filled))
		b.WriteString(strings.Repeat("░", progressBarWidth-filled))
		b.WriteString("] ")
		fmt.Fprintf(&b, "%s / %s", humanBytes(p.current), humanBytes(p.total))
	} else {
		b.WriteString(humanBytes(p.current))
	}
	fmt.Fprintf(&b, "  %s/s", humanBytes(int64(speed)))

	line := b.String()
	if pad := p.lastLen - len([]rune(line)); pad > 0 {
		line += strings.Repeat(" ", pad)
	}
	p.lastLen = len([]rune(line))
	if final {
		line += "\n"
	}
	fmt.Fprint(p.out, line)
}

// humanBytes 把字节数格式化成 1.2 MiB 这种可读形式。
func humanBytes(n int64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	div, exp := int64(unit), 0
	for m := n / unit; m >= unit; m /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %ciB", float64(n)/float64(div), "KMGTPE"[exp])
}
