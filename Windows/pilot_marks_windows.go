package main

import (
	"context"
	"errors"
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Static, click-through, topmost color-key layer. The window and pump live on one thread.
func pilotOverlay(ctx context.Context, sc screenContext, layers []pilotPaths) error {
	return pilotLayer(ctx, sc, layers, "")
}
func pilotBubble(ctx context.Context, screen, label string) {
	sc, err := displayGeometry(screen)
	if err != nil || ctx.Err() != nil {
		return
	}
	scale := max(1, min(3, sc.width/1700))
	w, h := min(sc.width, 320*scale), 46*scale
	sc.left += (sc.width - w) / 2
	sc.top += sc.height - h - 52*scale
	sc.width = w
	sc.height = h
	_ = pilotLayer(ctx, sc, nil, label)
}
func (*winPilot) caption(ctx context.Context, sc screenContext, text string) error {
	text = strings.TrimSpace(text)
	if text == "" || strings.ContainsRune(text, 0) {
		return errors.New("字幕内容无效。")
	}
	scale := max(1, min(3, sc.width/1600))
	style, _ := ctx.Value(pilotCaptionKey{}).(pilotSubtitleStyle)
	w, h := min(sc.width, 900*scale), max(62, style.size+16)*scale
	if strings.Contains(text, "\n") {
		h *= 2
	}
	sc.left += (sc.width - w) / 2
	sc.top += sc.height - h - 110*scale
	sc.width = w
	sc.height = h
	return pilotLayer(ctx, sc, nil, text)
}
func pilotLayer(ctx context.Context, sc screenContext, layers []pilotPaths, label string) error {
	ready := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		bad := errors.New("无法显示屏幕标注。")
		class := windows.StringToUTF16Ptr("STATIC")
		hwnd, _, _ := user.NewProc("CreateWindowExW").Call(0x080800A8, uintptr(unsafe.Pointer(class)), 0, 0x80000000, uintptr(sc.left), uintptr(sc.top), uintptr(sc.width), uintptr(sc.height), 0, 0, 0, 0)
		if hwnd == 0 {
			ready <- bad
			return
		}
		defer user.NewProc("DestroyWindow").Call(hwnd)
		dc, _, _ := user.NewProc("GetDC").Call(0)
		if dc == 0 {
			ready <- bad
			return
		}
		defer user.NewProc("ReleaseDC").Call(0, dc)
		mem, _, _ := gdi.NewProc("CreateCompatibleDC").Call(dc)
		if mem == 0 {
			ready <- bad
			return
		}
		defer gdi.NewProc("DeleteDC").Call(mem)
		bmp, _, _ := gdi.NewProc("CreateCompatibleBitmap").Call(dc, uintptr(sc.width), uintptr(sc.height))
		if bmp == 0 {
			ready <- bad
			return
		}
		del := gdi.NewProc("DeleteObject")
		sel := gdi.NewProc("SelectObject")
		defer del.Call(bmp)
		old, _, _ := sel.Call(mem, bmp)
		defer sel.Call(mem, old)
		if ok, _, _ := gdi.NewProc("PatBlt").Call(mem, 0, 0, uintptr(sc.width), uintptr(sc.height), 0x42); ok == 0 {
			ready <- bad
			return
		}
		pen, _, _ := gdi.NewProc("CreatePen").Call(0, uintptr(max(3, sc.width/400)), 0x5040ff)
		if pen == 0 {
			ready <- bad
			return
		}
		defer del.Call(pen)
		orig, _, _ := sel.Call(mem, pen)
		defer sel.Call(mem, orig)
		type point struct{ x, y int32 }
		for _, paths := range layers {
			for _, line := range paths {
				points := make([]point, len(line))
				for i, p := range line {
					points[i] = point{int32(p[0] * (sc.width - 1) / 1000), int32(p[1] * (sc.height - 1) / 1000)}
				}
				if ok, _, _ := gdi.NewProc("Polyline").Call(mem, uintptr(unsafe.Pointer(&points[0])), uintptr(len(points))); ok == 0 {
					ready <- bad
					return
				}
			}
		}
		if label != "" {
			brush, _, _ := gdi.NewProc("CreateSolidBrush").Call(0x241e1b)
			fontName := windows.StringToUTF16Ptr("Microsoft YaHei UI")
			lineHeight := sc.height
			lines := strings.SplitN(label, "\n", 2)
			if len(lines) == 2 {
				lineHeight /= 2
			}
			style, _ := ctx.Value(pilotCaptionKey{}).(pilotSubtitleStyle)
			height := lineHeight * 38 / 100
			if style.size != 0 {
				height = style.size * lineHeight / max(62, style.size+16)
			}
			if style.color == 0 {
				style.color = 0xfafafa
			}
			font, _, _ := gdi.NewProc("CreateFontW").Call(uintptr(-height), 0, 0, 0, 550, 0, 0, 0, 1, 0, 0, 4, 0, uintptr(unsafe.Pointer(fontName)))
			oldBrush, _, _ := sel.Call(mem, brush)
			oldFont, _, _ := sel.Call(mem, font)
			nullPen, _, _ := gdi.NewProc("GetStockObject").Call(8)
			prev, _, _ := sel.Call(mem, nullPen)
			gdi.NewProc("RoundRect").Call(mem, 0, 0, uintptr(sc.width), uintptr(sc.height), uintptr(sc.height), uintptr(sc.height))
			gdi.NewProc("SetBkMode").Call(mem, 1)
			gdi.NewProc("SetTextColor").Call(mem, style.color)
			for i, line := range lines {
				if len(lines) == 1 {
					line = "Pilot    ·    " + line
				}
				text := windows.StringToUTF16Ptr(line)
				box := [4]int32{int32(sc.height / 2), int32(i * lineHeight), int32(sc.width - sc.height/2), int32((i + 1) * lineHeight)}
				user.NewProc("DrawTextW").Call(mem, uintptr(unsafe.Pointer(text)), ^uintptr(0), uintptr(unsafe.Pointer(&box[0])), 0x25|0x800|0x8000)
			}
			sel.Call(mem, prev)
			sel.Call(mem, oldBrush)
			sel.Call(mem, oldFont)
			del.Call(brush)
			del.Call(font)
		}
		size := point{int32(sc.width), int32(sc.height)}
		origin := point{}
		ok, _, _ := user.NewProc("UpdateLayeredWindow").Call(hwnd, dc, 0, uintptr(unsafe.Pointer(&size)), mem, uintptr(unsafe.Pointer(&origin)), 0, 0, 1)
		if ok == 0 || ctx.Err() != nil {
			ready <- bad
			return
		}
		user.NewProc("ShowWindow").Call(hwnd, 4)
		ready <- nil
		const closeMsg = 0x8001
		stop := context.AfterFunc(ctx, func() { user.NewProc("PostMessageW").Call(hwnd, closeMsg, 0, 0) })
		defer stop()
		var msg struct {
			hwnd    uintptr
			Message uint32
			w, l    uintptr
			time    uint32
			x, y    int32
			private uint32
		}
		for {
			ok, _, _ := user.NewProc("GetMessageW").Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
			if int32(ok) <= 0 || msg.Message == closeMsg || msg.Message == 16 {
				return
			}
			user.NewProc("DispatchMessageW").Call(uintptr(unsafe.Pointer(&msg)))
		}
	}()
	return <-ready
}
