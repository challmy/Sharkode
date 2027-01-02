package main

import (
	"strings"
	"time"
)

// A recording policy may link the console and multimedia roles. Snapshot
// every role before writing any one of them. Never touch render roles.
type captureRoute struct {
	read   func(int) (string, bool)
	set    func(int, string) bool
	before [3]string
	owned  [3]bool
	target string
}

func (r *captureRoute) take(target string) bool {
	if target == "" {
		return false
	}
	for i := range r.before {
		current, ok := r.read(i)
		if !ok || current == "" {
			return false
		}
		r.before[i] = current
	}
	r.target = target
	for i, prev := range r.before {
		if !strings.EqualFold(prev, target) {
			r.owned[i] = true
		}
	}
	for i, change := range r.owned {
		if !change {
			continue
		}
		// Console and multimedia are usually linked. Avoid a redundant switch,
		// including drivers that reject writing the already selected device.
		if current, ok := r.read(i); ok && strings.EqualFold(current, target) {
			continue
		}
		if !r.set(i, target) {
			return false
		}
	}
	for i := 0; i < 10; i++ {
		if r.selected() {
			return true
		}
		time.Sleep(15 * time.Millisecond)
	}
	return false
}
func (r *captureRoute) selected() bool {
	for i := range r.before {
		if cur, ok := r.read(i); !ok || !strings.EqualFold(cur, r.target) {
			return false
		}
	}
	return true
}
func (r *captureRoute) restore() bool {
	done := true
	for i, change := range r.owned {
		if !change {
			continue
		}
		cur, ok := r.read(i)
		if !ok {
			done = false
			continue
		}
		if strings.EqualFold(cur, r.target) && !r.set(i, r.before[i]) {
			done = false
			continue
		}
		r.owned[i] = false
	}
	return done
}
