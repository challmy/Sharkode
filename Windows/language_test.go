package main

import (
	"bytes"
	"html/template"
	"strings"
	"testing"
)

func TestPanelLanguages(t *testing.T) {
	tmpl, err := template.New("panel").Funcs(template.FuncMap{"tr": panelText}).Parse(page)
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range panelLanguages {
		state := map[string]any{"View": "settings", "Language": l.Code, "Languages": panelLanguages, "User": "<admin>", "Wake": "ac", "Allowed": true, "TemporaryMapping": true, "InitialMapping": false, "Lid": "睡眠"}
		var out bytes.Buffer
		if err := tmpl.Execute(&out, state); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), panelText(l.Code, "个性化")) || !strings.Contains(out.String(), `lang="`+l.Code+`"`) || !strings.Contains(out.String(), "&lt;admin&gt;") {
			t.Fatal(l.Code)
		}
		for _, item := range []string{`value="sky-audio"`, `value="online"`, `value="initial-mapping"`, `value="lid"`, `required name="confirmed"`} {
			if !strings.Contains(out.String(), item) {
				t.Fatal("missing power or mapping control", item)
			}
		}
		for key, translations := range interfaceCatalog {
			if translations[l.Code] == "" || strings.Count(translations[l.Code], "%@") != strings.Count(key, "%@") {
				t.Fatalf("%s: %s", l.Code, key)
			}
		}
	}
	if supportsLanguage("../") {
		t.Fatal("invalid language accepted")
	}
}

func TestMappingPreferenceDefaultAndOptOut(t *testing.T) {
	root := t.TempDir()
	for _, k := range []string{"HOME", "XDG_CONFIG_HOME", "AppData"} {
		t.Setenv(k, root)
	}
	for _, name := range []string{"temporary-mapping", "initial-mapping", "canvas-allowed", canvasExtra, canvasHistory, canvasCherry, canvasEditors, canvasACP, canvasACPWrite, canvasClaude, canvasChatWrite} {
		if !sharingPreference(name) {
			t.Fatal(name, "missing default")
		}
		off := false
		if _, err := panelSwitch(name, &off); err != nil {
			t.Fatal(err)
		}
		if sharingPreference(name) {
			t.Fatal(name, "ignored explicit opt-out")
		}
	}
}
