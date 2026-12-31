package main

import (
	_ "embed"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// The same catalog ships with both native apps.
//
//go:embed Localization/Localizable.xcstrings
var catalogData []byte

var panelLanguages = []struct{ Code, Name string }{
	{"zh-Hans", "简体中文"}, {"en", "English"}, {"ja", "日本語"},
	{"ko", "한국어"}, {"zh-Hant", "繁體中文"}, {"es", "Español"},
}

var interfaceCatalog = func() map[string]map[string]string {
	var file struct {
		Strings map[string]struct {
			Localizations map[string]struct{ StringUnit struct{ Value string } }
		}
	}
	if err := json.Unmarshal(catalogData, &file); err != nil {
		panic(err)
	}
	out := make(map[string]map[string]string)
	for key, entry := range file.Strings {
		out[key] = make(map[string]string)
		for language, text := range entry.Localizations {
			out[key][language] = text.StringUnit.Value
		}
	}
	return out
}()

func panelText(language, key string, args ...string) string {
	value := interfaceCatalog[key][language]
	if value == "" {
		value = key
	}
	if len(args) == 1 {
		return strings.Replace(value, "%@", args[0], 1)
	}
	return value
}

func supportsLanguage(code string) bool {
	for _, item := range panelLanguages {
		if item.Code == code {
			return true
		}
	}
	return false
}

func languageFile() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "PulseLink", "interface-language"), nil
}

func readLanguage() string {
	path, err := languageFile()
	if err == nil {
		data, err := os.ReadFile(path)
		if err == nil && supportsLanguage(string(data)) {
			return string(data)
		}
	}
	return "zh-Hans"
}

func writeLanguage(code string) error {
	path, err := languageFile()
	if err != nil {
		return err
	}
	return writeLocalSetting(path, code)
}
func writeLocalSetting(path, code string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	temp, err := os.CreateTemp(filepath.Dir(path), ".language-*")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	_, err = temp.WriteString(code)
	closeErr := temp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(temp.Name(), path)
}

func sharkAnimationSetting(value *bool) (bool, error) {
	return panelSwitch("shark-animation", value)
}
func keepRunningSetting(value *bool) (bool, error) {
	return panelSwitch("keep-running", value)
}
func panelSwitch(name string, value *bool) (bool, error) {
	path, e := languageFile()
	if e != nil {
		return true, e
	}
	path = filepath.Join(filepath.Dir(path), name)
	if value == nil {
		b, e := os.ReadFile(path)
		if os.IsNotExist(e) {
			if name == canvasExtra || name == canvasACPWrite || name == canvasACP || name == canvasClaude || name == canvasHistory {
				return false, nil
			}
			// Only a missing setting inherits the default.
			return true, nil
		}
		if e != nil {
			return false, e
		}
		return string(b) == "on", nil
	}
	text := "off"
	if *value {
		text = "on"
	}
	return *value, writeLocalSetting(path, text)
}

// A missing preference uses the product default. Never grant access on a read error.
func sharingPreference(name string) bool {
	enabled, err := panelSwitch(name, nil)
	return err == nil && enabled
}

// Keep the proposed setting separate from the effective permission. Only a
// local decision can grant access; an unreadable file never implies consent.
func canvasConsentPending() bool {
	path, err := languageFile()
	if err != nil {
		return false
	}
	_, err = os.Lstat(filepath.Join(filepath.Dir(path), canvasExtra))
	return os.IsNotExist(err)
}
