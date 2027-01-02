package main

import (
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestWindowFilterPanel(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"HOME", "XDG_CONFIG_HOME", "AppData"} {
		t.Setenv(name, dir)
	}
	if pickerMode() != basicWindows {
		t.Fatal("smart filtering must be opt-in")
	}
	server, err := localPanel(nil, newHost(&testDesktop{}))
	if err != nil {
		t.Fatal(err)
	}
	base, _ := url.Parse(server)
	client := &http.Client{Timeout: 4 * time.Second}
	for _, value := range []string{"true", "false"} {
		body := url.Values{"action": {smartWindowFilter}, "enabled": {value}}
		req, err := http.NewRequest("POST", server, strings.NewReader(body.Encode()))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.Header.Set("Origin", base.Scheme+"://"+base.Host)
		res, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		page, err := io.ReadAll(res.Body)
		res.Body.Close()
		if err != nil || res.StatusCode != 200 || !strings.Contains(string(page), `aria-checked="`+value+`" name="action" value="smart-window-filter"`) {
			t.Fatalf("switch %s: HTTP %d, %v", value, res.StatusCode, err)
		}
		if (pickerMode() == smartWindows) != (value == "true") {
			t.Fatalf("switch %s not persisted", value)
		}
	}
}
