package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"github.com/klauspost/compress/zstd"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var dshReaders = make(chan struct{}, 2)

// Only project sessions already returned by the authorized ACP process qualify.
// No global history import, tool payloads, request headers or replay metadata.
func (r acpRoom) dshHistory() []canvasLocalLine {
	return r.readDSH(&acpCache{})
}
func dshHome() string {
	home := os.Getenv("DSH_HOME")
	if home == "" {
		dir, e := os.UserHomeDir()
		if e != nil {
			return ""
		}
		home = filepath.Join(dir, ".dsh")
	}
	return home
}

func validDSHID(id string) bool {
	return canvasThreadID.MatchString(strings.TrimPrefix(id, "session-"))
}
func dshMetadata(id, cwd string) (int64, string) {
	home := dshHome()
	if !validDSHID(id) || !localClaudePath(home) {
		return 0, ""
	}
	root, e := os.OpenRoot(home)
	if e != nil {
		return 0, ""
	}
	defer root.Close()
	path := filepath.Join("storages", "session_projcache", "sessions", id+".json")
	stat, e := root.Lstat(path)
	if e != nil || !stat.Mode().IsRegular() || stat.Size() > 1<<20 {
		return 0, ""
	}
	f, e := root.Open(path)
	if e != nil {
		return 0, ""
	}
	defer f.Close()
	b, e := io.ReadAll(io.LimitReader(f, (1<<20)+1))
	var projection object
	if e != nil || len(b) > 1<<20 || json.Unmarshal(b, &projection) != nil {
		return 0, ""
	}
	record := co(projection["record"])
	identity, rows := co(record["identity"]), co(record["rows"])
	if identity["cwd"] != cwd || identity["formatVersion"] != float64(4) {
		return 0, ""
	}
	return acpTimestamp(object{"updatedAt": co(co(rows["sessionListMetadata"])["val"])["lastPromptAt"], "createdAt": identity["createdAt"]}), short(canvasRedact(cs(co(rows["title"])["val"])), 80)
}

func (r acpRoom) readDSH(cache *acpCache) []canvasLocalLine {
	if r.program.name != "DeepSeek Harness" || !validDSHID(r.native) {
		return nil
	}
	home := dshHome()
	if !localClaudePath(home) {
		return nil
	}
	root, e := os.OpenRoot(filepath.Join(home, "sessions"))
	if e != nil {
		return nil
	}
	defer root.Close()
	dir, e := root.Open(".")
	if e != nil {
		return nil
	}
	defer dir.Close()
	entries, _ := dir.ReadDir(512)
	for _, d := range entries {
		if !d.IsDir() {
			continue
		}
		base := filepath.Join(d.Name(), r.native, "session.v4.jsonl")
		for _, suffix := range []string{".zstd", ""} {
			path := base + suffix
			info, e := root.Lstat(path)
			if e != nil || !info.Mode().IsRegular() || info.Size() > 16<<20 {
				continue
			}
			file, e := root.Open(path)
			if e != nil {
				continue
			}
			defer file.Close()
			current, e := file.Stat()
			if e != nil || !current.Mode().IsRegular() || current.Size() > 16<<20 {
				return nil
			}
			version := fmt.Sprintf("%s/%d/%d", path, current.ModTime().UnixNano(), current.Size())
			if version == cache.version && cache.source != nil && os.SameFile(current, cache.source) {
				return cache.rows
			}
			var reader io.Reader = file
			if suffix != "" {
				decoder, e := zstd.NewReader(file, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxMemory(32<<20))
				if e != nil {
					return nil
				}
				defer decoder.Close()
				reader = decoder
			}
			rows := r.dshMessages(reader)
			after, err := file.Stat()
			if err != nil || after.Size() != current.Size() || !after.ModTime().Equal(current.ModTime()) {
				return nil
			}
			if rows != nil {
				cache.source = current
				cache.version = version
				cache.rows = rows
			}
			return rows
		}
	}
	return nil
}
func (r acpRoom) dshMessages(reader io.Reader) []canvasLocalLine {
	limited := &io.LimitedReader{R: reader, N: (32 << 20) + 1}
	seen := map[int]bool{}
	scan := bufio.NewScanner(limited)
	scan.Buffer(nil, 4<<20)
	if !scan.Scan() {
		return nil
	}
	var header object
	if json.Unmarshal(scan.Bytes(), &header) != nil || header["type"] != "session" || header["version"] != float64(4) || header["id"] != r.native || header["cwd"] != r.cwd {
		return nil
	}
	var rows []canvasLocalLine
	size := 0
	for scan.Scan() {
		var event struct {
			Type, SurfaceOp string
			Seq             *int
			Data            json.RawMessage
		}
		if json.Unmarshal(scan.Bytes(), &event) != nil {
			return nil
		}
		if event.SurfaceOp != "append" || event.Type != "assistant/message" && event.Type != "user/message" {
			continue
		}
		var data object
		if json.Unmarshal(event.Data, &data) != nil {
			return nil
		}
		role, source := "user", "user"
		if event.Type == "assistant/message" {
			role, source = "assistant", "model"
			data = co(data["message"])
		}
		if data["role"] != role || co(data["source"])["kind"] != source {
			continue
		}
		var content []string
		for _, v := range ca(data["content"]) {
			if co(v)["type"] == "text" {
				content = append(content, cs(co(v)["text"]))
			}
		}
		text := strings.Join(content, "\n")
		if text == "" {
			continue
		}
		if event.Seq == nil || seen[*event.Seq] {
			return nil
		}
		seen[*event.Seq] = true
		text = canvasRedact(text)
		rows = append(rows, canvasLocalLine{"dsh-" + strconv.Itoa(*event.Seq), role, text})
		size += len(text)
		for size > 4<<20 || len(rows) > 200 {
			size -= len(rows[0].Text)
			rows = rows[1:]
		}
	}
	if limited.N == 0 || scan.Err() != nil {
		return nil
	}
	return rows
}

// Align a completed phone turn with its persisted pair. Repeated identical
// exchanges are ambiguous, so preserve the phone snapshot in that case.
func appendDesktopDSH(phone, disk []canvasLocalLine) []canvasLocalLine {
	n := len(phone)
	if n < 2 || phone[n-2].Role != "user" || phone[n-1].Role != "assistant" {
		return phone
	}
	end := -1
	for i := 1; i < len(disk); i++ {
		if disk[i-1].Role == "user" && disk[i].Role == "assistant" && disk[i-1].Text == phone[n-2].Text && disk[i].Text == phone[n-1].Text {
			if end != -1 {
				return phone
			}
			end = i + 1
		}
	}
	if end < 0 || end == len(disk) {
		return phone
	}
	ids := map[string]bool{}
	for _, v := range phone {
		ids[v.ID] = true
	}
	for _, v := range disk[end:] {
		if ids[v.ID] {
			return phone
		}
	}
	rows := append(phone, disk[end:]...)
	size := 0
	for i := len(rows) - 1; i >= 0; i-- {
		size += len(rows[i].Text)
		if size > 4<<20 || len(rows)-i > 200 {
			return rows[i+1:]
		}
	}
	return rows
}
