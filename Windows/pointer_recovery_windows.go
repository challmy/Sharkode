package main

import (
	"errors"
	"golang.org/x/sys/windows"
	"runtime"
	"syscall"
	"time"
	"unsafe"
)

var setRemoteCursor = user.NewProc("SetCursorPos")
var readRemoteCursor = user.NewProc("GetCursorPos")

var remoteClip = user.NewProc("GetClipCursor")

type winCursorRecovery struct {
	bounds screenContext
	x, y   int
}

func checkCursorClip(x, y int) error {
	var area rect
	ok, _, _ := remoteClip.Call(uintptr(unsafe.Pointer(&area)))
	if ok != 0 && (x < int(area.left) || x >= int(area.right) || y < int(area.top) || y >= int(area.bottom)) {
		return errors.New("当前应用限制了鼠标活动范围，请先退出该应用的鼠标锁定或全屏模式。")
	}
	return nil
}
func foregroundIsElevated() bool {
	hwnd, _, _ := foreground.Call()
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	h, e := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if e != nil {
		return false
	}
	defer windows.CloseHandle(h)
	var token windows.Token
	if windows.OpenProcessToken(h, windows.TOKEN_QUERY, &token) != nil {
		return false
	}
	defer token.Close()
	return token.IsElevated() && !windows.GetCurrentProcessToken().IsElevated()
}

func setRemotePoint(x, y int) (bool, uint32) {
	ok, _, err := setRemoteCursor.Call(uintptr(x), uintptr(y))
	if ok != 0 {
		return true, 0
	}
	code, _ := err.(syscall.Errno)
	return false, uint32(code)
}
func moveRemoteCursor(bounds screenContext, x, y int) error {
	ok, code := setRemotePoint(x, y)
	if ok {
		return nil
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	err := recoverCursor(&winCursorRecovery{bounds, x, y}, x, y, code)
	if errors.Is(err, errPointerDenied) && foregroundIsElevated() {
		return errors.New("前台应用正以管理员权限运行，Windows 拒绝移动指针。请先切回普通窗口。")
	}
	return err
}
func (c *winCursorRecovery) validate() error {
	if captureDesktopAccess() != nil {
		return errors.New("当前无法操作 Windows 桌面，请先解锁电脑或退出安全桌面。")
	}
	if err := checkCursorClip(c.x, c.y); err != nil {
		return err
	}
	b := c.bounds
	if b.displayID != "" {
		fresh, e := displayGeometry(b.displayID)
		if e != nil || fresh.monitor != b.monitor {
			return errors.New("显示器已变化，请刷新画面。")
		}
	} else if b.pinned != "" {
		fresh, e := windowGeometry(b.window, b.pinned)
		if e != nil || fresh.left != b.left || fresh.top != b.top || fresh.width != b.width || fresh.height != b.height || fresh.title != b.title {
			return errors.New("窗口已变化，请刷新画面。")
		}
	}
	return nil
}
func (*winCursorRecovery) at(x, y int) bool {
	var point struct{ X, Y int32 }
	ok, _, _ := readRemoteCursor.Call(uintptr(unsafe.Pointer(&point)))
	return ok != 0 && int(point.X) == x && int(point.Y) == y
}
func (*winCursorRecovery) retry(x, y int) (bool, uint32) {
	time.Sleep(2 * time.Millisecond)
	return setRemotePoint(x, y)
}
func (c *winCursorRecovery) moveOnly(x, y int) bool {
	if c.bounds.pinned != "" {
		return false
	}
	get := func(index uintptr) int { v, _, _ := metric.Call(index); return int(int32(v)) }
	dx, okX := absoluteMouseAxis(x, get(76), get(78))
	dy, okY := absoluteMouseAxis(y, get(77), get(79))
	if !okX || !okY {
		return false
	}
	// MOVE | VIRTUALDESK | ABSOLUTE. Never inject any button flags here.
	m := mouseRecord(0x0001|0x4000|0x8000, 0)
	*(*int32)(unsafe.Pointer(&m.Body[0])) = dx
	*(*int32)(unsafe.Pointer(&m.Body[4])) = dy
	if send([]inputRecord{m}) != nil {
		return false
	}
	for i := 0; i < 3; i++ {
		if c.at(x, y) {
			return true
		}
		time.Sleep(time.Millisecond)
	}
	return true
}
