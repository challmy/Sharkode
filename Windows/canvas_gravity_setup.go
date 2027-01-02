package main

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

//go:embed CanvasGravity/canvas.cjs
var gravityScript []byte

//go:embed CanvasGravity/sidecar.json
var gravityManifest []byte

const gravityContinue = "canvas-gravity-continue"

type gravityPanel struct{ Enabled, Found, Installed, Ready bool }

func gravityPanelState() gravityPanel {
	s := gravityPanel{Enabled: sharingPreference(gravityContinue)}
	root := historyRoot()
	if root == nil {
		return s
	}
	defer root.Close()
	if st, e := root.Stat(filepath.Join(".gemini", "antigravity")); e == nil && st.IsDir() {
		s.Found = true
	}
	if f := historyOpen(root, filepath.Join(filepath.Dir(gravityInbox), "sidecar.json")); f != nil {
		s.Installed = true
		f.Close()
	}
	if f := historyOpen(root, filepath.Join(gravityInbox, "ready")); f != nil {
		st, e := f.Stat()
		f.Close()
		s.Ready = s.Installed && e == nil && time.Since(st.ModTime()).Abs() < 6*time.Second
	}
	return s
}

func installGravity() error {
	root := historyRoot()
	if root == nil {
		return errors.New("无法访问本机用户目录。")
	}
	defer root.Close()
	dir := ""
	for _, part := range []string{".gemini", "config", "sidecars", "sharkode-canvas"} {
		dir = filepath.Join(dir, part)
		if e := root.Mkdir(dir, 0700); e != nil && !os.IsExist(e) {
			return e
		}
		st, e := root.Lstat(dir)
		if e != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
			return errors.New("请检查 Antigravity 组件目录。")
		}
	}
	files := []struct {
		name string
		data []byte
	}{{"canvas.cjs", gravityScript}, {"sidecar.json", gravityManifest}}
	for _, f := range files {
		path := filepath.Join(dir, f.name)
		st, err := root.Lstat(path)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !st.Mode().IsRegular() || st.Size() > 65536 {
			return errors.New("组件路径不可用。")
		}
		old, err := root.ReadFile(path)
		if err != nil {
			return err
		}
		if !bytes.Equal(old, f.data) && !(f.name == "canvas.cjs" && fmt.Sprintf("%x", sha256.Sum256(old)) == "4ff80ac9071bb697440a6c6444aac39c7beac7ed2a1f5a1b0314677d1318e24a") {
			return errors.New("已有同名组件，未覆盖。请检查 sharkode-canvas 目录。")
		}
	}
	for _, f := range files {
		path := filepath.Join(dir, f.name)
		if old, e := root.ReadFile(path); e == nil && bytes.Equal(old, f.data) {
			continue
		}
		tmp := path + "." + uuid()
		if e := root.WriteFile(tmp, f.data, 0600); e != nil {
			return e
		}
		if e := root.Rename(tmp, path); e != nil {
			root.Remove(tmp)
			return e
		}
	}
	return nil
}
