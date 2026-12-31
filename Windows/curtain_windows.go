package main

import (
	"errors"
	"runtime"
	"slices"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// One non-activating notice per physical display. Never lock local input.
// All HWND operations and the message pump belong to the creating thread.
func openCurtain(key string, stop <-chan struct{}, exit func()) error {
	ready := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		screens := monitors()
		fail := errors.New("这台电脑暂时无法开启隐私屏。")
		if windows.RtlGetVersion().BuildNumber < 19041 || len(screens) == 0 {
			ready <- fail
			return
		}
		class := windows.StringToUTF16Ptr("STATIC")
		pixels, err := curtainBadge()
		if err != nil {
			ready <- fail
			return
		}
		info := bitmapHeader{Size: 40, Width: badgeWidth, Height: -badgeHeight, Planes: 1, BitCount: 32}
		var bits unsafe.Pointer
		bitmap, _, _ := gdi.NewProc("CreateDIBSection").Call(0, uintptr(unsafe.Pointer(&info)), 0, uintptr(unsafe.Pointer(&bits)), 0, 0)
		if bitmap == 0 {
			ready <- fail
			return
		}
		defer gdi.NewProc("DeleteObject").Call(bitmap)
		copy(unsafe.Slice((*uint32)(bits), len(pixels)), pixels)
		create := user.NewProc("CreateWindowExW")
		var panels []uintptr
		destroy := func(handles []uintptr) {
			for _, hwnd := range handles {
				user.NewProc("DestroyWindow").Call(hwnd)
			}
		}
		defer func() { destroy(panels) }()
		rebuild := func(screens []monitor) bool {
			if len(screens) == 0 {
				return false
			}
			var next []uintptr
			for _, m := range screens {
				const noActivateTopmostPassThrough = 0x08000000 | 0x80 | 8 | 0x80000 | 0x20
				const popupBlackRect = 0x80000000 | 4
				hwnd, _, _ := create.Call(noActivateTopmostPassThrough, uintptr(unsafe.Pointer(class)), 0, popupBlackRect, uintptr(m.left), uintptr(m.top), uintptr(m.width), uintptr(m.height), 0, 0, 0, 0)
				if hwnd == 0 {
					destroy(next)
					return false
				}
				next = append(next, hwnd)
				const childBitmap = 0x5000000e // WS_CHILD | WS_VISIBLE | SS_BITMAP
				badge, _, _ := create.Call(0, uintptr(unsafe.Pointer(class)), 0, childBitmap, uintptr((m.width-badgeWidth)/2), uintptr(m.height/2-15), badgeWidth, badgeHeight, hwnd, 0, 0, 0)
				if badge == 0 {
					destroy(next)
					return false
				}
				user.NewProc("SendMessageW").Call(badge, 0x172, 0, bitmap)           // STM_SETIMAGE
				shown, _, _ := user.NewProc("SendMessageW").Call(badge, 0x173, 0, 0) // STM_GETIMAGE
				alpha, _, _ := user.NewProc("SetLayeredWindowAttributes").Call(hwnd, 0, 255, 2)
				excluded, _, _ := user.NewProc("SetWindowDisplayAffinity").Call(hwnd, 0x11)
				if shown == 0 || alpha == 0 || excluded == 0 {
					destroy(next)
					return false
				}
			}
			for _, hwnd := range next {
				user.NewProc("ShowWindow").Call(hwnd, 4)
				user.NewProc("UpdateWindow").Call(hwnd)
			}
			destroy(panels)
			panels = next
			return true
		}
		if !rebuild(screens) {
			ready <- fail
			return
		}
		layout := time.NewTicker(time.Second)
		defer layout.Stop()
		ready <- nil
		var msg struct {
			window  uintptr
			message uint32
			w, l    uintptr
			time    uint32
			x, y    int32
			private uint32
		}
		tick := time.NewTicker(16 * time.Millisecond)
		defer tick.Stop()
		peek := user.NewProc("PeekMessageW")
		dispatch := user.NewProc("DispatchMessageW")
		keys := curtainKeys{shortcut: key}
		keyState := user.NewProc("GetAsyncKeyState")
		down := func(vk uintptr) bool {
			pressed, _, _ := keyState.Call(vk)
			return pressed&0x8000 != 0
		}
		for {
			select {
			case <-stop:
				return
			case <-layout.C:
				// A broadcast WM_DISPLAYCHANGE need not appear in the posted queue.
				if current := monitors(); !slices.Equal(current, screens) && rebuild(current) {
					screens = current
				}
			case <-tick.C:
				for {
					ok, _, _ := peek.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0, 1)
					if ok == 0 {
						break
					}
					if msg.message == 0x10 {
						exit()
						return
					}
					dispatch.Call(uintptr(unsafe.Pointer(&msg)))
				}
				if keys.exit(time.Now(), down) {
					exit()
					return
				}
			}
		}
	}()
	return <-ready
}
