//go:build !windows

package main

import (
	"context"
	"os"
)

func pilotProtect([]byte, bool) ([]byte, error)                       { return nil, os.ErrInvalid }
func pilotEscape() bool                                               { return false }
func pilotNative(bool) pilotDesktop                                   { return nil }
func pilotOverlay(context.Context, screenContext, []pilotPaths) error { return os.ErrInvalid }

func pilotBubble(context.Context, string, string) {}
