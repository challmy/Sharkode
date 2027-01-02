package main

import (
	"context"
	_ "embed"
	"errors"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

//go:embed canvas_visible.ps1
var canvasVisibleScript string

// A phone can select a listed window, never a process, script, path or SQL statement.
func canvasWindowCommand(ctx context.Context, w windowTarget) (*exec.Cmd, func() bool, error) {
	_, raw, ok := strings.Cut(w.ID, "/")
	hwnd, e := strconv.ParseUint(raw, 16, 64)
	h := uintptr(hwnd)
	valid := func() bool {
		name := filepath.Base(windowPath(h))
		return windowID(h) == w.ID && strings.TrimSuffix(name, filepath.Ext(name)) == w.App && titleOf(h) == w.Title
	}
	if !ok || e != nil || !canvasApp(w.App) || !valid() {
		return nil, nil, errors.New("window changed")
	}
	scope := "0"
	if canvasChatApp(w.App) {
		scope = "1"
	}
	cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", canvasVisibleScript)
	cmd.Env = append(os.Environ(), "PULSELINK_WINDOW="+strconv.FormatUint(hwnd, 10), "PULSELINK_CHAT_SCOPE="+scope)
	hideCanvas(cmd)
	return cmd, valid, nil
}
func (*winDesktop) canvasVisible(ctx context.Context, w windowTarget) (string, error) {
	cmd, valid, err := canvasWindowCommand(ctx, w)
	if err != nil {
		return "", err
	}
	cmd.Env = append(cmd.Env, "PULSELINK_CHAT_WRITE=0")
	b, err := cmd.Output()
	if err != nil || !valid() {
		return "", errors.New("unavailable")
	}
	return string(b), nil
}

// Use only the OS SQLite library, in read-only mode. Never open encrypted
// conversation files or copy the database, workspace paths or raw metadata.
func (*winDesktop) gravitySummaries() ([]object, []string) {
	indexed := []string{}
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, indexed
	}
	path := filepath.Join(home, ".gemini", "antigravity", "conversation_summaries.db")
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Size() > 512<<20 {
		return nil, indexed
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil || !strings.EqualFold(resolved, path) {
		return nil, indexed
	}
	var rows []object
	for _, fields := range localSQL(path, gravitySQL, 4, 80, 2<<20) {
		if fields[0] == "" || len(fields[0]) > 128 {
			continue
		}
		indexed = append(indexed, fields[0])
		stamp, _ := strconv.ParseInt(fields[3], 10, 64)
		rows = append(rows, gravityRow(fields[0], fields[1], fields[2], stamp))
	}
	return rows, indexed
}

// Fixed projections only. Open in read-only mode so live WAL commits are visible.
func localSQL(path, query string, columns, limit, budget int) [][]string {
	dll := windows.NewLazySystemDLL("winsqlite3.dll")
	open, closeDB := dll.NewProc("sqlite3_open_v2"), dll.NewProc("sqlite3_close")
	prepare, finalize := dll.NewProc("sqlite3_prepare_v2"), dll.NewProc("sqlite3_finalize")
	step, column := dll.NewProc("sqlite3_step"), dll.NewProc("sqlite3_column_text")
	for _, p := range []*windows.LazyProc{open, closeDB, prepare, finalize, step, column} {
		if p.Find() != nil {
			return nil
		}
	}
	uri := url.URL{Scheme: "file", Path: "/" + filepath.ToSlash(path), RawQuery: "mode=ro"}
	filename, _ := windows.BytePtrFromString(uri.String())
	sql, _ := windows.BytePtrFromString(query)
	var db, stmt uintptr
	rc, _, _ := open.Call(uintptr(unsafe.Pointer(filename)), uintptr(unsafe.Pointer(&db)), 1|64, 0)
	if db != 0 {
		defer closeDB.Call(db)
	}
	if rc != 0 || db == 0 {
		return nil
	}
	rc, _, _ = prepare.Call(db, uintptr(unsafe.Pointer(sql)), 0xffffffff, uintptr(unsafe.Pointer(&stmt)), 0)
	if rc != 0 || stmt == 0 {
		return nil
	}
	defer finalize.Call(stmt)
	length := dll.NewProc("sqlite3_column_bytes")
	if length.Find() != nil {
		return nil
	}
	field := func(i uintptr) string {
		p, _, _ := column.Call(stmt, i)
		if p == 0 {
			return ""
		}
		n, _, _ := length.Call(stmt, i)
		if n > uintptr(budget) {
			return ""
		}
		budget -= int(n)
		return string(unsafe.Slice((*byte)(unsafe.Pointer(p)), int(n)))
	}

	var result [][]string
	for len(result) < limit && budget > 0 {
		rc, _, _ := step.Call(stmt)
		if rc != 100 {
			break
		}
		row := make([]string, columns)
		for i := range row {
			row[i] = field(uintptr(i))
		}
		result = append(result, row)
	}
	return result
}

// No user text in the command line. The child waits for a second authorisation
// after draft verification, and never presses Enter or uses the clipboard.
func (*winDesktop) canvasChatSend(ctx context.Context, w windowTarget, revision, text string, allowed func() bool) string {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmd, valid, err := canvasWindowCommand(ctx, w)
	if err != nil || !canvasChatApp(w.App) {
		return "failed"
	}
	cmd.Env = append(cmd.Env, "PULSELINK_CHAT_WRITE=1")
	in, err := cmd.StdinPipe()
	if err != nil {
		return "failed"
	}
	defer in.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		return "failed"
	}
	defer out.Close()
	if cmd.Start() != nil {
		return "failed"
	}
	defer func() { cancel(); _ = cmd.Wait() }()
	return chatWindowExchange(out, in, revision, text, func() bool { return valid() && allowed() })
}
