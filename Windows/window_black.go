package main

import (
	"bytes"
	"fmt"
	"sync"
	"time"
)

// After format conversion, inspect luma in place. Only the two transitions
// are consumed; neither frames nor helper logs are persisted.
// Leave room for a title bar, border and cursor on a blank client surface.
const windowBlackFilter = ",blackdetect=pic_th=0.90:pix_th=0.01,metadata=mode=print:key=lavfi.black_start,metadata=mode=print:key=lavfi.black_end"

type windowBlack struct {
	mu           sync.Mutex
	since, retry time.Time
	line         []byte
}

func (m *windowBlack) Write(p []byte) (int, error) {
	n := len(p)
	m.mu.Lock()
	defer m.mu.Unlock()
	for len(p) > 0 {
		part, rest, done := bytes.Cut(p, []byte{'\n'})
		if len(m.line)+len(part) <= 512 {
			m.line = append(m.line, part...)
		} else {
			m.line = nil
		}
		if !done {
			break
		}
		if bytes.Contains(m.line, []byte("] lavfi.black_start=")) {
			m.since = time.Now()
		} else if bytes.Contains(m.line, []byte("] lavfi.black_end=")) {
			m.since = time.Time{}
		}
		m.line = m.line[:0]
		p = rest
	}
	return n, nil
}

func (m *windowBlack) due(now time.Time) time.Time {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.since.IsZero() || now.Sub(m.since) < 1200*time.Millisecond || now.Before(m.retry) {
		return time.Time{}
	}
	m.retry = now.Add(10 * time.Second)
	return m.since
}

func (m *windowBlack) unchanged(start time.Time) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return !start.IsZero() && m.since == start
}

// Reject a blank preview and small artifacts like the mouse pointer.
func previewHasContent(gray []byte) bool {
	if len(gray) != 64*64 {
		return false
	}
	// Inspect the interior independently. A title bar or a border should
	// never qualify a second blank capture as a recovery.
	const edge = 8
	const body = (64 - 2*edge) * (64 - 2*edge)
	bright := 0
	for y := edge; y < 64-edge; y++ {
		for _, v := range gray[y*64+edge : (y+1)*64-edge] {
			if v > 24 {
				bright++
			}
		}
	}
	return bright > body/100
}

// The probe omits the pointer. Inspect the same window before committing
// to a different capture source. Do not count unused DIB alpha bytes.
func printedContent(bgra []byte) bool {
	if len(bgra) != 64*64*4 {
		return false
	}
	var gray [64 * 64]byte
	for i := range gray {
		gray[i] = max(bgra[i*4], bgra[i*4+1], bgra[i*4+2])
	}
	return previewHasContent(gray[:])
}

func printInput(w, h, fps int, format string) []string {
	return []string{"-f", "rawvideo", "-pixel_format", "bgra", "-video_size", fmt.Sprintf("%dx%d", w, h), "-framerate", fmt.Sprint(fps), "-i", "pipe:0", "-vf", format}
}
