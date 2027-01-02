package main

import (
	"errors"
	"fmt"
)

var errPointerDenied = errors.New("Windows 拒绝移动指针（5），请检查锁屏或权限弹窗。")

// Keep movement independent of button events. A retry can never replay a click.
type cursorRecovery interface {
	validate() error
	at(x, y int) bool
	retry(x, y int) (bool, uint32)
	moveOnly(x, y int) bool
}

func recoverCursor(c cursorRecovery, x, y int, first uint32) error {
	if err := c.validate(); err != nil {
		return err
	}
	if c.at(x, y) {
		return nil
	}
	ok, second := c.retry(x, y)
	if err := c.validate(); err != nil {
		return err
	}
	if c.at(x, y) {
		return nil
	}
	// Do not fight a confined pointer or a local user after a successful move.
	if ok {
		return errors.New("鼠标位置已变化，请重新点按。")
	}
	if first == 5 || second == 5 {
		return errPointerDenied
	}
	if c.moveOnly(x, y) && c.at(x, y) {
		return c.validate()
	}
	return fmt.Errorf("Windows 未能定位指针（%d/%d），请检查桌面状态。", first, second)
}

// Center of a physical pixel in the complete virtual desktop, including
// monitors to the left of or above the primary monitor.
func absoluteMouseAxis(pixel, origin, size int) (int32, bool) {
	offset := int64(pixel) - int64(origin)
	if size < 1 || size > 65536 || offset < 0 || offset >= int64(size) {
		return 0, false
	}
	return int32((offset*65536 + 32768) / int64(size)), true
}
