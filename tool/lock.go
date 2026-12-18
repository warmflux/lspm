package tool

import (
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// ErrLockCorrupt 表示 lock.json 存在但读不懂。
// 绝不能当空锁处理——否则下一次 Save 会把所有记录抹掉，这是最安静的灾难。
var ErrLockCorrupt = errors.New("锁文件已损坏")

// LockEntry 是一个 LSP 当前生效版本的安装记录。
type LockEntry struct {
	Name        string    `json:"name"`
	Version     string    `json:"version"`
	Method      string    `json:"method,omitempty"`
	SHA256      string    `json:"sha256,omitempty"`
	BinPath     string    `json:"binPath"`
	Dir         string    `json:"dir"`
	InstalledAt time.Time `json:"installedAt"`
}

// Lock 是全局版本锁：一个 name 只有一条生效记录。
// 磁盘上可以并存多个版本目录，但 <store>/bin/<name> 只指向 lock 里这一条。
type Lock struct {
	Servers map[string]LockEntry `json:"servers"`
}

func NewLock() *Lock {
	return &Lock{Servers: map[string]LockEntry{}}
}

// LoadLock 读 lock.json。文件不存在返回空锁；存在但内容不可用返回 ErrLockCorrupt。
func LoadLock(path string) (*Lock, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return NewLock(), nil
	}
	if err != nil {
		return nil, err
	}

	var l Lock
	if err := json.Unmarshal(data, &l); err != nil {
		return nil, fmt.Errorf("%w: %s（建议先备份再删除）: %v", ErrLockCorrupt, path, err)
	}
	if l.Servers == nil {
		return nil, fmt.Errorf("%w: %s 缺少 servers 字段（建议先备份再删除）", ErrLockCorrupt, path)
	}
	for key, e := range l.Servers {
		if e.Name == "" || e.Version == "" {
			return nil, fmt.Errorf("%w: %s 中 %q 的记录缺少 name/version", ErrLockCorrupt, path, key)
		}
		if e.Name != key {
			return nil, fmt.Errorf("%w: %s 中键 %q 与记录的 name %q 不一致", ErrLockCorrupt, path, key, e.Name)
		}
	}
	return &l, nil
}

// Save 原子写：先写同目录临时文件再 rename，写一半断电也不会留下半个 json。
func (l *Lock) Save(path string) error {
	if l.Servers == nil {
		l.Servers = map[string]LockEntry{}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".lock-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)

	enc := jsontext.NewEncoder(tmp, jsontext.WithIndent("  "))
	if err := json.MarshalEncode(enc, l); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, path)
}

func (l *Lock) Set(e LockEntry) {
	if l.Servers == nil {
		l.Servers = map[string]LockEntry{}
	}
	l.Servers[e.Name] = e
}

func (l *Lock) Remove(name string) bool {
	_, ok := l.Servers[name]
	delete(l.Servers, name)
	return ok
}

func (l *Lock) Get(name string) (LockEntry, bool) {
	e, ok := l.Servers[name]
	return e, ok
}

func (l *Lock) Names() []string {
	names := make([]string, 0, len(l.Servers))
	for n := range l.Servers {
		names = append(names, n)
	}
	sort.Strings(names)
	return names
}

// metaFileName 是每个版本目录里自带的安装记录。
// lock 只记当前生效版本，但磁盘上可能并存多个版本；切版本（use）时靠它拿哈希。
const metaFileName = ".install-meta.json"

func writeMeta(dir string, e LockEntry) error {
	data, err := json.Marshal(e)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, metaFileName), data, 0o644)
}

func readMeta(dir string) (LockEntry, error) {
	var e LockEntry
	data, err := os.ReadFile(filepath.Join(dir, metaFileName))
	if err != nil {
		return e, err
	}
	if err := json.Unmarshal(data, &e); err != nil {
		return e, err
	}
	return e, nil
}
