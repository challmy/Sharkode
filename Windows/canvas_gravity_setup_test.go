package main

import (
	"bytes"
	"html/template"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestGravitySetup(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"APPDATA", "HOME", "USERPROFILE", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	if err := os.MkdirAll(filepath.Join(home, ".gemini", "antigravity"), 0700); err != nil {
		t.Fatal(err)
	}
	render := func(expected string) {
		tmpl := template.Must(template.New("panel").Funcs(template.FuncMap{"tr": panelText}).Parse(page))
		var buf bytes.Buffer
		state := map[string]any{"View": "settings", "User": "local", "Allowed": true, "CanvasAllowed": true, "CanvasExtra": true, "CanvasHistory": true, "CanvasACP": true, "CanvasACPWrite": true, "Gravity": gravityPanelState(), "Language": "zh-Hans", "Wake": "ac", "Lid": "睡眠"}
		if err := tmpl.Execute(&buf, state); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(buf.String(), expected) || strings.Count(buf.String(), `id="gravity-setup"`) != 1 {
			t.Fatal("missing", expected)
		}
	}
	render("允许并接入")
	for i := 0; i < 2; i++ {
		if e := installGravity(); e != nil {
			t.Fatal(e)
		}
	}
	render("待启用")
	inbox := filepath.Join(home, gravityInbox)
	if err := os.MkdirAll(inbox, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(inbox, "ready"), []byte("1"), 0600); err != nil {
		t.Fatal(err)
	}
	render("可续聊")
	off := false
	if _, e := panelSwitch(gravityContinue, &off); e != nil {
		t.Fatal(e)
	}
	render("仅查看")
	path := filepath.Join(filepath.Dir(inbox), "canvas.cjs")
	if e := os.WriteFile(path, []byte("external"), 0600); e != nil {
		t.Fatal(e)
	}
	if installGravity() == nil {
		t.Fatal("foreign content overwritten")
	}
	if b, _ := os.ReadFile(path); string(b) != "external" {
		t.Fatal("modified unrelated file")
	}
}
