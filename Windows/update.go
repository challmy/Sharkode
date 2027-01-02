package main

import (
	"bytes"
	"compress/flate"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	_ "embed"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

//go:embed update-public.hex
var updatePublic string

const maxZip = 192 << 20
const tailSize = 8192

var badUpdate = errors.New("invalid Windows update")

type updateFile struct {
	Name, SHA256         string
	Offset, Packed, Size int64
}
type updateIndex struct {
	Format        int
	Arch, Release string
	Files         []updateFile
	Patches       []exePatch `json:"patches,omitempty"`
}

func winArch() string {
	if runtime.GOARCH == "arm64" {
		return "arm64"
	}
	return "x64"
}
func executableName() string { return "Sharkode-Windows-" + winArch() + ".exe" }
func parseIndex(comment []byte, release string, public ed25519.PublicKey) (updateIndex, error) {
	var idx updateIndex
	parts := bytes.SplitN(comment, []byte(":"), 3)
	if len(parts) != 3 || string(parts[0]) != "Sharkode1" || len(public) != ed25519.PublicKeySize {
		return idx, badUpdate
	}
	sig, err := hex.DecodeString(string(parts[1]))
	if err != nil || !ed25519.Verify(public, parts[2], sig) || json.Unmarshal(parts[2], &idx) != nil || idx.Format != 1 || idx.Arch != winArch() || idx.Release != release {
		return idx, badUpdate
	}
	seen := map[string]bool{}
	var total int64
	for _, f := range idx.Files {
		name := strings.ToLower(f.Name)
		switch f.Name {
		case executableName(), "WebView2Loader.dll", "media/sharkode-video.exe", "使用说明.md", "DEPENDENCY-LICENSES.txt":
		default:
			if !strings.HasPrefix(f.Name, "licenses/") || !strings.HasSuffix(f.Name, ".txt") || strings.Count(f.Name, "/") != 1 {
				return idx, badUpdate
			}
		}
		digest, e := hex.DecodeString(f.SHA256)
		if !filepath.IsLocal(f.Name) || strings.ContainsAny(f.Name, "\\:") || seen[name] || e != nil || len(digest) != 32 || f.Offset < 30 || f.Packed <= 0 || f.Packed > maxZip || f.Offset > maxZip-f.Packed || f.Size < 0 || f.Size > 384<<20 {
			return idx, badUpdate
		}
		seen[name] = true
		total += f.Size
	}
	if total > 512<<20 || !seen[strings.ToLower(executableName())] || !seen["webview2loader.dll"] || !seen["media/sharkode-video.exe"] {
		return idx, badUpdate
	}
	return idx, nil
}
func indexComment(b []byte) ([]byte, error) {
	i := bytes.LastIndex(b, []byte{'P', 'K', 5, 6})
	if i < 0 || len(b)-i < 22 || int(binary.LittleEndian.Uint16(b[i+20:])) != len(b)-i-22 {
		return nil, badUpdate
	}
	return b[i+22:], nil
}
func updateKey() ed25519.PublicKey {
	b, _ := hex.DecodeString(strings.TrimSpace(updatePublic))
	return b
}
func matches(path string, f updateFile) bool {
	info, e := os.Lstat(path)
	if e != nil || !info.Mode().IsRegular() || info.Size() != f.Size {
		return false
	}
	in, e := os.Open(path)
	if e != nil {
		return false
	}
	defer in.Close()
	h := sha256.New()
	_, e = io.Copy(h, in)
	return e == nil && hex.EncodeToString(h.Sum(nil)) == f.SHA256
}

type updateSource struct {
	url, stage string
	full       *os.File
	total      int64
}

func (s *updateSource) read(ctx context.Context, offset, n int64) ([]byte, error) {
	// A proxy may ignore Range. Cache that single full response on disk.
	if s.full == nil {
		req, e := http.NewRequestWithContext(ctx, "GET", s.url, nil)
		if e != nil {
			return nil, e
		}
		if offset < 0 {
			req.Header.Set("Range", fmt.Sprintf("bytes=-%d", n))
		} else {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", offset, offset+n-1))
		}
		req.Header.Set("Accept-Encoding", "identity")
		res, e := http.DefaultClient.Do(req)
		if e != nil {
			return nil, e
		}
		defer res.Body.Close()
		switch res.StatusCode {
		case http.StatusPartialContent:
			var first, last, total int64
			if _, e = fmt.Sscanf(res.Header.Get("Content-Range"), "bytes %d-%d/%d", &first, &last, &total); e != nil || total > maxZip || total < n || first < 0 || last >= total || last-first+1 != n || (offset < 0 && last != total-1) || (offset >= 0 && first != offset) || (s.total != 0 && s.total != total) {
				return nil, badUpdate
			}
			s.total = total
			b, e := io.ReadAll(io.LimitReader(res.Body, n+1))
			if e != nil || int64(len(b)) != n {
				return nil, badUpdate
			}
			return b, nil
		case http.StatusOK:
			if res.ContentLength > maxZip {
				return nil, badUpdate
			}
			s.full, e = os.CreateTemp(s.stage, "archive-")
			if e != nil {
				return nil, e
			}
			s.total, e = io.Copy(s.full, io.LimitReader(res.Body, maxZip+1))
			if e != nil || s.total > maxZip {
				return nil, badUpdate
			}
		default:
			return nil, badUpdate
		}
	}
	if offset < 0 {
		offset = s.total - n
	}
	if offset < 0 || offset+n > s.total {
		return nil, badUpdate
	}
	b := make([]byte, n)
	_, e := s.full.ReadAt(b, offset)
	return b, e
}
func unpackFile(stage string, f updateFile, b []byte) error {
	path := filepath.Join(stage, f.Name)
	if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
		return e
	}
	out, e := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0700)
	if e != nil {
		return e
	}
	src := flate.NewReader(bytes.NewReader(b))
	defer src.Close()
	h := sha256.New()
	n, e := io.Copy(io.MultiWriter(out, h), io.LimitReader(src, f.Size+1))
	if e == nil {
		e = out.Sync()
	}
	closeErr := out.Close()
	if e != nil || closeErr != nil || n != f.Size || hex.EncodeToString(h.Sum(nil)) != f.SHA256 {
		return badUpdate
	}
	return nil
}
func prepareUpdate(ctx context.Context, dir, stage, url, release string, key ed25519.PublicKey, report func(int)) ([]byte, error) {
	src := updateSource{url: url, stage: stage}
	defer func() {
		if src.full != nil {
			src.full.Close()
			os.Remove(src.full.Name())
		}
	}()
	tail, e := src.read(ctx, -1, tailSize)
	if e != nil {
		return nil, e
	}
	comment, e := indexComment(tail)
	if e != nil {
		return nil, e
	}
	idx, e := parseIndex(comment, release, key)
	if e != nil {
		return nil, e
	}
	var changed []updateFile
	var total, done int64
	for _, f := range idx.Files {
		if f.Name == executableName() || !matches(filepath.Join(dir, f.Name), f) {
			changed = append(changed, f)
			total += f.Packed
		}
	}
	for _, f := range changed {
		if src.full == nil && f.Name == executableName() && tryExePatch(ctx, dir, stage, url, f, idx.Patches) {
			done += f.Packed
			report(int(done * 100 / total))
			continue
		}
		data, e := src.read(ctx, f.Offset, f.Packed)
		if e != nil {
			return nil, e
		}
		if e = unpackFile(stage, f, data); e != nil {
			return nil, e
		}
		done += f.Packed
		report(int(done * 100 / total))
	}
	return comment, nil
}
