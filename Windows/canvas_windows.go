package main

import (
	"golang.org/x/sys/windows"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"
)

func hideCanvas(cmd *exec.Cmd) { cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true} }

// Store apps use a versioned install directory. Only trust package locations
// under WindowsApps, never a path supplied by a window title or a client.
func runningDesktopTool() string {
	snapshot, e := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if e != nil {
		return ""
	}
	defer windows.CloseHandle(snapshot)
	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	for err := windows.Process32First(snapshot, &entry); err == nil; err = windows.Process32Next(snapshot, &entry) {
		name := strings.ToLower(windows.UTF16ToString(entry.ExeFile[:]))
		if name != "chatgpt.exe" && name != "codex.exe" {
			continue
		}
		h, e := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, entry.ProcessID)
		if e != nil {
			continue
		}
		buf := make([]uint16, 32768)
		n := uint32(len(buf))
		e = windows.QueryFullProcessImageName(h, 0, &buf[0], &n)
		windows.CloseHandle(h)
		if e != nil {
			continue
		}
		path := windows.UTF16ToString(buf[:n])
		base := os.Getenv("ProgramFiles")
		if !filepath.IsAbs(base) {
			continue
		}
		prefix := strings.ToLower(filepath.Join(base, "WindowsApps", "OpenAI."))
		if !strings.HasPrefix(strings.ToLower(path), prefix) {
			continue
		}
		for _, rel := range []string{"resources/codex.exe", "resources/codex-cli/codex.exe", "codex-cli/codex.exe"} {
			tool := filepath.Join(filepath.Dir(path), rel)
			if info, e := os.Stat(tool); e == nil && info.Mode().IsRegular() {
				return tool
			}
		}
	}
	return ""
}
func canvasTool() string {
	if path := runningDesktopTool(); path != "" {
		return path
	}
	for _, base := range []string{os.Getenv("LOCALAPPDATA"), os.Getenv("APPDATA")} {
		if !filepath.IsAbs(base) {
			continue
		}
		for _, pat := range []string{"Programs/Codex/resources/codex.exe", "Programs/ChatGPT/resources/codex-cli/codex.exe", "Programs/ChatGPT/resources/codex.exe", "npm/node_modules/@openai/codex/node_modules/@openai/codex-win32-*/vendor/*/codex/codex.exe", "npm/node_modules/@openai/codex/vendor/*/codex/codex.exe"} {
			files, _ := filepath.Glob(filepath.Join(base, pat))
			if len(files) > 0 {
				return files[0]
			}
		}
	}
	return "codex.exe"
}
