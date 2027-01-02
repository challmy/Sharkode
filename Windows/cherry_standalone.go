//go:build ignore

// Built explicitly as the optional macOS ACP adapter.
package main

import "os"

func main() { runCherryBridge(os.Stdin, os.Stdout) }
