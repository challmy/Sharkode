package main

import (
	"bytes"
	"context"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

//go:embed CanvasDSH
var canvasBundle embed.FS

func harnessExe() string {
	for _, base := range []string{filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs"), os.Getenv("ProgramFiles"), filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "DeepSeek")} {
		if !localClaudePath(base) {
			continue
		}
		for _, name := range []string{"DeepSeek Harness", "deepseek-harness", "DeepSeekHarness"} {
			dir := filepath.Join(base, name)
			exe := filepath.Join(dir, "DeepSeek Harness.exe")
			if st, e := os.Stat(exe); e == nil && st.Mode().IsRegular() {
				if asar, e := os.Stat(filepath.Join(dir, "resources", "app.asar")); e == nil && asar.Mode().IsRegular() {
					return exe
				}
			}
		}
	}
	return ""
}
func harnessCommand(exe string, args ...string) acpProgram {
	script := filepath.Join(filepath.Dir(exe), "resources", "app.asar", "dsh", "node_modules", "@deepseek-ai", "dsh-desktop-host", "lib", "cli.js")
	return acpProgram{"DeepSeek Harness", exe, append([]string{"--expose-internals", script}, args...)}
}
func bundleRoot() string {
	return filepath.Join(os.Getenv("LOCALAPPDATA"), "Sharkode", "Plugins", "CanvasDSH")
}
func harnessProfile() string { return filepath.Join(dshHome(), "profiles", "desktop", "package.json") }
func pluginEnabled() bool {
	var p struct {
		Dsh struct{ Profile struct{ Bundles []string } }
	}
	b, err := os.ReadFile(harnessProfile())
	if err != nil || json.Unmarshal(b, &p) != nil {
		return false
	}
	for _, s := range p.Dsh.Profile.Bundles {
		if s == "@sharkode/canvas" {
			return true
		}
	}
	return false
}
func syncCanvasBundle(root string, remove bool) error {
	if !localClaudePath(root) {
		return errors.New("插件目录不可用")
	}
	for _, name := range []string{"locale/zh.json", "locale/en.json", "icon.svg", "cordis.patch.yml", "index.js", "package.json"} {
		dest := filepath.Join(root, filepath.FromSlash(name))
		if remove {
			if err := os.Remove(dest); err != nil && !os.IsNotExist(err) {
				return err
			}
			continue
		}
		data, err := canvasBundle.ReadFile("CanvasDSH/" + name)
		if err != nil {
			return err
		}
		if old, err := os.ReadFile(dest); err == nil && bytes.Equal(old, data) {
			continue
		}
		if err = os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
			return err
		}
		tmp, err := os.CreateTemp(filepath.Dir(dest), ".canvas-")
		if err != nil {
			return err
		}
		_, err = tmp.Write(data)
		closeErr := tmp.Close()
		if err == nil {
			err = closeErr
		}
		if err == nil {
			err = os.Rename(tmp.Name(), dest)
		}
		if err != nil {
			os.Remove(tmp.Name())
			return err
		}
	}
	return nil
}
func configureHarness(ctx context.Context, enable bool) string {
	exe := harnessExe()
	if exe == "" {
		return "未找到 DeepSeek Harness 桌面版，请安装后重试。"
	}
	if _, err := os.Stat(harnessProfile()); err != nil {
		startHarness(exe)
		return "已尝试打开 DeepSeek Harness，请完成首次设置后再启用。"
	}
	args := []string{"plugin", "--profile", "desktop"}
	if enable {
		if syncCanvasBundle(bundleRoot(), false) != nil {
			return "写入插件失败，请检查本机存储权限。"
		}
		args = append(args, "add", "link:"+filepath.ToSlash(bundleRoot()))
	} else {
		args = append(args, "remove", "@sharkode/canvas")
	}
	running := closeHarnessWindows(exe)
	if running {
		defer startHarness(exe)
	}
	ctx, cancel := context.WithTimeout(ctx, 35*time.Second)
	defer cancel()
	program := harnessCommand(exe, args...)
	cmd := exec.CommandContext(ctx, exe, program.args...)
	cmd.Env = append(os.Environ(), "ELECTRON_RUN_AS_NODE=1", "CI=true", "NO_UPDATE_NOTIFIER=1", "npm_config_offline=true")
	hideCanvas(cmd)
	if cmd.Run() != nil || pluginEnabled() != enable {
		return "未能配置插件，请从托盘完全退出 DeepSeek Harness 后重试。"
	}
	if !enable {
		_ = syncCanvasBundle(bundleRoot(), true)
	} else if !running {
		startHarness(exe)
	}
	return ""
}
func startHarness(exe string) {
	cmd := exec.Command(exe)
	if cmd.Start() == nil {
		go cmd.Wait()
	}
}
func harnessPipe() string {
	raw, err := os.ReadFile(filepath.Join(dshHome(), "sharkode", "canvas.pipe"))
	if err != nil || len(raw) != 64 {
		return ""
	}
	if _, err = hex.DecodeString(string(raw)); err != nil {
		return ""
	}
	return `\\.\pipe\sharkode-` + string(raw)
}
func sendHarness(ctx context.Context, channel io.ReadWriteCloser, id, request, text string) bool {
	defer channel.Close()
	ctx, cancel := context.WithTimeout(ctx, 9*time.Second)
	defer cancel()
	done := make(chan bool, 1)
	go func() {
		data := map[string]string{"op": "send", "sessionId": id, "requestId": request, "text": text}
		if ctx.Err() != nil || json.NewEncoder(channel).Encode(data) != nil {
			done <- false
			return
		}
		var buf [9]byte
		_, err := io.ReadFull(channel, buf[:])
		done <- err == nil && string(buf[:]) == "accepted\n"
	}()
	select {
	case ok := <-done:
		return ok
	case <-ctx.Done():
		return false
	}
}
func useHarnessDesktop(p acpProgram) bool {
	return runtime.GOOS == "windows" && strings.EqualFold(filepath.Base(p.path), "DeepSeek Harness.exe") && p.name == "DeepSeek Harness"
}
