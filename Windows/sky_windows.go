package main

import (
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Only open the named render endpoint. Never request WAVE_MAPPER or change
// the user's default devices. The other side is the CABLE Output microphone.
var (
	skyMM        = windows.NewLazySystemDLL("winmm.dll")
	skyCaps      = skyMM.NewProc("waveOutGetDevCapsW")
	skyWrite     = skyMM.NewProc("waveOutWrite")
	skyUnprepare = skyMM.NewProc("waveOutUnprepareHeader")
)

type skyDevice struct {
	manufacturer, product uint16
	version               uint32
	name                  [32]uint16
	formats               uint32
	channels, reserved    uint16
	support               uint32
}

func cableName(id uintptr) bool {
	var caps skyDevice
	result, _, _ := skyCaps.Call(id, uintptr(unsafe.Pointer(&caps)), unsafe.Sizeof(caps))
	return result == 0 && isSkyCable(windows.UTF16ToString(caps.name[:]))
}
func skyCheck() string {
	if _, ok := skyDeviceID(); !ok {
		return "audio"
	}
	if _, ok := skyInputID(); !ok && !skyCoreCaptureAvailable() {
		return "input"
	}
	apps := skyApps()
	if apps.chat == 0 && apps.sky == 0 {
		return "chat"
	}
	return "ready"
}
func skyDeviceID() (uintptr, bool) {
	n, _, _ := skyMM.NewProc("waveOutGetNumDevs").Call()
	var id uintptr
	found := false
	for i := uintptr(0); i < n; i++ {
		if cableName(i) {
			if found {
				return 0, false
			}
			id, found = i, true
		}
	}
	return id, found
}

type skyWaveFormat struct {
	tag, channels      uint16
	rate, bytes        uint32
	align, bits, extra uint16
}
type skyHeader struct {
	data             uintptr
	length, recorded uint32
	user             uintptr
	flags, loops     uint32
	next, reserved   uintptr
}
type skySlot struct {
	header  skyHeader
	samples [640]byte
}
type cableStream struct {
	handle   uintptr
	owner    uintptr
	identity string
	checkAt  time.Time
	slots    [8]*skySlot
	next     int
}

var skyEnum = syscall.NewCallback(func(hwnd, ptr uintptr) uintptr {
	if ok, _, _ := user.NewProc("IsWindowVisible").Call(hwnd); ok == 0 {
		return 1
	}
	list := (*skyWindows)(unsafe.Pointer(ptr))
	name := filepath.Base(windowPath(hwnd))
	if strings.EqualFold(name, "Skydive.exe") {
		list.sky = hwnd
		return 0
	}
	if strings.EqualFold(name, "ChatGPT.exe") {
		title := titleOf(hwnd)
		if skyPanelTitle(title) {
			list.sky = hwnd
			return 0
		}
		front, _, _ := foreground.Call()
		if list.chat == 0 || hwnd == front || (list.chat != front && strings.EqualFold(title, "ChatGPT")) {
			list.chat = hwnd
		}
	}
	return 1
})

func skyApps() skyWindows {
	var list skyWindows
	windows.EnumWindows(skyEnum, unsafe.Pointer(&list))
	return list
}

// No coordinate clicks, focus injection, permission prompts or toggle buttons.
// Only invoke a unique, explicitly named navigation action in ChatGPT.
const skyLaunch = `
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient
$root=[System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]([long]$env:PULSELINK_WINDOW))
if ((Get-Process -Id $root.Current.ProcessId).ProcessName -ne 'ChatGPT') {exit 1}
$flags=[System.Windows.Automation.PropertyConditionFlags]::IgnoreCase
$conditions=foreach ($label in @('Skydive','Open Skydive','Start Skydive','Launch Skydive','打开 Skydive','启动 Skydive','开启 Skydive','打开Skydive','启动Skydive','开启Skydive')) {
 [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,$label,$flags)
}
$condition=[System.Windows.Automation.OrCondition]::new([System.Windows.Automation.Condition[]]$conditions)
$items=$root.FindAll([System.Windows.Automation.TreeScope]::Descendants,$condition)
$targets=@(foreach ($candidate in $items) {
 $info=$candidate.Current
 if ($info.IsOffscreen -or !$info.IsEnabled -or $info.ControlType.ProgrammaticName -notin 'ControlType.Button','ControlType.Hyperlink','ControlType.ListItem','ControlType.TabItem','ControlType.MenuItem') {continue}
 $pattern=$null
 if ($candidate.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$pattern) -and $pattern.Current.IsSelected) {exit 0}
 if ($candidate.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern,[ref]$pattern)) {continue}
 if ($candidate.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern,[ref]$pattern) -or $candidate.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$pattern)) {$candidate}
})
if ($targets.Count -ne 1) {exit 1}
$item=$targets[0]
$pattern=$null
if ($item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$pattern)) {
 if (!$pattern.Current.IsSelected) {$pattern.Select()}
} else {$item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()}
`

func openSky(prepare bool) (skyOutput, byte) {
	id, ok := skyDeviceID()
	if !ok {
		return nil, 7
	}
	owner := skyOwner(prepare, skyApps, func(hwnd uintptr) {
		// Navigation is best effort. Never retry it while the user is speaking.
		_ = runAutomation(hwnd, skyLaunch)
	})
	if owner == 0 {
		return nil, 6
	}
	identity := windowID(owner)
	if stream := startSkyRender(id, owner, identity); stream != nil {
		return stream, 0
	}
	return openWaveCable(id, owner, identity)
}

func openWaveCable(id, owner uintptr, identity string) (skyOutput, byte) {
	c := &cableStream{owner: owner, identity: identity}
	format := skyWaveFormat{tag: 1, channels: 1, rate: 16000, bytes: 32000, align: 2, bits: 16}
	if !cableName(id) {
		return nil, 7
	}
	rc, _, _ := skyMM.NewProc("waveOutOpen").Call(uintptr(unsafe.Pointer(&c.handle)), id, uintptr(unsafe.Pointer(&format)), 0, 0, 0)
	if rc != 0 {
		return nil, 5
	}
	var actual uint32
	rc, _, _ = skyMM.NewProc("waveOutGetID").Call(c.handle, uintptr(unsafe.Pointer(&actual)))
	if rc != 0 || uintptr(actual) != id || !cableName(id) {
		c.close()
		return nil, 7
	}
	// Headers and samples stay in native memory until WinMM returns ownership.
	for i := range c.slots {
		addr, err := windows.VirtualAlloc(0, unsafe.Sizeof(skySlot{}), windows.MEM_COMMIT|windows.MEM_RESERVE, windows.PAGE_READWRITE)
		if err != nil {
			c.close()
			return nil, 5
		}
		slot := (*skySlot)(unsafe.Pointer(addr))
		slot.header.data = uintptr(unsafe.Pointer(&slot.samples[0]))
		slot.header.length = 640
		rc, _, _ = skyMM.NewProc("waveOutPrepareHeader").Call(c.handle, addr, unsafe.Sizeof(slot.header))
		if rc != 0 {
			windows.VirtualFree(addr, 0, windows.MEM_RELEASE)
			c.close()
			return nil, 5
		}
		c.slots[i] = slot
	}
	return c, 0
}
func (c *cableStream) alive() bool {
	if time.Now().Before(c.checkAt) {
		return true
	}
	c.checkAt = time.Now().Add(150 * time.Millisecond)
	return keepSkyOwner(&c.owner, &c.identity)
}
func (c *cableStream) write(data []byte) skyWriteResult {
	slot := c.slots[c.next]
	if atomic.LoadUint32(&slot.header.flags)&16 != 0 {
		return skyBusy
	} // WHDR_INQUEUE
	copy(slot.samples[:], data)
	rc, _, _ := skyWrite.Call(c.handle, uintptr(unsafe.Pointer(slot)), unsafe.Sizeof(slot.header))
	if rc != 0 {
		return skyFailed
	}
	c.next = (c.next + 1) % len(c.slots)
	return skyQueued
}
func (c *cableStream) close() {
	skyMM.NewProc("waveOutReset").Call(c.handle)
	for _, slot := range c.slots {
		if slot == nil {
			continue
		}
		addr := uintptr(unsafe.Pointer(slot))
		rc, _, _ := skyUnprepare.Call(c.handle, addr, unsafe.Sizeof(slot.header))
		if rc == 0 {
			windows.VirtualFree(addr, 0, windows.MEM_RELEASE)
		}
	}
	skyMM.NewProc("waveOutClose").Call(c.handle)
}

func keepSkyOwner(owner *uintptr, identity *string) bool {
	if windowID(*owner) == *identity {
		return true
	}
	apps := skyApps()
	for _, h := range []uintptr{apps.sky, apps.chat} {
		if h == 0 {
			continue
		}
		next := windowID(h)
		if sameSkyProcess(*identity, next) {
			*owner, *identity = h, next
			return true
		}
	}
	return false
}
