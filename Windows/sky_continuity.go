package main

import (
	"strings"
	"time"
)

// A transient panel can be recreated while ChatGPT is still listening.
// Never transfer a live microphone to another process.
func sameSkyProcess(before, after string) bool {
	pid, _, ok := strings.Cut(before, "/")
	return ok && pid != "" && pid != "0" && strings.HasPrefix(after, pid+"/")
}

// A frame-polled overlay can miss a down/up pair in a single input batch.
// Never replay a down event on an uncertain outcome.
func skyPanelClick(emit func(uint32) error, wait func(time.Duration)) error {
	if err := emit(2); err != nil {
		return err
	}
	wait(36 * time.Millisecond)
	return emit(4)
}
