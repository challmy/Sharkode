package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestLocalCurtainConsent(t *testing.T) {
	for _, key := range []string{"HOME", "XDG_CONFIG_HOME", "APPDATA"} {
		t.Setenv(key, t.TempDir())
	}
	h := newHost(&testDesktop{})
	request := func(instance, lease, mode string) object {
		raw, _ := json.Marshal(object{"_0": instance, "_1": lease, "_2": mode})
		return h.handle(map[string]json.RawMessage{"privacyScreen": raw})
	}
	old := h.instance
	lease := uuid()
	if h.privacySettings().Allowed || request(old, lease, "on")["rejected"] == nil {
		t.Fatal("remote grant")
	}
	if !h.grantPrivacy(true) || !h.privacySettings().Allowed || h.instance != old {
		t.Fatal("online consent should preserve the current session")
	}
	h.setAllowed(false)
	if !h.grantPrivacy(true) {
		t.Fatal("local grant failed")
	}
	h.setAllowed(true)
	if !h.privacySettings().Allowed || request(old, lease, "on")["rejected"] == nil {
		t.Fatal("accepted prior sharing session")
	}
	if request(h.instance, lease, "renew")["rejected"] == nil {
		t.Fatal("renew created curtain")
	}
	// Simulate active native notice without blanking the test machine.
	stop := make(chan struct{})
	h.privacy.stop = stop
	h.privacy.lease = lease
	if request(h.instance, uuid(), "renew")["rejected"] == nil || request(h.instance, lease, "renew")["state"] == nil {
		t.Fatal("wrong lease")
	}
	h.setAllowed(false)
	select {
	case <-stop:
	default:
		t.Fatal("notice survived pause")
	}
	if h.privacySettings().Allowed {
		t.Fatal("grant survived pause")
	}
}

func TestCurtainExitSettings(t *testing.T) {
	dir := t.TempDir()
	for _, e := range []string{"HOME", "XDG_CONFIG_HOME", "AppData"} {
		t.Setenv(e, dir)
	}
	h := newHost(&testDesktop{})
	if key := h.privacySettings().ExitKey; key != "Esc" {
		t.Fatal(key)
	}
	if err := h.setPrivacyExitKey("Ctrl+Shift+P"); err != nil {
		t.Fatal(err)
	}
	h = newHost(&testDesktop{})
	if err := h.setPrivacyExitKey("no exit"); err == nil {
		t.Fatal("invalid key accepted")
	}
	raw := json.RawMessage(`{"privacyExitKey":"Esc"}`)
	read := h.handle(map[string]json.RawMessage{"windows": raw})["state"].(object)["_0"].(object)
	if read["privacyExitKey"] != "Ctrl+Shift+P" || read["privacyAllowed"] != false {
		t.Fatalf("unexpected settings %v", read)
	}
	h.grantPrivacy(true)
	h.privacy.stop = make(chan struct{})
	h.privacy.lease = uuid()
	if h.setPrivacyExitKey("Esc") == nil {
		t.Fatal("active exit key changed")
	}
	req, _ := json.Marshal(object{"_0": h.instance, "_1": h.privacy.lease, "_2": "off"})
	reply := h.handle(map[string]json.RawMessage{"privacyScreen": req})["state"].(object)["_0"].(object)
	if reply["privacyActive"] != false || reply["privacyExitKey"] != "Ctrl+Shift+P" {
		t.Fatal(reply)
	}
	h.setAllowed(false)
	if s := h.privacySettings(); s.ExitKey != "Ctrl+Shift+P" || s.Allowed {
		t.Fatal(s)
	}
	path, err := privacyExitPath()
	if err != nil || writeLocalSetting(path, "bad") != nil || readPrivacyExitKey() != "Esc" {
		t.Fatal("missing fallback")
	}
}

func TestCurtainExitKeys(t *testing.T) {
	now := time.Now()
	held := map[uintptr]bool{27: true}
	down := func(key uintptr) bool { return held[key] }
	k := curtainKeys{shortcut: "Esc"}
	if !k.exit(now, down) {
		t.Fatal("Esc")
	}
	k = curtainKeys{shortcut: "Shift+Esc"}
	if k.exit(now, down) {
		t.Fatal("plain Esc")
	}
	held[16] = true
	if !k.exit(now, down) {
		t.Fatal("shift")
	}
	for ch := 'A'; ch <= 'Z'; ch++ {
		k = curtainKeys{shortcut: "Ctrl+Shift+" + string(ch)}
		held = map[uintptr]bool{16: true, 17: true}
		if k.exit(now, down) {
			t.Fatal("modifiers alone")
		}
		held[uintptr(ch)] = true
		if !k.exit(now, down) {
			t.Fatal(k.shortcut)
		}
		held[18] = true
		if k.exit(now, down) {
			t.Fatal("extra modifier")
		}
	}
	held = map[uintptr]bool{27: true}
	if k.exit(now, down) || k.exit(now.Add(1999*time.Millisecond), down) {
		t.Fatal("early recovery")
	}
	held[27] = false
	k.exit(now.Add(2*time.Second), down)
	held[27] = true
	if k.exit(now.Add(3*time.Second), down) || !k.exit(now.Add(5*time.Second), down) {
		t.Fatal("recovery hold")
	}
}

func TestCurtainBadge(t *testing.T) {
	pixels, err := curtainBadge()
	if err != nil || len(pixels) != badgeWidth*badgeHeight {
		t.Fatal(err)
	}
	var white, green int
	for _, p := range pixels {
		if p >= 0xf0f0f0 {
			white++
		}
		if p == 0x34c759 {
			green++
		}
	}
	if white < 50 || green < 50 {
		t.Fatal("missing wordmark or sharing indicator", white, green)
	}
}

func TestPrivacyPanel(t *testing.T) {
	dir := t.TempDir()
	for _, e := range []string{"HOME", "XDG_CONFIG_HOME", "AppData"} {
		t.Setenv(e, dir)
	}
	h := newHost(&testDesktop{})
	server, err := localPanel(&profile{Username: "fixture"}, h)
	if err != nil {
		t.Fatal(err)
	}
	base, _ := url.Parse(server)
	client := &http.Client{Timeout: 4 * time.Second}
	submit := func(key string, code int) string {
		t.Helper()
		body := url.Values{"action": {"privacy-exit-key"}, "shortcut": {key}}
		r, err := http.NewRequest("POST", server, strings.NewReader(body.Encode()))
		if err != nil {
			t.Fatal(err)
		}
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.Header.Set("Origin", base.Scheme+"://"+base.Host)
		res, err := client.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		data, err := io.ReadAll(res.Body)
		if err != nil || res.StatusCode != code {
			t.Fatal(err, res.StatusCode)
		}
		return string(data)
	}
	page := submit("Ctrl+Shift+P", 200)
	if !strings.Contains(page, `value="Ctrl&#43;Shift&#43;P" selected`) && !strings.Contains(page, `value="Ctrl+Shift+P" selected`) {
		t.Fatal("selection missing")
	}
	if !strings.Contains(page, "长按 Esc") || h.privacySettings().Allowed {
		t.Fatal("unexpected consent")
	}
	submit("none", 409)
	if h.privacySettings().ExitKey != "Ctrl+Shift+P" {
		t.Fatal("invalid preference")
	}
	if page = submit("Esc", 200); strings.Contains(page, "长按 Esc") {
		t.Fatal("unexpected recovery prompt")
	}
}

func TestSharingDefaultsAndOptOut(t *testing.T) {
	for _, key := range []string{"HOME", "XDG_CONFIG_HOME", "APPDATA"} {
		t.Setenv(key, t.TempDir())
	}
	h := newHost(&testDesktop{})
	h.setAllowed(true)
	if s := h.privacySettings(); !s.Allowed || s.Active || !sharingPreference("temporary-mapping") {
		t.Fatal("sharing should allow private screen without activating the curtain or authorizing gateway changes")
	}
	first := make(chan struct{})
	h.privacy.stop, h.privacy.lease = first, uuid()
	h.closeLocalCurtain(first)
	if s := h.privacySettings(); !s.Allowed || s.Active || h.privacy.lease != "" {
		t.Fatal("exit changed permission or left curtain active")
	}
	select {
	case <-first:
	default:
		t.Fatal("native curtain still open")
	}
	next := make(chan struct{})
	h.privacy.stop, h.privacy.lease = next, uuid()
	h.closeLocalCurtain(first)
	if !h.privacySettings().Active {
		t.Fatal("stale callback closed new curtain")
	}
	h.closeLocalCurtain(next)
	if !h.privacySettings().Allowed {
		t.Fatal("second exit revoked permission")
	}
	h.setAllowed(false)
	h.setAllowed(true)
	if !h.privacySettings().Allowed {
		t.Fatal("session exit overwrote preference")
	}
	for _, next := range []bool{false, true} {
		if _, err := panelSwitch("temporary-mapping", &next); err != nil {
			t.Fatal(err)
		}
		if !h.grantPrivacy(next) {
			t.Fatal("failed to save")
		}
		h.setAllowed(false)
		if h.privacySettings().Allowed {
			t.Fatal("permission survived pause")
		}
		h = newHost(&testDesktop{})
		h.setAllowed(true)
		if h.privacySettings().Allowed != next || sharingPreference("temporary-mapping") != next {
			t.Fatal("preference lost across restart", next)
		}
	}
}
