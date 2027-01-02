//go:build !windows

package main

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

func seedCanvasSQL(t *testing.T, path, sql string) {
	t.Helper()
	cli, err := exec.LookPath("sqlite3")
	if err != nil {
		t.Skip("fixture creation requires sqlite3")
	}
	cmd := exec.Command(cli, "-init", os.DevNull, path)
	cmd.Stdin = strings.NewReader(sql)
	if data, e := cmd.CombinedOutput(); e != nil {
		t.Fatal(e, string(data))
	}
}
