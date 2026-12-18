package model

import (
	"fmt"
	"sort"
	"strings"
)

// Asset 是上游 release 里的一个附件。
type Asset struct {
	Name   string `json:"name"`
	URL    string `json:"browser_download_url"`
	Size   int64  `json:"size"`
	Digest string `json:"digest"` // 形如 "sha256:..."，老仓库可能为空
}

// Release 是上游 release 的元数据。只留 lspm 用得到的字段。
type Release struct {
	Tag    string  `json:"tag_name"`
	Name   string  `json:"name"`
	Assets []Asset `json:"assets"`
}

// FindAsset 按文件名精确匹配。
func (r *Release) FindAsset(name string) (*Asset, bool) {
	for i := range r.Assets {
		if r.Assets[i].Name == name {
			return &r.Assets[i], true
		}
	}
	return nil, false
}

// AssetNames 返回排好序的资产名，用于「没找到」时给出可读提示。
func (r *Release) AssetNames() []string {
	names := make([]string, 0, len(r.Assets))
	for _, a := range r.Assets {
		names = append(names, a.Name)
	}
	sort.Strings(names)
	return names
}

// ResolveFromRelease 用上游返回的真实资产校正 Resolve 的结果。
//
// 这是「别猜 URL」的落地点：Resolve 拼出来的地址可能因为 tag 前缀、
// 资产改名而 404；这里按期望的资产名去上游列表里找，命中后用上游给的
// browser_download_url 和 digest 覆盖。找不到就明确报错，而不是装个空目录。
func (s *Server) ResolveFromRelease(rel *Release, version string, p Platform) (*Resolved, error) {
	r, err := s.Resolve(version, p)
	if err != nil {
		return nil, err
	}
	if rel == nil {
		return r, nil
	}

	want := r.URL[strings.LastIndex(r.URL, "/")+1:]
	asset, ok := rel.FindAsset(want)
	if !ok {
		return nil, fmt.Errorf("%s@%s: 上游没有资产 %q\n  上游实际有:\n    %s",
			s.Name, rel.Tag, want, strings.Join(rel.AssetNames(), "\n    "))
	}

	r.URL = asset.URL       // 上游给的真实地址，覆盖拼出来的
	r.SHA256 = asset.Digest // 空就是空，交给 Verify 去拒绝
	return r, nil
}
