package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

var privacyExitKeys = func() []string {
	keys := []string{"Esc", "Shift+Esc"}
	for ch := 'A'; ch <= 'Z'; ch++ {
		keys = append(keys, "Ctrl+Shift+"+string(ch))
	}
	return keys
}()

func privacyExitPath() (string, error) {
	base, err := languageFile()
	return filepath.Join(filepath.Dir(base), "privacy-exit-key"), err
}

func readPrivacyExitKey() string {
	if path, err := privacyExitPath(); err == nil {
		if data, err := os.ReadFile(path); err == nil && slices.Contains(privacyExitKeys, string(data)) {
			return string(data)
		}
	}
	return "Esc"
}

func (h *host) setPrivacyExitKey(key string) error {
	h.Lock()
	defer h.Unlock()
	if h.privacy.stop != nil {
		return errors.New("请先关闭隐私屏再修改退出键。")
	}
	if !slices.Contains(privacyExitKeys, key) {
		return errors.New("无效退出键。")
	}
	path, err := privacyExitPath()
	if err != nil || writeLocalSetting(path, key) != nil {
		return errors.New("无法保存退出键。")
	}
	h.privacy.exitKey = key
	return nil
}

// The local settings page and the paired phone must describe the same active shortcut.
type privacySettings struct {
	Allowed, Active bool
	ExitKey         string
}

func (h *host) privacySettings() privacySettings {
	h.Lock()
	defer h.Unlock()
	return privacySettings{h.privacy.allowed, h.privacy.stop != nil, h.privacy.exitKey}
}

// Caller holds the host lock. Include these fields on status and window requests, never on each frame.
func (h *host) privacyState() object {
	state := h.state(nil)
	info := state["state"].(object)["_0"].(object)
	info["privacyAllowed"] = h.privacy.allowed
	info["privacyManualOff"] = true
	info["privacyActive"] = h.privacy.stop != nil
	info["privacyExitKey"] = h.privacy.exitKey
	return state
}

type curtainKeys struct {
	shortcut string
	escSince time.Time
}

func (c *curtainKeys) exit(now time.Time, down func(uintptr) bool) bool {
	const (
		esc   = 0x1b
		shift = 0x10
		ctrl  = 0x11
		alt   = 0x12
	)
	escapeDown := down(esc)
	if escapeDown {
		if c.escSince.IsZero() {
			c.escSince = now
		}
		if c.shortcut == "Esc" || now.Sub(c.escSince) >= 2*time.Second {
			return true
		}
	} else {
		c.escSince = time.Time{}
	}
	if c.shortcut == "Esc" || !down(shift) || down(alt) || down(0x5b) || down(0x5c) {
		return false
	}
	if c.shortcut == "Shift+Esc" {
		return escapeDown && !down(ctrl)
	}
	letter, ok := strings.CutPrefix(c.shortcut, "Ctrl+Shift+")
	return ok && len(letter) == 1 && letter[0] >= 'A' && letter[0] <= 'Z' && down(ctrl) && down(uintptr(letter[0]))
}

type privacySession struct {
	exitKey string
	allowed bool
	lease   string
	stop    chan struct{}
}

func (h *host) endPrivacy(revoke bool) {
	p := &h.privacy
	if p.stop != nil {
		close(p.stop)
		p.stop = nil
	}
	p.lease = ""
	if revoke {
		p.allowed = false
	}
}

// A delayed callback from a previous curtain must not close a new one.
func (h *host) closeLocalCurtain(stop chan struct{}) {
	h.Lock()
	defer h.Unlock()
	if stop != nil && h.privacy.stop == stop {
		h.endPrivacy(false)
	}
}

func (h *host) grantPrivacy(enable bool) bool {
	h.Lock()
	defer h.Unlock()
	_, err := panelSwitch("privacy-allowed", &enable)
	if !enable {
		h.endPrivacy(true)
	} else if err == nil {
		h.privacy.allowed = true
	}
	return err == nil
}
func (h *host) privacyRequest(raw json.RawMessage) object {
	var req struct {
		Instance string `json:"_0"`
		Lease    string `json:"_1"`
		Mode     string `json:"_2"`
	}
	p := &h.privacy
	if json.Unmarshal(raw, &req) != nil || !equalID(h.instance, req.Instance) || len(req.Lease) != 36 || !p.allowed {
		return reject("请在电脑端 Sharkode 设置中打开「允许手机开启隐私屏」。")
	}
	switch req.Mode {
	case "off":
		h.endPrivacy(false)
		return h.privacyState()
	case "on":
		if p.stop != nil {
			return reject("隐私屏已开启，请刷新列表。")
		}
		stop := make(chan struct{})
		err := openCurtain(p.exitKey, stop, func() { h.closeLocalCurtain(stop) })
		if err != nil {
			return reject(err.Error())
		}
		p.stop = stop
		p.lease = req.Lease
	case "renew":
		// Compatibility heartbeat only. A lost phone must not expose the desktop.
		if p.stop == nil || !equalID(req.Lease, p.lease) {
			return reject("隐私屏已退出。")
		}
	default:
		return reject("无效操作。")
	}
	return h.privacyState()
}
