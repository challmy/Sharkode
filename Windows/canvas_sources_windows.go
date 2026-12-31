package main

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// A phone can select a listed window, never a process, script, path or SQL statement.
func (*winDesktop) canvasVisible(ctx context.Context, w windowTarget) (string, error) {
	_, raw, ok := strings.Cut(w.ID, "/")
	hwnd, e := strconv.ParseUint(raw, 16, 64)
	h := uintptr(hwnd)
	valid := func() bool {
		name := filepath.Base(windowPath(h))
		return windowID(h) == w.ID && strings.TrimSuffix(name, filepath.Ext(name)) == w.App && titleOf(h) == w.Title
	}
	if !ok || e != nil || !canvasApp(w.App) || !valid() {
		return "", errors.New("window changed")
	}
	script := fmt.Sprintf(`$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName UIAutomationClient
$r=[System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]%d)
$pidOfRoot=$r.Current.ProcessId
$filter=[System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Text)
$nodes=$r.FindAll([System.Windows.Automation.TreeScope]::Descendants,$filter)
$out=New-Object System.Text.StringBuilder
for($i=$nodes.Count-1; $i -ge 0 -and $i -ge $nodes.Count-800 -and $out.Length -lt 12000; $i--){
 try {
  $v=$nodes[$i].Current
  if ($v.IsOffscreen -or $v.IsPassword -or $v.ProcessId -ne $pidOfRoot) {continue}
  $s=$v.Name.Trim()
  if($s.Length -gt 0){[void]$out.Insert(0,$s.Substring(0,[Math]::Min($s.Length,12000)) + [Environment]::NewLine)}
 } catch {continue}
}
[Console]::Write($out.ToString())`, hwnd)
	cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", script)
	hideCanvas(cmd)
	b, err := cmd.Output()
	if err != nil || !valid() {
		return "", errors.New("unavailable")
	}
	return string(b), nil
}

// Use only the OS SQLite library, in read-only mode. Never open encrypted
// conversation files or copy the database, workspace paths or raw metadata.
func (*winDesktop) gravitySummaries() []object {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	path := filepath.Join(home, ".gemini", "antigravity", "conversation_summaries.db")
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 512<<20 {
		return nil
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil || !strings.EqualFold(resolved, path) {
		return nil
	}
	dll := windows.NewLazySystemDLL("winsqlite3.dll")
	open, closeDB := dll.NewProc("sqlite3_open_v2"), dll.NewProc("sqlite3_close")
	prepare, finalize := dll.NewProc("sqlite3_prepare_v2"), dll.NewProc("sqlite3_finalize")
	step, column := dll.NewProc("sqlite3_step"), dll.NewProc("sqlite3_column_text16")
	for _, p := range []*windows.LazyProc{open, closeDB, prepare, finalize, step, column} {
		if p.Find() != nil {
			return nil
		}
	}
	uri := url.URL{Scheme: "file", Path: "/" + filepath.ToSlash(path), RawQuery: "immutable=1"}
	filename, _ := windows.BytePtrFromString(uri.String())
	sql, _ := windows.BytePtrFromString(gravitySQL)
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
	field := func(i uintptr) string {
		p, _, _ := column.Call(stmt, i)
		if p == 0 {
			return ""
		}
		return windows.UTF16PtrToString((*uint16)(unsafe.Pointer(p)))
	}
	var rows []object
	for len(rows) < 80 {
		next, _, _ := step.Call(stmt)
		if next != 100 {
			break
		}
		id := field(0)
		if id == "" || len(id) > 128 {
			continue
		}
		stamp, _ := strconv.ParseInt(field(3), 10, 64)
		rows = append(rows, gravityRow(id, field(1), field(2), stamp))
	}
	return rows
}
