package main

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// Optional fields in the signed ZIP comment are ignored by older clients.
type exePatch struct {
	Base, SHA256 string
	Size         int64
}

const maxDeltaExe = 64 << 20

func digestHex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// SKW1: zlib stream with absolute old-file offsets, byte differences and literals.
// Bound work and output independently of the compressed length.
func rebuildExe(old, patch []byte, f updateFile) ([]byte, error) {
	if f.Size <= 0 || f.Size > maxDeltaExe || !bytes.HasPrefix(patch, []byte("SKW1")) {
		return nil, badUpdate
	}
	src := bytes.NewReader(patch[4:])
	z, e := zlib.NewReader(src)
	if e != nil {
		return nil, e
	}
	defer z.Close()
	out := make([]byte, int(f.Size))
	pos := 0
	for steps := 0; pos < len(out); steps++ {
		var rec [3]uint32
		if steps >= 1<<20 || binary.Read(z, binary.LittleEndian, &rec) != nil {
			return nil, badUpdate
		}
		offset, n, literal := int(rec[0]), int(rec[1]), int(rec[2])
		if n+literal == 0 || n+literal > len(out)-pos || offset > len(old) || n > len(old)-offset {
			return nil, badUpdate
		}
		if _, e = io.ReadFull(z, out[pos:pos+n+literal]); e != nil {
			return nil, e
		}
		for i, v := range old[offset : offset+n] {
			out[pos+i] += v
		}
		pos += n + literal
	}
	var end [1]byte
	if n, err := z.Read(end[:]); n != 0 || err != io.EOF || src.Len() != 0 || digestHex(out) != f.SHA256 {
		return nil, badUpdate
	}
	return out, nil
}

func tryExePatch(ctx context.Context, dir, stage, url string, f updateFile, patches []exePatch) bool {
	if len(patches) == 0 || len(patches) > 5 || f.Size <= 0 || f.Size > maxDeltaExe {
		return false
	}
	path := filepath.Join(dir, f.Name)
	st, e := os.Lstat(path)
	if e != nil || !st.Mode().IsRegular() || st.Size() > maxDeltaExe {
		return false
	}
	file, e := os.Open(path)
	if e != nil {
		return false
	}
	old, e := io.ReadAll(io.LimitReader(file, maxDeltaExe+1))
	file.Close()
	if e != nil || len(old) > maxDeltaExe {
		return false
	}
	base := digestHex(old)
	for _, p := range patches {
		if p.Base != base || p.Size <= 0 || p.Size >= f.Packed || p.Size > 16<<20 || len(p.SHA256) != 64 {
			continue
		}
		if _, e := hex.DecodeString(p.SHA256); e != nil {
			continue
		}
		timeout, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		req, e := http.NewRequestWithContext(timeout, "GET", url+"."+p.SHA256+".delta", nil)
		if e != nil {
			return false
		}
		req.Header.Set("Accept-Encoding", "identity")
		res, e := http.DefaultClient.Do(req)
		if e != nil {
			return false
		}
		defer res.Body.Close()
		if res.StatusCode != 200 || res.ContentLength >= 0 && res.ContentLength != p.Size {
			return false
		}
		data, e := io.ReadAll(io.LimitReader(res.Body, p.Size+1))
		if e != nil || int64(len(data)) != p.Size || digestHex(data) != p.SHA256 {
			return false
		}
		raw, e := rebuildExe(old, data, f)
		if e != nil || ctx.Err() != nil {
			return false
		}
		target := filepath.Join(stage, f.Name)
		out, e := os.OpenFile(target, os.O_EXCL|os.O_CREATE|os.O_WRONLY, 0700)
		if e != nil {
			return false
		}
		_, e = out.Write(raw)
		if e == nil {
			e = out.Sync()
		}
		if closeErr := out.Close(); e != nil || closeErr != nil {
			os.Remove(target)
			return false
		}
		return true
	}
	return false
}
