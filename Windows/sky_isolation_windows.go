package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const skyGuardArg = "--sky-capture-guard"

// Parent owns the only pipe writer. Even an abrupt host process exit
// closes the pipe, so the child can restore the endpoints it muted.
type skyGuardProcess struct {
	pipe io.WriteCloser
	done chan struct{}
}

func (g *skyGuardProcess) alive() bool {
	select {
	case <-g.done:
		return false
	default:
		return true
	}
}
func (g *skyGuardProcess) close() {
	g.pipe.Close()
	select {
	case <-g.done:
	case <-time.After(1200 * time.Millisecond):
	}
}
func platformSkyProtection() (skyProtection, byte) {
	if _, ok := skyDeviceID(); !ok {
		return nil, 7
	}
	skyGuardNote.Store("")
	guard, code := spawnSkyGuard()
	if code != skyGuardUnavailable {
		return guard, code
	}
	// Without a recovery process, never modify system state. Check the
	// current setup on a dedicated COM thread for the entire session.
	rd, wr := io.Pipe()
	g := &skyGuardProcess{wr, make(chan struct{})}
	stop := make(chan struct{})
	ready := make(chan byte, 1)
	go func() { var b [1]byte; rd.Read(b[:]); rd.Close(); close(stop) }()
	go func() {
		defer close(g.done)
		monitorSkyGuard(stop, true, func(b byte) bool {
			if b < 100 {
				ready <- b
			}
			return true
		})
	}()
	select {
	case result := <-ready:
		if result == 1 && g.alive() {
			return g, 0
		}
		if result == skyCaptureMuted || result == skyCaptureMissing {
			code = result
		}
	case <-g.done:
	case <-time.After(800 * time.Millisecond):
	}
	g.close()
	return nil, code
}

func spawnSkyGuard() (skyProtection, byte) {
	fail := func(stage string, err error) (skyProtection, byte) {
		var errno syscall.Errno
		if errors.As(err, &errno) {
			stage += fmt.Sprintf(" (Windows %d)", errno)
		}
		skyGuardNote.Store(stage)
		return nil, skyGuardUnavailable
	}
	exe, e := os.Executable()
	if e != nil {
		return fail("定位应用", e)
	}
	cmd := exec.Command(exe, skyGuardArg)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	input, e := cmd.StdinPipe()
	if e != nil {
		return fail("建立控制管道", e)
	}
	output, e := cmd.StdoutPipe()
	if e != nil {
		input.Close()
		return fail("建立回执管道", e)
	}
	if e = cmd.Start(); e != nil {
		input.Close()
		output.Close()
		return fail("启动子进程", e)
	}
	g := &skyGuardProcess{input, make(chan struct{})}
	ready := make(chan byte, 1)
	go func() {
		defer close(g.done)
		code, stage := readSkyGuard(output)
		if code == skyGuardUnavailable {
			err := cmd.Wait()
			if err != nil && cmd.ProcessState != nil {
				stage += fmt.Sprintf(" (0x%08X)", uint32(cmd.ProcessState.ExitCode()))
			}
			skyGuardNote.Store(stage)
			ready <- code
			return
		}
		ready <- code
		cmd.Wait()
	}()
	code := skyGuardTimeout
	select {
	case code = <-ready:
		if code == 1 {
			return g, 0
		}
	case <-time.After(2600 * time.Millisecond):
	}
	g.close()
	return nil, code
}

type skyMicVolume struct{ volume *audioCOM }

func (m skyMicVolume) muted() (bool, bool) {
	var state int32
	hr := m.volume.invoke(15, uintptr(unsafe.Pointer(&state)))
	return state != 0, hr >= 0
}
func (m skyMicVolume) setMuted(on bool) bool {
	var value uintptr
	if on {
		value = 1
	}
	return m.volume.invoke(14, value, 0) >= 0
}
func skyDeviceKey(dev *audioCOM) string {
	var ptr *uint16
	if dev.invoke(5, uintptr(unsafe.Pointer(&ptr))) < 0 || ptr == nil {
		return ""
	}
	defer windows.CoTaskMemFree(unsafe.Pointer(ptr))
	return windows.UTF16PtrToString(ptr)
}

// Some drivers expose a recording endpoint but do not implement the
// WinMM instance-id query. Resolve the exact VB endpoint through Core Audio.
func skyCoreCable(enum *audioCOM) string {
	var list *audioCOM
	if enum.invoke(3, 1, 1, uintptr(unsafe.Pointer(&list))) < 0 || list == nil {
		return ""
	}
	defer list.invoke(2)
	var count uint32
	if list.invoke(3, uintptr(unsafe.Pointer(&count))) < 0 || count > 256 {
		return ""
	}
	var match string
	for i := uint32(0); i < count; i++ {
		var dev *audioCOM
		if list.invoke(4, uintptr(i), uintptr(unsafe.Pointer(&dev))) < 0 || dev == nil {
			return ""
		}
		name := skyEndpointName(dev)
		if strings.EqualFold(name, "CABLE Output (VB-Audio Virtual Cable)") {
			if match != "" {
				dev.invoke(2)
				return ""
			}
			match = skyDeviceKey(dev)
		}
		dev.invoke(2)
	}
	return match
}
func skyEndpointName(dev *audioCOM) string {
	var props *audioCOM
	if dev.invoke(4, 0, uintptr(unsafe.Pointer(&props))) < 0 || props == nil {
		return ""
	}
	defer props.invoke(2)
	guid, _ := windows.GUIDFromString("{A45C254E-DF1C-4EFD-8020-67D146A850E0}")
	key := struct {
		guid windows.GUID
		pid  uint32
	}{guid, 14}
	var val struct {
		kind     uint16
		reserved [3]uint16
		str      *uint16
		extra    uintptr
	}
	if props.invoke(5, uintptr(unsafe.Pointer(&key)), uintptr(unsafe.Pointer(&val))) < 0 {
		return ""
	}
	defer windows.NewLazySystemDLL("ole32.dll").NewProc("PropVariantClear").Call(uintptr(unsafe.Pointer(&val)))
	if val.kind != 31 || val.str == nil {
		return ""
	}
	return windows.UTF16PtrToString(val.str)
}
func skyCableKey() string {
	id, ok := skyInputID()
	if !ok {
		return ""
	}
	dev := skyEndpoint(1, id)
	if dev == nil {
		return ""
	}
	defer dev.invoke(2)
	if again, ok := skyInputID(); !ok || again != id {
		return ""
	}
	return skyDeviceKey(dev)
}

// Enumerate all active capture endpoints, including non-default and USB
// inputs. Keep the COM references on this thread until the operation ends.
func skyMicScan(enum *audioCOM, s skyIsolation, cable string, restore bool) byte {
	var list *audioCOM
	if enum.invoke(3, 1, 1, uintptr(unsafe.Pointer(&list))) < 0 || list == nil {
		return skyIsolationFailed
	}
	defer list.invoke(2)
	var count uint32
	if list.invoke(3, uintptr(unsafe.Pointer(&count))) < 0 || count > 256 {
		return skyIsolationFailed
	}
	devices := make(map[string]skyMic)
	iid, _ := windows.GUIDFromString("{5CDF2C82-841E-4546-9722-0CF74078229A}")
	for i := uint32(0); i < count; i++ {
		var dev, volume *audioCOM
		if list.invoke(4, uintptr(i), uintptr(unsafe.Pointer(&dev))) < 0 || dev == nil {
			continue
		}
		key := skyDeviceKey(dev)
		hr := dev.invoke(3, uintptr(unsafe.Pointer(&iid)), 23, 0, uintptr(unsafe.Pointer(&volume)))
		dev.invoke(2)
		if hr < 0 || volume == nil {
			continue
		}
		defer volume.invoke(2)
		if key == "" {
			continue
		}
		devices[key] = skyMicVolume{volume}
		if !restore && key == cable {
			var level float32
			if muted, ok := (skyMicVolume{volume}).muted(); ok && muted || volume.invoke(9, uintptr(unsafe.Pointer(&level))) >= 0 && level <= 0 {
				return skyCaptureMuted
			}
		}
	}
	if restore {
		s.restore(devices)
		if len(s) == 0 {
			return 0
		}
		return skyIsolationFailed
	}
	if len(devices) == int(count) && s.checkDevices(devices, cable) {
		return 0
	}
	return skyIsolationFailed
}

func runSkyGuard() {
	report := func(code byte) bool { _, err := os.Stdout.Write([]byte{code}); return err == nil }
	if !report(100) {
		return
	}
	if t, e := windows.GetFileType(windows.Handle(os.Stdin.Fd())); e != nil || t != windows.FILE_TYPE_PIPE {
		return
	}
	stop := make(chan struct{})
	go func() { var b [1]byte; os.Stdin.Read(b[:]); close(stop) }()
	monitorSkyGuard(stop, false, report)
}
func monitorSkyGuard(stop <-chan struct{}, passive bool, report func(byte) bool) {
	if !report(101) {
		return
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	var lock windows.Handle
	var e error
	for i := 0; i < 36; i++ {
		lock, e = windows.CreateMutex(nil, false, windows.StringToUTF16Ptr("Local\\SharkodeSkyCaptureGuard"))
		if e != windows.ERROR_ALREADY_EXISTS {
			break
		}
		if lock != 0 {
			windows.CloseHandle(lock)
			lock = 0
		}
		select {
		case <-stop:
			return
		case <-time.After(25 * time.Millisecond):
		}
	}
	if lock != 0 {
		defer windows.CloseHandle(lock)
	}
	if e != nil {
		return
	}
	if !report(102) {
		return
	}
	// Only per-application overrides require WinRT. Core Audio works with COM alone.
	ro := skyRT.NewProc("RoInitialize")
	winrt := false
	if !passive && ro.Find() == nil {
		hr, _, _ := ro.Call(1)
		winrt = int32(hr) >= 0
	}
	if winrt {
		defer skyRT.NewProc("RoUninitialize").Call()
	} else {
		if err := windows.CoInitializeEx(0, windows.COINIT_MULTITHREADED); err != nil && err != syscall.Errno(1) {
			return
		}
		defer windows.CoUninitialize()
	}
	if !report(103) {
		return
	}
	var enum *audioCOM
	for i := 0; i < 4; i++ {
		enum = skyEnumerator()
		if enum != nil {
			break
		}
		select {
		case <-stop:
			return
		case <-time.After(60 * time.Millisecond):
		}
	}
	if enum == nil {
		return
	}
	if !report(104) {
		enum.invoke(2)
		return
	}
	defer enum.invoke(2)
	key := skyCableKey()
	if key == "" {
		key = skyCoreCable(enum)
	}
	if key == "" {
		report(skyCaptureMissing)
		return
	}
	if !report(105) {
		return
	}
	var s skyIsolation
	if !passive {
		s = skyIsolation{}
	}
	defer func() {
		for i := 0; i < 4 && len(s) > 0; i++ {
			if skyMicScan(enum, s, key, true) == 0 {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()
	scan := func() byte { return skyMicScan(enum, s, key, false) }
	if code := skyRetryScan(scan); code != 0 {
		report(code)
		return
	}
	if !report(106) {
		return
	}
	route, release := skyDefaultPolicy(enum)
	defer release()
	defer func() {
		for i := 0; i < 4 && !route.restore(); i++ {
			time.Sleep(50 * time.Millisecond)
		}
	}()
	if passive {
		route.target = key
	}
	if !passive && !route.take(key) {
		report(skyRouteFailed)
		return
	}
	if !report(107) {
		return
	}
	var apps *skyAppRoutes
	if winrt {
		apps = newSkyAppRoutes(key)
	}
	defer apps.close()
	apps.sync()
	if !route.selected() {
		report(skyRouteFailed)
		return
	}
	if code := skyRetryScan(scan); code != 0 {
		report(code)
		return
	}
	if !report(1) {
		return
	}
	ticker := time.NewTicker(200 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case <-ticker.C:
			apps.sync()
			if !route.selected() || scan() != 0 {
				return
			}
		}
	}
}
