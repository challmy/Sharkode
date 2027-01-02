package main

import (
	"errors"
	"strings"
	"testing"
)

type fakeCursorRecovery struct {
	checks, retries, moves, blockAt        int
	atTarget, retryOK, confined, delivered bool
	code                                   uint32
}

func (f *fakeCursorRecovery) validate() error {
	f.checks++
	if f.checks == f.blockAt {
		return errors.New("desktop changed")
	}
	return nil
}
func (f *fakeCursorRecovery) at(x, y int) bool { return f.atTarget && x == 120 && y == 80 }
func (f *fakeCursorRecovery) retry(x, y int) (bool, uint32) {
	f.retries++
	f.atTarget = f.retryOK && !f.confined
	return f.retryOK, f.code
}
func (f *fakeCursorRecovery) moveOnly(x, y int) bool {
	f.moves++
	f.atTarget = f.delivered
	return true
}
func TestRemotePointerRecovery(t *testing.T) {
	for _, tc := range []struct {
		name           string
		state          fakeCursorRecovery
		success        bool
		retries, moves int
	}{
		{"already positioned", fakeCursorRecovery{atTarget: true}, true, 0, 0},
		{"brief failure", fakeCursorRecovery{retryOK: true}, true, 1, 0},
		{"fallback", fakeCursorRecovery{delivered: true}, true, 1, 1},
		{"injection without actual movement", fakeCursorRecovery{code: 87}, false, 1, 1},
		{"secure desktop", fakeCursorRecovery{blockAt: 1}, false, 0, 0},
		{"display changed during retry", fakeCursorRecovery{blockAt: 2, retryOK: true}, false, 1, 0},
		{"display changed during fallback", fakeCursorRecovery{blockAt: 3, delivered: true}, false, 1, 1},
		{"access denied", fakeCursorRecovery{code: 5}, false, 1, 0},
		{"confined", fakeCursorRecovery{retryOK: true, confined: true}, false, 1, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := tc.state
			err := recoverCursor(&f, 120, 80, 0)
			if (err == nil) != tc.success || f.retries != tc.retries || f.moves != tc.moves {
				t.Fatalf("%v: %+v", err, f)
			}
			if f.code == 87 && !strings.Contains(err.Error(), "0/87") {
				t.Fatal("missing system codes")
			}
		})
	}
}
func TestAbsoluteMouseAxis(t *testing.T) {
	for _, size := range []int{1, 1080, 1920, 3840, 5760, 7680, 65536} {
		for _, left := range []int{-3840, 0, 1280} {
			for i := 0; i < size; i++ {
				n, ok := absoluteMouseAxis(left+i, left, size)
				if !ok || n < 0 || n > 65535 || int64(n)*int64(size)/65536 != int64(i) {
					t.Fatal(size, left, i, n)
				}
			}
			for _, x := range []int{left - 1, left + size} {
				if _, ok := absoluteMouseAxis(x, left, size); ok {
					t.Fatal("out of bounds")
				}
			}
		}
	}
}
