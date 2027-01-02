package main

import (
	"bytes"
	"encoding/binary"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// Windows ACP catalog. Provider names and ACP arguments mirror the macOS ACP
// catalog, and additional native adapters require an explicitly installed Windows executable.
// Only verified local .exe files or Node entry scripts are launched; shell
// shims (.cmd/.bat/.ps1) are never executed.

type acpNpmEntry struct {
	pkg       string // package directory under <APPDATA>/npm/node_modules
	rel       string // package.json bin target, relative to the package root
	nativeExe bool   // rel is a native PE .exe (run directly, not through node.exe)
}

type acpCatalogEntry struct {
	name     string
	pathExes []string                         // exact .exe names looked up on PATH, in order
	install  func(env acpCatalogEnv) []string // verified user install-dir .exe paths outside PATH
	npm      []acpNpmEntry                    // npm global package fallbacks, in priority order
	args     []string                         // ACP launch arguments
}

type acpCatalogEnv struct {
	home         string
	appData      string
	localAppData string
	programFiles string
	kimiInstall  string
	gooseBinDir  string
}

func currentACPCatalogEnv() acpCatalogEnv {
	home, _ := os.UserHomeDir()
	return acpCatalogEnv{
		home:         home,
		appData:      os.Getenv("APPDATA"),
		localAppData: os.Getenv("LOCALAPPDATA"),
		programFiles: os.Getenv("ProgramFiles"),
		kimiInstall:  os.Getenv("KIMI_INSTALL_DIR"),
		gooseBinDir:  os.Getenv("GOOSE_BIN_DIR"),
	}
}

func acpCatalogEntries() []acpCatalogEntry {
	joinHome := func(env acpCatalogEnv, parts ...string) string {
		if env.home == "" {
			return ""
		}
		return filepath.Join(append([]string{env.home}, parts...)...)
	}
	return []acpCatalogEntry{
		{
			name:     "DeepSeek Harness",
			pathExes: []string{"dsh.exe"},
			install: func(env acpCatalogEnv) []string {
				return []string{joinHome(env, ".local", "bin", "dsh.exe")}
			},
			npm:  []acpNpmEntry{{pkg: "@deepseek-ai/dsh", rel: "lib/bin.js"}},
			args: []string{"--profile", "acp"},
		},
		{
			name:     "Antigravity ACP",
			pathExes: []string{"agy.exe", "antigravity.exe"},
			install: func(env acpCatalogEnv) []string {
				if !localClaudePath(env.localAppData) {
					return nil
				}
				return []string{filepath.Join(env.localAppData, "agy", "bin", "agy.exe")}
			},
			args: []string{"acp", "--process-per-session"},
		},
		{
			name:     "OpenCode",
			pathExes: []string{"opencode.exe"},
			install: func(env acpCatalogEnv) []string {
				return []string{joinHome(env, ".opencode", "bin", "opencode.exe")}
			},
			// V2 uses a scoped package. Both versions ship a placeholder before postinstall.
			npm:  openCodeEntries(runtime.GOARCH),
			args: []string{"acp"},
		},
		{
			name:     "Gemini CLI",
			pathExes: []string{"gemini.exe"},
			npm:      []acpNpmEntry{{pkg: "@google/gemini-cli", rel: "bundle/gemini.js"}},
			args:     []string{"--acp"},
		},
		{
			name:     "Qwen Code",
			pathExes: []string{"qwen.exe"},
			npm:      []acpNpmEntry{{pkg: "@qwen-code/qwen-code", rel: "cli-entry.js"}},
			args:     []string{"--acp"},
		},
		{
			name:     "GitHub Copilot",
			pathExes: []string{"copilot.exe"},
			npm:      []acpNpmEntry{{pkg: "@github/copilot", rel: "npm-loader.js"}},
			args:     []string{"--acp", "--stdio"},
		},
		{
			name:     "Cursor",
			pathExes: []string{"cursor-agent.exe"},
			install: func(env acpCatalogEnv) []string {
				out := []string{}
				if env.localAppData != "" {
					out = append(out, filepath.Join(env.localAppData, "cursor-agent", "cursor-agent.exe"))
				}
				out = append(out,
					joinHome(env, ".local", "bin", "cursor-agent.exe"),
					joinHome(env, ".cursor", "bin", "cursor-agent.exe"),
				)
				return out
			},
			args: []string{"acp"},
		},
		{
			name:     "CodeBuddy Code",
			pathExes: []string{"codebuddy.exe"},
			npm:      []acpNpmEntry{{pkg: "@tencent-ai/codebuddy-code", rel: "bin/codebuddy"}},
			args:     []string{"--acp"},
		},
		{
			name:     "Kimi CLI",
			pathExes: []string{"kimi.exe"},
			install: func(env acpCatalogEnv) []string {
				out := []string{}
				if env.kimiInstall != "" && localClaudePath(env.kimiInstall) {
					out = append(out, filepath.Join(env.kimiInstall, "bin", "kimi.exe"))
				}
				out = append(out,
					joinHome(env, ".kimi-code", "bin", "kimi.exe"),
					joinHome(env, ".local", "bin", "kimi.exe"),
				)
				return out
			},
			npm:  []acpNpmEntry{{pkg: "@moonshot-ai/kimi-code", rel: "dist/main.mjs"}},
			args: []string{"acp"},
		},
		{
			name:     "Cline",
			pathExes: []string{"cline.exe"},
			npm:      []acpNpmEntry{{pkg: "cline", rel: "bin/cline"}},
			args:     []string{"--acp"},
		},
		{
			name:     "Auggie",
			pathExes: []string{"auggie.exe"},
			npm:      []acpNpmEntry{{pkg: "@augmentcode/auggie", rel: "auggie-v2.mjs"}},
			args:     []string{"--acp"},
		},
		{
			name:     "Kilo Code",
			pathExes: []string{"kilo.exe"},
			npm:      []acpNpmEntry{{pkg: "@kilocode/cli", rel: "bin/kilo"}},
			args:     []string{"acp"},
		},
		{
			name:     "Goose",
			pathExes: []string{"goose.exe"},
			install: func(env acpCatalogEnv) []string {
				out := []string{}
				if env.gooseBinDir != "" && localClaudePath(env.gooseBinDir) {
					out = append(out, filepath.Join(env.gooseBinDir, "goose.exe"))
				}
				out = append(out,
					joinHome(env, ".local", "bin", "goose.exe"),
					joinHome(env, "goose", "goose.exe"),
				)
				return out
			},
			args: []string{"acp"},
		},
		{
			name:     "Qoder",
			pathExes: []string{"qodercli.exe"},
			npm:      []acpNpmEntry{{pkg: "@qoder-ai/qodercli", rel: "bundle/qodercli.js"}},
			args:     []string{"--acp"},
		},
		{name: "Kiro", pathExes: []string{"kiro-cli.exe"}, args: []string{"acp"}},
		{name: "Mistral Vibe", pathExes: []string{"vibe-acp.exe"}},
		{name: "Junie", pathExes: []string{"junie.exe"}, args: []string{"--acp=true"}},
		{name: "Devin", pathExes: []string{"devin.exe"}, args: []string{"acp"}},
		{name: "Muse", pathExes: []string{"muse.exe"}, args: []string{"acp"}},
		{name: "Factory Droid", pathExes: []string{"droid.exe"}, args: []string{"exec", "--output-format", "acp-daemon"}},
	}
}

func openCodeEntries(arch string) []acpNpmEntry {
	var result []acpNpmEntry
	if arch == "amd64" {
		arch = "x64"
	}
	for _, pair := range [][2]string{{"@opencode/cli", "@opencode/cli-windows-"}, {"opencode-ai", "opencode-windows-"}} {
		result = append(result, acpNpmEntry{pair[0], "bin/opencode.exe", true})
		platform := pair[1] + arch
		for _, pkg := range []string{platform, pair[0] + "/node_modules/" + platform} {
			result = append(result, acpNpmEntry{pkg, "bin/opencode.exe", true})
		}
	}
	return result
}
func acpCatalogPrograms() []acpProgram {
	env := currentACPCatalogEnv()
	entries := acpCatalogEntries()
	programs := make([]acpProgram, 0, len(entries))
	seenName := map[string]bool{}
	for _, entry := range entries {
		if entry.name == "" || seenName[entry.name] {
			continue
		}
		if entry.name == "DeepSeek Harness" {
			if exe := harnessExe(); exe != "" {
				programs = append(programs, harnessCommand(exe, entry.args...))
				seenName[entry.name] = true
				continue
			}
		}
		p, ok := entry.resolve(env)
		if !ok {
			continue
		}
		seenName[entry.name] = true
		programs = append(programs, p)
	}
	return programs
}

func (entry acpCatalogEntry) resolve(env acpCatalogEnv) (acpProgram, bool) {
	// 1. Exact .exe on PATH (LookPath only resolves PATHEXT when there is no
	// extension, so passing a .exe name never resolves .cmd/.bat shims).
	for _, exe := range entry.pathExes {
		if filepath.Ext(exe) != ".exe" {
			continue
		}
		if path, err := exec.LookPath(exe); err == nil {
			if st, e := os.Stat(path); e == nil && st.Mode().IsRegular() && localClaudePath(path) && strings.EqualFold(filepath.Ext(path), ".exe") {
				return acpProgram{entry.name, path, append([]string(nil), entry.args...)}, true
			}
		}
	}
	// 2. Known per-user install directories outside PATH (must be regular PE files).
	if entry.install != nil {
		for _, path := range entry.install(env) {
			if validACPNativeExe(path) {
				return acpProgram{entry.name, path, append([]string(nil), entry.args...)}, true
			}
		}
	}
	// 3. npm global package entries.
	if env.appData == "" || !localClaudePath(env.appData) {
		return acpProgram{}, false
	}
	for _, target := range entry.npm {
		if target.pkg == "" || target.rel == "" {
			continue
		}
		relPath := filepath.Join(append([]string{env.appData, "npm", "node_modules"}, strings.Split(target.pkg, "/")...)...)
		relPath = filepath.Join(append([]string{relPath}, strings.Split(target.rel, "/")...)...)
		if !localClaudePath(relPath) {
			continue
		}
		if target.nativeExe {
			if validACPNativeExe(relPath) {
				return acpProgram{entry.name, relPath, append([]string(nil), entry.args...)}, true
			}
			continue
		}
		if !validACPScriptEntry(relPath) {
			continue
		}
		node := acpNodeExecutable(env)
		if node == "" {
			return acpProgram{}, false
		}
		args := append([]string{relPath}, entry.args...)
		return acpProgram{entry.name, node, args}, true
	}
	return acpProgram{}, false
}

func acpNodeExecutable(env acpCatalogEnv) string {
	if node, err := exec.LookPath("node.exe"); err == nil && localClaudePath(node) {
		return node
	}
	if env.programFiles != "" {
		path := filepath.Join(env.programFiles, "nodejs", "node.exe")
		if validACPNativeExe(path) {
			return path
		}
	}
	return ""
}

// validACPNativeExe checks explicit non-PATH executable paths for regular local
// files with a PE (MZ) header, skipping postinstall placeholders and scripts.
func validACPNativeExe(path string) bool {
	if path == "" || !localClaudePath(path) || !strings.EqualFold(filepath.Ext(path), ".exe") {
		return false
	}
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var head [64]byte
	if _, err := f.Read(head[:]); err != nil {
		return false
	}
	if string(head[:2]) != "MZ" {
		return false
	}
	offset := int64(binary.LittleEndian.Uint32(head[60:]))
	if offset < 64 || offset > st.Size()-24 {
		return false
	}
	var sig [4]byte
	_, err = f.ReadAt(sig[:], offset)
	return err == nil && string(sig[:]) == "PE\x00\x00"
}

// validACPScriptEntry accepts .js/.mjs/.cjs files and npm extensionless bin
// launchers whose shebang line explicitly invokes node. Shell scripts, PE
// binaries and symlinks are rejected before passing the file to node.exe.
func validACPScriptEntry(path string) bool {
	ext := strings.ToLower(filepath.Ext(path))
	if ext != ".js" && ext != ".mjs" && ext != ".cjs" && ext != "" {
		return false
	}
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() || st.Size() == 0 {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, 256)
	n, err := f.Read(buf)
	if n < 2 || (err != nil && n == 0) {
		return false
	}
	head := buf[:n]
	if bytes.ContainsRune(head, 0) || (head[0] == 'M' && head[1] == 'Z') {
		return false
	}
	if ext != "" {
		return true
	}
	line := head
	if i := bytes.IndexAny(head, "\r\n"); i >= 0 {
		line = head[:i]
	}
	return len(line) >= 2 && line[0] == '#' && line[1] == '!' && bytes.Contains(line, []byte("node"))
}
