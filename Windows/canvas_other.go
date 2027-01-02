//go:build !windows

package main

import "os/exec"
import "context"

func hideCanvas(cmd *exec.Cmd) {}
func canvasTool() string       { return "codex" }

func canvasDesktopSend(context.Context, string, string) string { return "rejected" }

func closeHarnessWindows(string) bool { return false }
