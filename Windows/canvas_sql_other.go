//go:build !windows

package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Exercise the same fixed SQL projections against native SQLite in portable tests.
func localSQL(path, query string, columns, limit, budget int) [][]string {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/sqlite3", "-readonly", "-init", os.DevNull, "-json", path)
	cmd.Stdin = strings.NewReader(query + ";\n")
	out, e := cmd.StdoutPipe()
	if e != nil || cmd.Start() != nil {
		return nil
	}
	defer cmd.Wait()
	defer out.Close()
	d := json.NewDecoder(io.LimitReader(out, int64(3*budget)))
	if _, e = d.Token(); e != nil {
		return nil
	}
	var result [][]string
	for d.More() && len(result) < limit && budget > 0 {
		if _, e = d.Token(); e != nil {
			return nil
		}
		var row []string
		for d.More() {
			if _, e = d.Token(); e != nil {
				return nil
			}
			var value string
			if d.Decode(&value) != nil {
				return nil
			}
			budget -= len(value)
			row = append(row, value)
		}
		if _, e = d.Token(); e != nil || len(row) != columns {
			return nil
		}
		result = append(result, row)
	}
	return result
}
