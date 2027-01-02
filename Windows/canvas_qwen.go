package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"time"
)

var qwenMetadata = regexp.MustCompile("(?i)^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\.cwd\\.json$")

// Qwen Code lists just one project per call. Read only the directory hints,
// leaving chat contents, permissions and resume semantics to the ACP provider.
func qwenProjects(ctx context.Context) []string {
	root := historyRoot()
	if root == nil {
		return nil
	}
	defer root.Close()
	base := filepath.Join(".qwen", "projects")
	type candidate struct {
		path string
		date time.Time
	}
	var projects []candidate
	for _, d := range editorEntries(root, base) {
		if ctx.Err() != nil {
			return nil
		}
		if !d.IsDir() {
			continue
		}
		path := filepath.Join(base, d.Name(), "chats")
		if st, e := root.Lstat(path); e == nil && st.IsDir() {
			projects = append(projects, candidate{path, st.ModTime()})
		}
	}
	sort.Slice(projects, func(i, j int) bool { return projects[i].date.After(projects[j].date) })
	var dirs []string
	seen := map[string]bool{}
	for _, d := range projects[:min(32, len(projects))] {
		if ctx.Err() != nil || len(dirs) >= 8 {
			break
		}
		tries := 0
		for _, f := range editorEntries(root, d.path) {
			if !qwenMetadata.MatchString(f.Name()) {
				continue
			}
			tries++
			if tries > 8 || ctx.Err() != nil {
				break
			}
			file := historyOpen(root, filepath.Join(d.path, f.Name()))
			if file == nil {
				continue
			}
			data, e := io.ReadAll(io.LimitReader(file, 8193))
			file.Close()
			var hint struct {
				Version int
				Cwd     string
			}
			if e != nil || len(data) > 8192 || json.Unmarshal(data, &hint) != nil || hint.Version != 1 || !localClaudePath(hint.Cwd) || len(hint.Cwd) > 4096 || filepath.Clean(hint.Cwd) != hint.Cwd {
				continue
			}
			if seen[hint.Cwd] {
				break
			}
			if st, e := os.Lstat(hint.Cwd); e == nil && st.IsDir() {
				seen[hint.Cwd] = true
				dirs = append(dirs, hint.Cwd)
				break
			}
		}
	}
	return dirs
}
