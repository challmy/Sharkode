package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestMain(m *testing.M) {
	if len(os.Args) == 2 && os.Args[1] == "--canvas-cherry-acp" {
		runCherryBridge(os.Stdin, os.Stdout)
		os.Exit(0)
	}
	// Child processes launched from test .exe copies run the existing ACP fixture
	// directly, without depending on shell scripts or -test.run arguments.
	if os.Getenv("SHARKODE_ACP_CATALOG_FIXTURE") == "1" {
		os.Setenv("CANVAS_FIXTURE", "1")
		TestACPFixture(nil)
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func isolateACPCatalogEnv(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	home := filepath.Join(root, "home")
	pathDir := filepath.Join(root, "bin")
	for _, dir := range []string{
		home,
		pathDir,
		filepath.Join(root, "roaming"),
		filepath.Join(root, "local"),
		filepath.Join(root, "pf"),
	} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("USERPROFILE", home)
	t.Setenv("HOME", home)
	t.Setenv("APPDATA", filepath.Join(root, "roaming"))
	t.Setenv("LOCALAPPDATA", filepath.Join(root, "local"))
	t.Setenv("ProgramFiles", filepath.Join(root, "pf"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(root, "xdg"))
	t.Setenv("PATH", pathDir)
	t.Setenv("KIMI_INSTALL_DIR", "")
	t.Setenv("GOOSE_BIN_DIR", "")
	return root
}

func writeACPCatalogFile(t *testing.T, path, content string) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0700); err != nil {
		t.Fatal(err)
	}
	return path
}

func writeACPCatalogPE(t *testing.T, path string) string {
	return writeACPCatalogFile(t, path, "MZ"+strings.Repeat("\x00", 58)+"\x40\x00\x00\x00PE"+strings.Repeat("\x00", 22))
}

func findCatalogProgram(programs []acpProgram, name string) (acpProgram, int) {
	count := 0
	var found acpProgram
	for _, p := range programs {
		if p.name == name {
			found = p
			count++
		}
	}
	return found, count
}

func TestACPCatalogTableIntegrity(t *testing.T) {
	seen := map[string]bool{}
	entries := acpCatalogEntries()
	if len(entries) < 14 {
		t.Fatalf("expected expanded catalog, got %d entries", len(entries))
	}
	for _, e := range entries {
		if e.name == "" || seen[e.name] {
			t.Fatalf("duplicate or empty provider name: %q", e.name)
		}
		seen[e.name] = true
		if len(e.args) == 0 && e.name != "Mistral Vibe" {
			t.Fatalf("%s: missing ACP arguments", e.name)
		}
		if len(e.pathExes) == 0 && e.install == nil && len(e.npm) == 0 {
			t.Fatalf("%s: no resolution source", e.name)
		}
		for _, exe := range e.pathExes {
			if !strings.HasSuffix(strings.ToLower(exe), ".exe") || strings.ContainsAny(exe, `/\`) {
				t.Fatalf("%s: unsafe PATH executable name %q", e.name, exe)
			}
		}
		for _, target := range e.npm {
			if target.pkg == "" || target.rel == "" || strings.Contains(target.rel, "..") || strings.HasPrefix(target.rel, "/") || strings.HasPrefix(target.rel, `\`) {
				t.Fatalf("%s: unsafe npm entry %#v", e.name, target)
			}
		}
	}
}

func TestACPCatalogNativeInstallDirs(t *testing.T) {
	isolateACPCatalogEnv(t)
	localAppData := os.Getenv("LOCALAPPDATA")
	home := os.Getenv("USERPROFILE")

	// Non-PE files at explicit install paths must never run.
	writeACPCatalogFile(t, filepath.Join(localAppData, "cursor-agent", "cursor-agent.exe"), "not a PE file")
	programs := acpPrograms()
	if _, count := findCatalogProgram(programs, "Cursor"); count != 0 {
		t.Fatalf("non-PE cursor-agent.exe accepted: %v", programs)
	}

	cursorExe := writeACPCatalogPE(t, filepath.Join(localAppData, "cursor-agent", "cursor-agent.exe"))
	kimiExe := writeACPCatalogPE(t, filepath.Join(home, ".kimi-code", "bin", "kimi.exe"))
	gooseExe := writeACPCatalogPE(t, filepath.Join(home, ".local", "bin", "goose.exe"))
	openExe := writeACPCatalogPE(t, filepath.Join(home, ".opencode", "bin", "opencode.exe"))

	programs = acpPrograms()
	wantNative := map[string]string{
		"Cursor":   cursorExe,
		"Kimi CLI": kimiExe,
		"Goose":    gooseExe,
		"OpenCode": openExe,
	}
	for name, exe := range wantNative {
		p, count := findCatalogProgram(programs, name)
		if count != 1 || p.path != exe || !reflect.DeepEqual(p.args, []string{"acp"}) {
			t.Fatalf("%s: got %+v count=%d, want path=%s args=[acp]", name, p, count, exe)
		}
	}

	// Official custom-install env overrides win over default locations, but UNC rejected.
	customKimi := writeACPCatalogPE(t, filepath.Join(t.TempDir(), "kimi custom", "bin", "kimi.exe"))
	t.Setenv("KIMI_INSTALL_DIR", filepath.Dir(filepath.Dir(customKimi)))
	if p, _ := findCatalogProgram(acpPrograms(), "Kimi CLI"); p.path != customKimi {
		t.Fatalf("KIMI_INSTALL_DIR override not preferred: %+v", p)
	}
	t.Setenv("KIMI_INSTALL_DIR", `\\server\share\kimi`)
	if p, _ := findCatalogProgram(acpPrograms(), "Kimi CLI"); p.path != kimiExe {
		t.Fatalf("UNC KIMI_INSTALL_DIR accepted: %+v", p)
	}

	customGooseDir := filepath.Join(t.TempDir(), "goose bin")
	customGoose := writeACPCatalogPE(t, filepath.Join(customGooseDir, "goose.exe"))
	t.Setenv("GOOSE_BIN_DIR", customGooseDir)
	if p, _ := findCatalogProgram(acpPrograms(), "Goose"); p.path != customGoose {
		t.Fatalf("GOOSE_BIN_DIR override not preferred: %+v", p)
	}
}

func TestACPCatalogNpmScriptsAndSecurity(t *testing.T) {
	t.Run("npm JS entry resolution via node", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		pathDir := os.Getenv("PATH")
		appData := os.Getenv("APPDATA")
		node := writeACPCatalogFile(t, filepath.Join(pathDir, "node.exe"), "fixture node")

		type wantEntry struct {
			rel  string
			name string
			args []string
		}
		specs := []wantEntry{
			{filepath.Join("@tencent-ai", "codebuddy-code", "bin", "codebuddy"), "CodeBuddy Code", []string{"--acp"}},
			{filepath.Join("@kilocode", "cli", "bin", "kilo"), "Kilo Code", []string{"acp"}},
			{filepath.Join("cline", "bin", "cline"), "Cline", []string{"--acp"}},
			{filepath.Join("@augmentcode", "auggie", "auggie-v2.mjs"), "Auggie", []string{"--acp"}},
			{filepath.Join("@qoder-ai", "qodercli", "bundle", "qodercli.js"), "Qoder", []string{"--acp"}},
			{filepath.Join("@moonshot-ai", "kimi-code", "dist", "main.mjs"), "Kimi CLI", []string{"acp"}},
			{filepath.Join("@github", "copilot", "npm-loader.js"), "GitHub Copilot", []string{"--acp", "--stdio"}},
		}
		want := map[string]acpProgram{}
		for _, s := range specs {
			entry := filepath.Join(appData, "npm", "node_modules", s.rel)
			content := "console.log('fixture')\n"
			if filepath.Ext(s.rel) == "" {
				content = "#!/usr/bin/env node\n" + content
			}
			writeACPCatalogFile(t, entry, content)
			args := append([]string{entry}, s.args...)
			want[s.name] = acpProgram{s.name, node, args}
		}
		programs := acpPrograms()
		if len(programs) != len(want) {
			t.Fatalf("got %d programs, want %d: %+v", len(programs), len(want), programs)
		}
		for name, w := range want {
			got, count := findCatalogProgram(programs, name)
			if count != 1 || got.path != w.path || !reflect.DeepEqual(got.args, w.args) {
				t.Fatalf("%s: got %+v count=%d, want %+v", name, got, count, w)
			}
		}
	})

	t.Run("shell shims and unsafe entries rejected", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		pathDir := os.Getenv("PATH")
		appData := os.Getenv("APPDATA")
		for _, cmd := range []string{"cursor-agent.cmd", "kimi.cmd", "copilot.cmd", "goose.cmd", "codebuddy.cmd", "qwen.cmd", "kilo.cmd"} {
			writeACPCatalogFile(t, filepath.Join(pathDir, cmd), "@echo off\r\n")
		}
		if programs := acpPrograms(); len(programs) != 0 {
			t.Fatalf(".cmd shims accepted: %+v", programs)
		}

		// Extensionless npm entry for Cline with a POSIX shell shebang must not run via node.
		writeACPCatalogFile(t, filepath.Join(appData, "npm", "node_modules", "cline", "bin", "cline"), "#!/bin/sh\necho nope\n")
		// .mjs entry for Auggie with PE MZ header content must be rejected.
		writeACPCatalogFile(t, filepath.Join(appData, "npm", "node_modules", "@augmentcode", "auggie", "auggie-v2.mjs"), "MZ\x00\x00binary")
		// .js entry for Qoder that is actually a directory must be rejected (Lstat non-regular).
		if err := os.MkdirAll(filepath.Join(appData, "npm", "node_modules", "@qoder-ai", "qodercli", "bundle", "qodercli.js"), 0700); err != nil {
			t.Fatal(err)
		}
		// node.exe is present on PATH, so only entry validation can reject the three entries above.
		writeACPCatalogFile(t, filepath.Join(pathDir, "node.exe"), "fixture")
		if programs := acpPrograms(); len(programs) != 0 {
			t.Fatalf("unsafe npm entries accepted: %+v", programs)
		}
	})

	t.Run("node fallback under ProgramFiles", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		appData := os.Getenv("APPDATA")
		pf := os.Getenv("ProgramFiles")
		entry := writeACPCatalogFile(t, filepath.Join(appData, "npm", "node_modules", "@qoder-ai", "qodercli", "bundle", "qodercli.js"), "console.log('qoder')\n")
		// PATH has no node.exe yet.
		if programs := acpPrograms(); len(programs) != 0 {
			t.Fatalf("resolved npm entry without node.exe: %+v", programs)
		}
		node := writeACPCatalogPE(t, filepath.Join(pf, "nodejs", "node.exe"))
		p, count := findCatalogProgram(acpPrograms(), "Qoder")
		if count != 1 || p.path != node || !reflect.DeepEqual(p.args, []string{entry, "--acp"}) {
			t.Fatalf("ProgramFiles node fallback failed: %+v", p)
		}
	})

	t.Run("UNC APPDATA ignored", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		t.Setenv("APPDATA", `\\server\share`)
		pathDir := os.Getenv("PATH")
		writeACPCatalogFile(t, filepath.Join(pathDir, "node.exe"), "fixture")
		if programs := acpPrograms(); len(programs) != 0 {
			t.Fatalf("UNC APPDATA accepted: %+v", programs)
		}
	})
}

func TestACPCatalogOpenCodeNpmAndAliasPrecedence(t *testing.T) {
	t.Run("OpenCode npm native exe and placeholder guard", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		pathDir := os.Getenv("PATH")
		appData := os.Getenv("APPDATA")
		writeACPCatalogFile(t, filepath.Join(pathDir, "node.exe"), "fixture")
		npmExePath := filepath.Join(appData, "npm", "node_modules", "opencode-ai", "bin", "opencode.exe")
		writeACPCatalogFile(t, npmExePath, "echo \"Error: opencode-ai's postinstall script was not run.\" >&2\n")
		if programs := acpPrograms(); len(programs) != 0 {
			t.Fatalf("postinstall shell placeholder accepted: %+v", programs)
		}

		writeACPCatalogPE(t, npmExePath)
		p, count := findCatalogProgram(acpPrograms(), "OpenCode")
		if count != 1 || p.path != npmExePath || !reflect.DeepEqual(p.args, []string{"acp"}) {
			t.Fatalf("OpenCode native npm exe not used directly: %+v", p)
		}

		// Platform optionalDependency path works even if postinstall did not copy into opencode-ai.
		if err := os.Remove(npmExePath); err != nil {
			t.Fatal(err)
		}
		platformExe := writeACPCatalogPE(t, filepath.Join(appData, "npm", "node_modules", openCodeEntries(runtime.GOARCH)[4].pkg, "bin", "opencode.exe"))
		if p, count := findCatalogProgram(acpPrograms(), "OpenCode"); count != 1 || p.path != platformExe {
			t.Fatalf("OpenCode platform package path missed: %+v count=%d", p, count)
		}
	})

	t.Run("native PATH precedence and Antigravity alias dedup", func(t *testing.T) {
		isolateACPCatalogEnv(t)
		pathDir := os.Getenv("PATH")
		antigravityExe := writeACPCatalogFile(t, filepath.Join(pathDir, "antigravity.exe"), "fixture")
		p, count := findCatalogProgram(acpPrograms(), "Antigravity ACP")
		if count != 1 || p.path != antigravityExe || !reflect.DeepEqual(p.args, []string{"acp", "--process-per-session"}) {
			t.Fatalf("antigravity.exe alias missed: %+v", p)
		}

		agyExe := writeACPCatalogFile(t, filepath.Join(pathDir, "agy.exe"), "fixture")
		p, count = findCatalogProgram(acpPrograms(), "Antigravity ACP")
		if count != 1 || p.path != agyExe {
			t.Fatalf("agy.exe priority/dedup broken: %+v count=%d", p, count)
		}

		qwenExe := writeACPCatalogFile(t, filepath.Join(pathDir, "qwen.exe"), "fixture")
		writeACPCatalogFile(t, filepath.Join(os.Getenv("APPDATA"), "npm", "node_modules", "@qwen-code", "qwen-code", "cli-entry.js"), "console.log('qwen')\n")
		writeACPCatalogFile(t, filepath.Join(pathDir, "node.exe"), "fixture")
		p, count = findCatalogProgram(acpPrograms(), "Qwen Code")
		if count != 1 || p.path != qwenExe {
			t.Fatalf("native qwen.exe precedence broken: %+v count=%d", p, count)
		}
	})
}

func TestACPCatalogScriptEntryValidation(t *testing.T) {
	isolateACPCatalogEnv(t)
	base := t.TempDir()
	cases := []struct {
		name, file, content string
		want                bool
	}{
		{"plain js", "entry.js", "console.log(1)\n", true},
		{"esm mjs", "entry.mjs", "export {}\n", true},
		{"commonjs cjs", "entry.cjs", "module.exports = 1\n", true},
		{"extensionless env node", "bin-kilo", "#!/usr/bin/env node\nrequire('fs')\n", true},
		{"extensionless direct node", "bin-codebuddy", "#!/usr/bin/node\n", true},
		{"cmd extension", "entry.cmd", "#!/usr/bin/env node\n", false},
		{"ps1 extension", "entry.ps1", "#!/usr/bin/env node\n", false},
		{"bat extension", "entry.bat", "#!/usr/bin/env node\n", false},
		{"exe extension script", "entry.exe", "#!/usr/bin/env node\n", false},
		{"empty file", "empty.js", "", false},
		{"PE masquerading as js", "fake.js", "MZ\x90\x00\x00\x00", false},
		{"NUL bytes in header", "nul.js", "var a = \x00b;\n", false},
		{"shell shebang extensionless", "sh-bin", "#!/bin/sh\nexec node \"$@\"\n", false},
		{"bash shebang extensionless", "bash-bin", "#!/usr/bin/env bash\nnode x\n", false},
		{"no shebang extensionless", "plain-bin", "console.log('no shebang')\n", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			path := writeACPCatalogFile(t, filepath.Join(base, tc.file), tc.content)
			if got := validACPScriptEntry(path); got != tc.want {
				t.Fatalf("validACPScriptEntry(%s) = %v, want %v", tc.file, got, tc.want)
			}
		})
	}
}

func TestACPCatalogWindowsEndToEnd(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("native PE fixture requires Windows")
	}
	isolateACPCatalogEnv(t)
	t.Setenv("SHARKODE_ACP_CATALOG_FIXTURE", "1")

	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	// Install fixture executables ONLY in official non-PATH install directories.
	cursorPath := filepath.Join(os.Getenv("LOCALAPPDATA"), "cursor-agent", "cursor-agent.exe")
	kimiPath := filepath.Join(os.Getenv("USERPROFILE"), ".kimi-code", "bin", "kimi.exe")
	for _, dst := range []string{cursorPath, kimiPath} {
		data, err := os.ReadFile(exe)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(dst, data, 0700); err != nil {
			t.Fatal(err)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*1e9)
	defer cancel()
	rawList := []byte(`{"_0":{"op":"list","chatOptions":"includeWindows"}}`)
	pageOf := func(resp object) object { return co(co(co(resp["state"])["_0"])["agentPage"]) }

	// 1. Default-off consent: without enabling ACP sharing, new providers must not appear.
	hOff := newHost(&extraDesktop{})
	pageOff := pageOf(hOff.canvasRPC(ctx, rawList, nil))
	for _, row := range pageOff["threads"].([]object) {
		if row["provider"] == "Cursor" || row["provider"] == "Kimi CLI" {
			t.Fatalf("new ACP provider listed while sharing is disabled: %v", row)
		}
	}

	// 2. Enable ACP read toggle; both non-PATH tools are discovered and merged into list.
	on := true
	if _, err := panelSwitch(canvasACP, &on); err != nil {
		t.Fatal(err)
	}
	h := newHost(&extraDesktop{})
	h.canvas.ensureEpoch(h.instance)
	page := pageOf(h.canvasRPC(ctx, rawList, nil))
	if page == nil {
		t.Fatalf("list rejected: %v", h.canvasRPC(ctx, rawList, nil))
	}
	var cursorID string
	var cursorRoom acpRoom
	foundKimi := false
	for _, row := range page["threads"].([]object) {
		id := cs(row["id"])
		switch row["provider"] {
		case "Cursor":
			cursorID = id
			cursorRoom = h.canvas.acpRooms[id]
		case "Kimi CLI":
			foundKimi = true
		}
	}
	if cursorID == "" || !foundKimi {
		t.Fatalf("expected Cursor and Kimi CLI in list, got page=%v", page)
	}

	// 3. History read over real stdio pipes from discovered Cursor room.
	readRaw, _ := json.Marshal(object{"_0": object{"op": "read", "session": h.instance, "thread": cursorID}})
	readPage := pageOf(h.canvasRPC(ctx, readRaw, nil))
	if readPage == nil {
		t.Fatal("Cursor history read rejected after enabling ACP sharing")
	}
	texts := []string{}
	for _, l := range readPage["lines"].([]object) {
		texts = append(texts, cs(l["text"]))
	}
	joined := strings.Join(texts, "|")
	if !strings.Contains(joined, "question") || !strings.Contains(joined, "reply") {
		t.Fatalf("unexpected replay lines: %v", texts)
	}

	// 4. Full interactive turn + phone-side permission approval on Cursor room.
	onOff := true
	panelSwitch(canvasACPWrite, &onOff)
	testACPTurn(t, cursorID, cursorRoom, true)

	// 5. Revoking ACP sharing blocks access again immediately.
	off := false
	panelSwitch(canvasACP, &off)
	if pageOf(h.canvasRPC(ctx, readRaw, nil)) != nil {
		t.Fatal("ACP history still readable after revoking sharing")
	}
}

func TestOpenCodeScopedFallback(t *testing.T) {
	isolateACPCatalogEnv(t)
	base := filepath.Join(os.Getenv("APPDATA"), "npm", "node_modules")
	old := writeACPCatalogPE(t, filepath.Join(base, "opencode-ai", "bin", "opencode.exe"))
	scoped := filepath.Join(base, "@opencode", "cli", "bin", "opencode.exe")
	check := func(want string) {
		t.Helper()
		p, n := findCatalogProgram(acpPrograms(), "OpenCode")
		if n != 1 || p.path != want || strings.Join(p.args, " ") != "acp" {
			t.Fatal(p, n)
		}
	}
	writeACPCatalogFile(t, scoped, "MZnot-a-valid-file")
	check(old)
	platform := writeACPCatalogPE(t, filepath.Join(base, openCodeEntries(runtime.GOARCH)[1].pkg, "bin", "opencode.exe"))
	check(platform)
	writeACPCatalogPE(t, scoped)
	check(scoped)
	check(writeACPCatalogPE(t, filepath.Join(os.Getenv("PATH"), "opencode.exe")))
}

func TestOpenCodeOfficialBinary(t *testing.T) {
	exe := os.Getenv("SHARKODE_QA_OPENCODE_PE")
	if exe == "" {
		t.Skip("supply an official Windows executable")
	}
	isolateACPCatalogEnv(t)
	dest := filepath.Join(os.Getenv("APPDATA"), "npm", "node_modules", "@opencode", "cli", "bin", "opencode.exe")
	if e := os.MkdirAll(filepath.Dir(dest), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.Link(exe, dest); e != nil {
		t.Fatal(e)
	}
	p, n := findCatalogProgram(acpPrograms(), "OpenCode")
	if n != 1 || p.path != dest || strings.Join(p.args, " ") != "acp" {
		t.Fatal(n, p)
	}
}
func TestOpenCodeLocalSession(t *testing.T) {
	exe := os.Getenv("SHARKODE_QA_OPENCODE_NATIVE")
	if exe == "" {
		t.Skip("supply the local OpenCode executable")
	}
	home := t.TempDir()
	for _, k := range []string{"HOME", "USERPROFILE", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "APPDATA", "LOCALAPPDATA"} {
		t.Setenv(k, home)
	}
	t.Setenv("OPENCODE_DISABLE_AUTOUPDATE", "true")
	t.Setenv("OPENCODE_DISABLE_MODELS_FETCH", "true")
	p := acpProgram{"OpenCode", exe, []string{"acp"}}
	ctx := context.Background()
	var id string
	err := p.read(ctx, func(pipe *acpReadPipe, load bool) error {
		r, e := pipe.call("session/new", object{"cwd": home, "mcpServers": []any{}}, nil)
		id = cs(r["sessionId"])
		return e
	})
	if err != nil || id == "" {
		t.Fatal("new", err)
	}
	rooms, err := p.list(ctx)
	if err != nil || len(rooms) != 1 {
		t.Fatal("list", len(rooms), err)
	}
	for _, r := range rooms {
		if r.native != id || !r.load {
			t.Fatal("room mismatch", r.load)
		}
		err = p.read(ctx, func(pipe *acpReadPipe, load bool) error { _, e := r.replay(pipe); return e })
		if err != nil {
			t.Fatal("reload", err)
		}
	}
}

func TestOpenCodeCanvasRPC(t *testing.T) {
	exe := os.Getenv("SHARKODE_QA_OPENCODE_NATIVE")
	if exe == "" {
		t.Skip("supply the local OpenCode executable")
	}
	home := isolateACPCatalogEnv(t)
	t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
	t.Setenv("XDG_DATA_HOME", filepath.Join(home, "data"))
	t.Setenv("XDG_STATE_HOME", filepath.Join(home, "state"))
	t.Setenv("OPENCODE_DISABLE_AUTOUPDATE", "true")
	t.Setenv("OPENCODE_DISABLE_MODELS_FETCH", "true")
	localOpenCodeProvider(t, home)
	bin := filepath.Join(os.Getenv("PATH"), "opencode.exe")
	if e := os.Link(exe, bin); e != nil {
		t.Fatal(e)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.registerWorkspace(object{"cwd": home}, object{})
	on := true
	for _, flag := range []string{"canvas-allowed", canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(flag, &on); e != nil {
			t.Fatal(e)
		}
	}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		r := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(r["state"])["_0"])["agentPage"])
	}
	c.call = func(string, object) (object, error) { return object{"data": []any{}}, nil }
	started := time.Now()
	page := run(canvasRequest{Op: "list", ChatOptions: "includeWindows", ProgressiveList: true})
	first := time.Since(started)
	cursor := cs(page["cursor"])
	if !strings.HasPrefix(cursor, "acp-page/") {
		t.Fatal("missing progressive cursor")
	}
	page = run(canvasRequest{Op: "list", Cursor: cursor})
	t.Log("first page", first, "including OpenCode", time.Since(started))
	if run(canvasRequest{Op: "list", Cursor: cursor}) != nil {
		t.Fatal("replayed cursor")
	}
	if !reflect.DeepEqual(page["providers"], []string{"Codex", "OpenCode"}) {
		t.Fatal("providers", page["providers"], page["detected"])
	}
	q := canvasRequest{Op: "create", Provider: "OpenCode", Workspace: canvasKey("project/" + home)}
	created := co(run(q)["thread"])
	id := cs(created["id"])
	if !strings.HasPrefix(id, "acp/") {
		t.Fatal("failed to create")
	}
	if run(canvasRequest{Op: "read", Thread: id})["thread"] == nil {
		t.Fatal("read")
	}
	page = run(canvasRequest{Op: "list", ChatOptions: "includeWindows"})
	if _, ok := c.acpRooms[id]; !ok {
		t.Fatal("missing after refresh", page["detected"])
	}
	verifyOpenCodeMessages(t, run, q, id, c)
	on = false
	panelSwitch(canvasACPWrite, &on)
	if run(q) != nil {
		t.Fatal("revoked create")
	}
}

func TestAgyDefaultLocation(t *testing.T) {
	isolateACPCatalogEnv(t)
	dst := filepath.Join(os.Getenv("LOCALAPPDATA"), "agy", "bin", "agy.exe")
	if source := os.Getenv("SHARKODE_QA_AGY_PE"); source != "" {
		if e := os.MkdirAll(filepath.Dir(dst), 0700); e != nil {
			t.Fatal(e)
		}
		if e := os.Link(source, dst); e != nil {
			t.Fatal(e)
		}
	} else {
		writeACPCatalogPE(t, dst)
	}
	p, n := findCatalogProgram(acpPrograms(), "Antigravity ACP")
	if n != 1 || p.path != dst || !reflect.DeepEqual(p.args, []string{"acp", "--process-per-session"}) {
		t.Fatal(p, n)
	}
}

func TestAgyLogin(t *testing.T) {
	exe := os.Getenv("SHARKODE_QA_AGY_NATIVE")
	if exe == "" {
		t.Skip("requires official agy binary")
	}
	root := isolateACPCatalogEnv(t)
	t.Setenv("TMPDIR", root)
	p := acpProgram{"Antigravity ACP", exe, []string{"acp", "--process-per-session", "--disable-telemetry"}}
	var c canvasClient
	page := object{}
	rows := c.scanACP(context.Background(), page, []acpProgram{p})
	hints := page["detected"].([]string)
	if len(rows) != 0 || len(hints) != 1 || !strings.Contains(hints[0], "运行 agy") || len(c.acpProviders) > 0 {
		t.Fatal(rows, hints)
	}
}
