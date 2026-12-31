package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

var captureHelperSHA string

func verifiedVideoHelper() string {
	exe, e := os.Executable()
	if e != nil || len(captureHelperSHA) != 64 {
		return ""
	}
	path := filepath.Join(filepath.Dir(exe), "media", "sharkode-video.exe")
	f, e := os.Open(path)
	if e != nil {
		return ""
	}
	defer f.Close()
	sum := sha256.New()
	if _, e = io.Copy(sum, f); e != nil || hex.EncodeToString(sum.Sum(nil)) != captureHelperSHA {
		return ""
	}
	return path
}
func videoHelper() string            { return localEncoder.ready(time.Now(), verifiedVideoHelper) }
func (*winDesktop) videoReady() bool { return videoHelper() != "" }
func (d *winDesktop) runVideo(parent context.Context, target string, emit func(screenContext, []byte, [][]byte) error) error {
	wakeDisplayForView()
	return followCapture(parent, target, func() error {
		return d.captureVideo(parent, target, emit, false, parent.Value(relayCaptureKey{}) == true)
	})
}

func (d *winDesktop) captureVideo(parent context.Context, target string, emit func(screenContext, []byte, [][]byte) error, compat, dedup bool) error {
	if err := parent.Err(); err != nil {
		return err
	}
	helperPath := videoHelper()
	if helperPath == "" {
		return invalidVideo
	}
	var hwnd uintptr
	var selector string
	var selected monitor
	if isDisplay(target) {
		m, err := selectMonitor(monitors(), target)
		if err != nil && target == mainDisplay {
			return errDisplayTransition
		}
		if err != nil {
			return err
		}
		selected = m
		selector = m.source()
	} else {
		_, v, ok := strings.Cut(target, "/")
		u, e := strconv.ParseUint(v, 16, 64)
		if !ok || e != nil || u == 0 {
			return invalidVideo
		}
		hwnd = uintptr(u)
		selector = fmt.Sprintf("hwnd=%d", u)
	}
	geometryNow := func() (screenContext, error) {
		if e := captureDesktopAccess(); e != nil {
			return screenContext{}, e
		}
		if hwnd != 0 {
			return windowGeometry(hwnd, target)
		}
		sc, err := displayGeometry(target)
		if target == mainDisplay && (err != nil || sc.monitor != selected) {
			return sc, errDisplayTransition
		}
		if err != nil {
			return sc, err
		}
		if sc.monitor != selected {
			return sc, errors.New("显示器已变化，请重新连接。")
		}
		return sc, nil
	}
	initial, e := geometryNow()
	if e != nil {
		return e
	}
	w, h := initial.width, initial.height
	if w <= 0 || h <= 0 {
		return invalidVideo
	}
	edge, rate := videoProfile(parent)
	if w > edge || h > edge {
		if w >= h {
			h = h * edge / w
			w = edge
		} else {
			w = w * edge / h
			h = edge
		}
	}
	w = w / 2 * 2
	h = h / 2 * 2
	if w < 2 || h < 2 {
		return invalidVideo
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	// Source selection is a validated native handle; never substitute the display
	// for a closed or protected window. The software MF encoder also works on PCs
	// without an accessible hardware encoder.
	fps := 60
	if parent.Value(weakDirectKey{}) == true {
		fps = 30
	} else if parent.Value(pacedVideoKey{}) == true {
		fps = 30
		if parent.Value(qualityKey{}) == "relay-low" {
			fps = 24
		}
	}
	format := "format=nv12"
	if dedup {
		format = relayFilter(fps)
	}
	watchBlack := hwnd != 0
	if watchBlack {
		format += windowBlackFilter
	}
	drawMouse := "1"
	if parent.Value(localPointerKey{}) == true {
		drawMouse = "0"
	}
	filter := fmt.Sprintf("gfxcapture=%s:display_border=1:capture_cursor=%s:max_framerate=%d:width=%d:height=%d:resize_mode=scale_aspect,hwdownload,format=bgra,%s", selector, drawMouse, fps, w, h, format)
	args := []string{"-nostdin", "-hide_banner", "-loglevel", "error"}
	var black windowBlack
	if watchBlack {
		args = []string{"-nostdin", "-hide_banner", "-nostats", "-loglevel", "info"}
	}
	if compat && target == mainDisplay {
		// Restrict software capture to the validated primary rectangle.
		// geometryNow rechecks its identity before delivering every frame.
		input, valid := primaryGrab(target, selected)
		if !valid {
			return invalidVideo
		}
		args = append(args, "-draw_mouse", drawMouse)
		args = append(args, input...)
		args = append(args, "-vf", fmt.Sprintf("scale=%d:%d,%s", w, h, format))
	} else if compat {
		args = append(args, "-f", "gdigrab", "-draw_mouse", drawMouse, "-framerate", "30", "-i", fmt.Sprintf("hwnd=%d", hwnd), "-vf", fmt.Sprintf("scale=%d:%d,%s", w, h, format))
	} else {
		args = append(args, "-filter_complex", filter)
	}
	if dedup {
		args = append(args, "-fps_mode", "vfr")
	}
	args = append(args, videoEncoderArgs(parent.Value(relayCaptureKey{}) == true, compat, parent.Value(qualityKey{}) == "direct-fast" && parent.Value(weakDirectKey{}) != true, rate)...)
	cmd := exec.CommandContext(ctx, helperPath, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if watchBlack {
		cmd.Stderr = &black
	}
	out, e := cmd.StdoutPipe()
	if e != nil {
		return e
	}
	if e = cmd.Start(); e != nil {
		if parent.Err() == nil {
			localEncoder.failed(time.Now())
		}
		return e
	}
	var changed, resized, switchWindow, printWindow atomic.Bool
	var startup captureStart
	timer := time.AfterFunc(lastCapture.budget(target, compat, time.Now()), func() {
		if startup.expire() {
			cancel()
		}
	})
	defer timer.Stop()
	go func() {
		ticker := time.NewTicker(160 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case now := <-ticker.C:
				if current, e := geometryNow(); e != nil {
					if errors.Is(e, errDisplayTransition) {
						changed.Store(true)
					}
					cancel()
					return
				} else if hwnd != 0 && (current.width != initial.width || current.height != initial.height) {
					resized.Store(true)
					cancel()
					return
				}
				if watchBlack && startup.state.Load() == videoStarted {
					if since := black.due(now); !since.IsZero() {
						// Never block the desktop/geometry watchdog on a slow preview.
						go func() {
							if !windowAllowsProbe(hwnd) {
								return
							}
							usePrint := compat || !probeWindow(ctx, helperPath, hwnd)
							if usePrint {
								if ctx.Err() != nil || !black.unchanged(since) {
									return
								}
								pixels, _, _, err := d.captureBounded(initial, 64, 64, false)
								if err != nil || !printedContent(pixels) {
									return
								}
							}
							sc, err := geometryNow()
							if err == nil && sc.width == initial.width && sc.height == initial.height && windowAllowsProbe(hwnd) && black.unchanged(since) && ctx.Err() == nil {
								printWindow.Store(usePrint)
								switchWindow.Store(true)
								cancel()
							}
						}()
					}
				}
			}
		}
	}()
	firstOutput := true
	e = decodeFLV(out, func(b []byte, sets [][]byte) error {
		sc, e := geometryNow()
		if e != nil {
			return e
		}
		if sc.width != initial.width || sc.height != initial.height {
			return errWindowResize
		}
		if !startup.accept() {
			return context.Canceled
		}
		err := emit(sc, b, sets)
		if firstOutput && err == nil && !compat {
			firstOutput = false
			lastCapture.result(target, false, time.Now())
		}
		return err
	})
	cancel()
	_ = cmd.Wait()
	if resized.Load() || errors.Is(e, errWindowResize) {
		return errWindowResize
	}
	if switchWindow.Load() && parent.Err() == nil && windowAllowsProbe(hwnd) {
		if sc, err := geometryNow(); err == nil && sc.width == initial.width && sc.height == initial.height {
			if printWindow.Load() {
				return d.streamPrinted(parent, helperPath, initial, emit, min(fps, 30), dedup)
			}
			return d.captureVideo(parent, target, emit, true, dedup)
		}
	}
	if parent.Err() == nil && target == mainDisplay {
		if changed.Load() || errors.Is(e, errDisplayTransition) {
			return errDisplayTransition
		}
		if _, reason := geometryNow(); errors.Is(reason, errDisplayTransition) {
			return reason
		}
	}
	if startup.state.Load() != videoStarted && parent.Err() == nil {
		if _, check := geometryNow(); check == nil && parent.Err() == nil {
			mode := captureMode{compat: compat, dedup: dedup}
			if next, ok := mode.fallback(target, startup.state.Load() == videoTimedOut); ok {
				if next.compat && !compat && startup.state.Load() == videoTimedOut {
					firstCompat := true
					return d.captureVideo(parent, target, func(sc screenContext, b []byte, sets [][]byte) error {
						err := emit(sc, b, sets)
						if err == nil && firstCompat {
							firstCompat = false
							lastCapture.result(target, true, time.Now())
						}
						return err
					}, next.compat, next.dedup)
				}
				return d.captureVideo(parent, target, emit, next.compat, next.dedup)
			}
			if mode.tryPrintedStart(target, startup.state.Load()) && windowAllowsProbe(hwnd) {
				sc, err := geometryNow()
				if err != nil || sc.width != initial.width || sc.height != initial.height || parent.Err() != nil {
					return invalidVideo
				}
				pixels, _, _, err := d.captureBounded(sc, 64, 64, false)
				if err == nil && printedContent(pixels) && parent.Err() == nil && windowAllowsProbe(hwnd) {
					return d.streamPrinted(parent, helperPath, sc, emit, min(fps, 30), dedup)
				}
			}
			if hwnd == 0 {
				localEncoder.failed(time.Now())
			}
		}
	}
	return e
}

// Never probe a display, an unverified window or a protected surface.
func windowAllowsProbe(hwnd uintptr) bool {
	if hwnd == 0 {
		return false
	}
	var affinity uint32
	ok, _, _ := user.NewProc("GetWindowDisplayAffinity").Call(hwnd, uintptr(unsafe.Pointer(&affinity)))
	return ok != 0 && affinity == 0
}

func probeWindow(parent context.Context, helper string, hwnd uintptr) bool {
	ctx, cancel := context.WithTimeout(parent, 1200*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, helper, "-nostdin", "-loglevel", "error", "-f", "gdigrab", "-draw_mouse", "0", "-i", fmt.Sprintf("hwnd=%d", hwnd), "-frames:v", "1", "-vf", "scale=64:64:flags=area,format=gray", "-f", "rawvideo", "pipe:1")
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	preview, err := cmd.Output()
	return err == nil && previewHasContent(preview)
}

// Last resort for GPU-composited windows. Use the app's own PrintWindow
// surface and the existing hardware-independent encoder, never desktop pixels.
func (d *winDesktop) streamPrinted(parent context.Context, helper string, initial screenContext, emit func(screenContext, []byte, [][]byte) error, fps int, dedup bool) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	edge, rate := videoProfile(parent)
	w, h := initial.width, initial.height
	if long := max(w, h); long > edge {
		w, h = w*edge/long, h*edge/long
	}
	w, h = w&^1, h&^1
	if w < 2 || h < 2 || initial.pinned == "" || initial.window == 0 {
		return invalidVideo
	}
	format := "format=nv12"
	if dedup {
		format = relayFilter(fps)
	}
	args := append([]string{"-nostdin", "-hide_banner", "-loglevel", "error"}, printInput(w, h, fps, format)...)
	if dedup {
		args = append(args, "-fps_mode", "vfr")
	}
	args = append(args, videoEncoderArgs(parent.Value(relayCaptureKey{}) == true, true, false, rate)...)
	cmd := exec.CommandContext(ctx, helper, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	in, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err = cmd.Start(); err != nil {
		return err
	}
	var resized atomic.Bool
	valid := func() (screenContext, error) {
		sc, err := windowGeometry(initial.window, initial.pinned)
		if err != nil || !windowAllowsProbe(initial.window) || captureDesktopAccess() != nil {
			return sc, invalidVideo
		}
		if sc.width != initial.width || sc.height != initial.height {
			resized.Store(true)
			return sc, errWindowResize
		}
		return sc, ctx.Err()
	}
	go func() {
		defer cancel()
		tick := time.NewTicker(time.Second / time.Duration(fps))
		defer tick.Stop()
		for {
			sc, err := valid()
			if err != nil {
				return
			}
			data, _, _, err := d.captureBounded(sc, w, h, parent.Value(localPointerKey{}) != true)
			if err != nil || ctx.Err() != nil || len(data) != 4*w*h {
				return
			}
			if _, err = in.Write(data); err != nil {
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
		}
	}()
	var startup captureStart
	timer := time.AfterFunc(3*time.Second, func() {
		if startup.expire() {
			cancel()
		}
	})
	defer timer.Stop()
	err = decodeFLV(out, func(b []byte, sets [][]byte) error {
		sc, e := valid()
		if e != nil {
			return e
		}
		if !startup.accept() {
			return context.Canceled
		}
		return emit(sc, b, sets)
	})
	cancel()
	_ = cmd.Wait()
	if resized.Load() {
		return errWindowResize
	}
	return err
}
