package tool

import (
	"archive/tar"
	"archive/zip"
	"compress/gzip"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/ulikunitz/xz"

	"lspm/model"
)

// Extract 把压缩包解到 dstDir。dstDir 不存在会自动创建。
//
// 安全约束：压缩包里的路径一律先过 safeJoin，绝对路径和 .. 段直接报错。
// Go 的 archive/zip 不会替你挡这个（zip slip），必须自己来。
func Extract(archivePath, dstDir string, kind model.ArchiveKind) error {
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return err
	}
	switch kind {
	case model.ArchiveZip:
		return extractZip(archivePath, dstDir)
	case model.ArchiveTarGz:
		f, err := os.Open(archivePath)
		if err != nil {
			return err
		}
		defer f.Close()
		gz, err := gzip.NewReader(f)
		if err != nil {
			return fmt.Errorf("gzip 解析失败: %w", err)
		}
		defer gz.Close()
		return extractTar(gz, dstDir)
	case model.ArchiveTarXz:
		f, err := os.Open(archivePath)
		if err != nil {
			return err
		}
		defer f.Close()
		xr, err := xz.NewReader(f)
		if err != nil {
			return fmt.Errorf("xz 解析失败: %w", err)
		}
		return extractTar(xr, dstDir)
	case model.ArchiveNone:
		return nil // 下载物本身就是二进制，不需要解压
	default:
		return fmt.Errorf("不支持的压缩格式 %q", kind)
	}
}

func extractZip(archivePath, dstDir string) error {
	r, err := zip.OpenReader(archivePath)
	if err != nil {
		return err
	}
	defer r.Close()

	for _, f := range r.File {
		target, err := safeJoin(dstDir, f.Name)
		if err != nil {
			return err
		}
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
			continue
		}
		if f.Mode()&os.ModeSymlink != 0 {
			continue // 不跟符号链接，避免解压出指向外部的洞
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		if err := writeZipFile(f, target); err != nil {
			return err
		}
	}
	return nil
}

func writeZipFile(f *zip.File, target string) error {
	rc, err := f.Open()
	if err != nil {
		return err
	}
	defer rc.Close()

	mode := f.Mode().Perm()
	if mode == 0 {
		mode = 0o644
	}
	out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, rc); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

func extractTar(r io.Reader, dstDir string) error {
	tr := tar.NewReader(r)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}

		target, err := safeJoin(dstDir, hdr.Name)
		if err != nil {
			return err
		}

		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(hdr.Mode).Perm()
			if mode == 0 {
				mode = 0o644
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
			if err != nil {
				return err
			}
			if _, err := io.Copy(out, tr); err != nil {
				out.Close()
				return err
			}
			if err := out.Close(); err != nil {
				return err
			}
		default:
			// 符号链接、硬链接、设备文件等一律跳过
			continue
		}
	}
}

// safeJoin 把压缩包里的路径拼到 dst 下，越界就报错。
func safeJoin(dst, name string) (string, error) {
	if name == "" {
		return "", fmt.Errorf("压缩包里有空路径")
	}
	// 统一用 / 切分再 Clean，兼容 zip 的 / 和 Windows 的 \
	clean := filepath.Clean(filepath.FromSlash(strings.ReplaceAll(name, "\\", "/")))
	if filepath.IsAbs(clean) {
		return "", fmt.Errorf("压缩包内含绝对路径: %q", name)
	}
	target := filepath.Join(dst, clean)
	rel, err := filepath.Rel(dst, target)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("压缩包内路径越界: %q", name)
	}
	return target, nil
}
