package main

import (
	"bytes"
	"os/exec"
	"testing"
	"time"
)

func TestWindowBlackTransitions(t *testing.T) {
	var m windowBlack
	m.Write([]byte("[Parsed_metadata_7 @ x] lavfi.bl"))
	m.Write([]byte("ack_start=0\r\n"))
	now := time.Now()
	if !m.due(now.Add(time.Second)).IsZero() {
		t.Fatal("short blackout")
	}
	first := m.due(now.Add(2 * time.Second))
	if !m.unchanged(first) || !m.due(now.Add(3*time.Second)).IsZero() {
		t.Fatal("probe throttle")
	}
	m.Write([]byte("[Parsed_metadata_8 @ x] lavfi.black_end=2\n"))
	if m.unchanged(first) || !m.due(now.Add(time.Minute)).IsZero() {
		t.Fatal("stale probe")
	}
	m.Write(bytes.Repeat([]byte("x"), 4096))
	if len(m.line) > 512 {
		t.Fatal("unbounded log")
	}
}

func TestWindowPreview(t *testing.T) {
	p := make([]byte, 4096)
	p[32*64+32] = 255
	if previewHasContent(p) || previewHasContent(p[:10]) {
		t.Fatal("cursor or truncated")
	}
	for i := 0; i < 100; i++ {
		p[30*64+i] = 120
	}
	if !previewHasContent(p) {
		t.Fatal("visible preview")
	}
}

func TestWindowBlackFFmpeg(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("FFmpeg unavailable")
	}
	for _, format := range []string{"format=nv12", relayFilter(30)} {
		for _, color := range []string{"black", "0x171717", "black:d=0.2[a];color=white:s=320x200:d=0.2[b];[a][b]concat=n=2:v=1:a=0"} {
			var m windowBlack
			cmd := exec.Command("ffmpeg", "-hide_banner", "-nostats", "-loglevel", "info", "-f", "lavfi", "-i", "color=s=320x200:c="+color, "-vf", "format=bgra,"+format+windowBlackFilter, "-frames:v", "10", "-f", "null", "-")
			cmd.Stderr = &m
			if err := cmd.Run(); err != nil {
				t.Fatal(err)
			}
			if !m.due(time.Now().Add(2*time.Second)).IsZero() != (color == "black") {
				t.Fatal(format, color)
			}
		}
	}
}

func TestBlackWithPointer(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("FFmpeg unavailable")
	}
	for _, filter := range []string{"format=nv12", relayFilter(30)} {
		var m windowBlack
		cmd := exec.Command("ffmpeg", "-nostats", "-hide_banner", "-f", "lavfi", "-i", "color=black:s=640x360:d=1,drawbox=x=120:y=96:w=16:h=20:c=white:t=fill", "-vf", "format=bgra,"+filter+windowBlackFilter, "-f", "null", "-")
		cmd.Stderr = &m
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
		if m.due(time.Now().Add(2 * time.Second)).IsZero() {
			t.Error("missed black window with pointer", filter)
		}
	}
}

func TestPrintedWindowPipe(t *testing.T) {
	frame := make([]byte, 64*64*4)
	for i := 3; i < len(frame); i += 4 {
		frame[i] = 255
	}
	if printedContent(frame) || printedContent(frame[:12]) {
		t.Fatal("alpha or truncated preview")
	}
	for i := 0; i < 64*64; i += 2 {
		frame[i*4+1] = 160
	}
	if !printedContent(frame) {
		t.Fatal("missing green pixels")
	}
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("FFmpeg unavailable")
	}
	for _, format := range []string{"format=nv12", relayFilter(30)} {
		args := append([]string{"-nostdin", "-loglevel", "error"}, printInput(64, 64, 30, format)...)
		cmd := exec.Command("ffmpeg", append(args, "-frames:v", "1", "-f", "rawvideo", "pipe:1")...)
		cmd.Stdin = bytes.NewReader(frame)
		out, err := cmd.Output()
		if err != nil || len(out) != 64*64*3/2 || !previewHasContent(out[:4096]) {
			t.Fatal("print pipe", err, len(out))
		}
	}
}

func TestWindowOnlyTitleBar(t *testing.T) {
	// A rendered title bar and mouse do not prove that the client surface works.
	p := make([]byte, 64*64)
	for i := 0; i < 64*5; i++ {
		p[i] = 220
	}
	p[32*64+32] = 255
	if previewHasContent(p) {
		t.Error("accepted blank fallback with title bar")
	}
	for y := 20; y < 40; y++ {
		for x := 12; x < 52; x++ {
			p[y*64+x] = 90
		}
	}
	if !previewHasContent(p) {
		t.Error("missed visible body")
	}
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("FFmpeg unavailable")
	}
	for _, filter := range []string{"format=nv12", relayFilter(30)} {
		var m windowBlack
		cmd := exec.Command("ffmpeg", "-nostats", "-hide_banner", "-f", "lavfi", "-i", "color=black:s=640x360:d=1,drawbox=x=0:y=0:w=640:h=28:c=white:t=fill,drawbox=x=160:y=150:w=16:h=20:c=white:t=fill", "-vf", "format=bgra,"+filter+windowBlackFilter, "-f", "null", "-")
		cmd.Stderr = &m
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
		if m.due(time.Now().Add(2 * time.Second)).IsZero() {
			t.Error("missed blank body", filter)
		}
	}
}
