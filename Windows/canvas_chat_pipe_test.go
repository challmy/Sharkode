package main

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestChatWindowPipe(t *testing.T) {
	pwsh, e := exec.LookPath("pwsh")
	if e != nil {
		t.Skip("PowerShell unavailable")
	}
	for _, tc := range []struct {
		name, body, edits, clicks, status string
		revoke                            bool
	}{
		{"success", "Question", "1", "1", "accepted", false},
		{"long", strings.Repeat("文", 16000) + "End", "1", "1", "accepted", false},
		{"long-stale", "old" + strings.Repeat("文", 15999) + "End", "0", "0", "changed", false},
		{"stale", "old", "0", "0", "changed", false},
		{"revoked", "Question", "1", "0", "draft", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
			defer cancel()
			text := "你好 🦈\n$() ' ; & | \""
			cmd := exec.CommandContext(ctx, pwsh, "-NoProfile", "-NonInteractive", "-File", "../Tests/WindowsAntigravityFocus.ps1")
			cmd.Env = append(os.Environ(), "SHARKODE_TEST_CHAT_PIPE=1", "PULSELINK_WINDOW=1", "PULSELINK_CHAT_SCOPE=1", "PULSELINK_CHAT_WRITE=1", "SHARKODE_TEST_EDITS="+tc.edits, "SHARKODE_TEST_CLICKS="+tc.clicks, "SHARKODE_TEST_CONTENT="+text)
			if strings.HasPrefix(tc.name, "long") {
				cmd.Env = append(cmd.Env, "SHARKODE_TEST_LONG_BODY=1")
			}
			var diagnostic strings.Builder
			cmd.Stderr = &diagnostic
			in, err := cmd.StdinPipe()
			if err != nil {
				t.Fatal(err)
			}
			out, err := cmd.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err = cmd.Start(); err != nil {
				t.Fatal(err)
			}
			n := 0
			got := chatWindowExchange(out, in, canvasKey(tc.body), text, func() bool { n++; return !tc.revoke || n == 1 })
			in.Close()
			if err = cmd.Wait(); err != nil || got != tc.status {
				t.Fatalf("got %s want %s err=%v %s", got, tc.status, err, diagnostic.String())
			}
		})
	}
}
