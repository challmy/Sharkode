package main

import (
	"path/filepath"
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Query only when the local settings panel is open. Do not start capture,
// change volume or switch the default microphone to diagnose a connection.
func skyDiagnostics() (string, string) {
	out, ok := skyDeviceID()
	if !ok {
		return "audio", ""
	}
	in, ok := skyInputID()
	if !ok && !skyCoreCaptureAvailable() {
		return "input", ""
	}
	apps := skyApps()
	if apps.chat == 0 && apps.sky == 0 {
		return "chat", ""
	}
	if !ok {
		return "ready", skyEndpointStatus(out, ^uintptr(0))
	}
	return "ready", skyEndpointStatus(out, in)
}
func skyInputID() (uintptr, bool) {
	n, _, _ := skyMM.NewProc("waveInGetNumDevs").Call()
	var in uintptr
	found := false
	for i := uintptr(0); i < n; i++ {
		var caps skyDevice
		// WAVEINCAPSW omits the trailing support field of WAVEOUTCAPSW.
		rc, _, _ := skyMM.NewProc("waveInGetDevCapsW").Call(i, uintptr(unsafe.Pointer(&caps)), unsafe.Offsetof(caps.support))
		if rc == 0 && strings.HasPrefix(strings.ToLower(strings.TrimSpace(windows.UTF16ToString(caps.name[:]))), "cable output (vb-audio virtual") {
			if found {
				return 0, false
			}
			found = true
			in = i
		}
	}
	return in, found
}

func skyEndpointStatus(out, in uintptr) string {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if windows.CoInitializeEx(0, windows.COINIT_MULTITHREADED) != nil {
		return ""
	}
	defer windows.CoUninitialize()
	for i, id := range []uintptr{out, in} {
		name := []string{"CABLE Input", "CABLE Output"}[i]
		var dev *audioCOM
		if i == 1 && id == ^uintptr(0) {
			enum := skyEnumerator()
			if enum != nil {
				defer enum.invoke(2)
				if key := skyCoreCable(enum); key != "" {
					namePtr, _ := windows.UTF16PtrFromString(key)
					if enum.invoke(5, uintptr(unsafe.Pointer(namePtr)), uintptr(unsafe.Pointer(&dev))) < 0 {
						dev = nil
					}
				}
			}
		} else {
			dev = skyEndpoint(i, id)
		}
		if dev == nil {
			continue
		}
		defer dev.invoke(2)
		volumeID, _ := windows.GUIDFromString("{5CDF2C82-841E-4546-9722-0CF74078229A}")
		var vol *audioCOM
		if dev.invoke(3, uintptr(unsafe.Pointer(&volumeID)), 23, 0, uintptr(unsafe.Pointer(&vol))) >= 0 && vol != nil {
			defer vol.invoke(2)
			var mute int32
			var level float32
			if vol.invoke(15, uintptr(unsafe.Pointer(&mute))) >= 0 && mute != 0 {
				return name + " 已静音，请在 Windows 声音设置中取消静音。"
			}
			if vol.invoke(9, uintptr(unsafe.Pointer(&level))) >= 0 && level == 0 {
				return name + " 音量为零，请在 Windows 声音设置中调高。"
			}
		}
		if i == 1 {
			cable := skyCaptureStatus(dev)
			if in == ^uintptr(0) {
				return skyMicHint(cable, false)
			}
			var other bool
			n, _, _ := skyMM.NewProc("waveInGetNumDevs").Call()
			for j := uintptr(0); j < n && j < 64; j++ {
				if j == in {
					continue
				}
				alt := skyEndpoint(1, j)
				if alt == nil {
					continue
				}
				status := skyCaptureStatus(alt)
				alt.invoke(2)
				if status == skyChatCapture {
					other = true
					break
				}
			}
			return skyMicHint(cable, other)
		}
	}
	return ""
}

// Advisory only. Session enumeration can lag and another app may also
// use the cable, so never gate transmission on this observation.
func skyCaptureStatus(dev *audioCOM) skyCapture {
	iid, _ := windows.GUIDFromString("{77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F}")
	var mgr, list *audioCOM
	if dev.invoke(3, uintptr(unsafe.Pointer(&iid)), 23, 0, uintptr(unsafe.Pointer(&mgr))) < 0 || mgr == nil {
		return skyUnknown
	}
	defer mgr.invoke(2)
	if mgr.invoke(5, uintptr(unsafe.Pointer(&list))) < 0 || list == nil {
		return skyUnknown
	}
	defer list.invoke(2)
	var count int32
	if list.invoke(3, uintptr(unsafe.Pointer(&count))) < 0 || count < 0 || count > 512 {
		return skyUnknown
	}
	found := skyIdle
	for i := int32(0); i < count; i++ {
		var session *audioCOM
		if list.invoke(4, uintptr(i), uintptr(unsafe.Pointer(&session))) < 0 || session == nil {
			return skyUnknown
		}
		var state int32
		rc := session.invoke(3, uintptr(unsafe.Pointer(&state)))
		if rc < 0 {
			found = skyUnknown
		}
		if rc >= 0 && state == 1 {
			if skyChatSession(session) {
				session.invoke(2)
				return skyChatCapture
			}
			found = skyUnidentified
		}
		session.invoke(2)
	}
	return found
}

func skyChatSession(session *audioCOM) bool {
	iid, _ := windows.GUIDFromString("{BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D}")
	var control *audioCOM
	if session.invoke(0, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&control))) < 0 || control == nil {
		return false
	}
	defer control.invoke(2)
	var pid uint32
	// Multi-process capture cannot be reliably attributed to one application.
	if control.invoke(14, uintptr(unsafe.Pointer(&pid))) != 0 || pid == 0 {
		return false
	}
	handle, e := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if e != nil {
		return false
	}
	defer windows.CloseHandle(handle)
	var path [1024]uint16
	n := uint32(len(path))
	if windows.QueryFullProcessImageName(handle, 0, &path[0], &n) != nil {
		return false
	}
	name := filepath.Base(windows.UTF16ToString(path[:n]))
	return strings.EqualFold(name, "ChatGPT.exe") || strings.EqualFold(name, "Skydive.exe")
}

// Resolve a WinMM device ID to the exact Core Audio endpoint. Caller owns
// the returned reference and must release it on the same COM thread.
func skyEnumerator() *audioCOM {
	cls, _ := windows.GUIDFromString("{BCDE0395-E52F-467C-8E3D-C4579291692E}")
	iid, _ := windows.GUIDFromString("{A95664D2-9614-4F35-A746-DE8DB63617E6}")
	var enum *audioCOM
	hr, _, _ := windows.NewLazySystemDLL("ole32.dll").NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&cls)), 0, 1, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&enum)))
	if int32(hr) < 0 || enum == nil {
		return nil
	}
	return enum
}
func skyEndpoint(i int, id uintptr) *audioCOM {
	enum := skyEnumerator()
	if enum == nil {
		return nil
	}
	defer enum.invoke(2)
	msg := skyMM.NewProc([]string{"waveOutMessage", "waveInMessage"}[i])
	// DRV_QUERYFUNCTIONINSTANCEIDSIZE and DRV_QUERYFUNCTIONINSTANCEID.
	var size uint32
	rc, _, _ := msg.Call(id, 0x812, uintptr(unsafe.Pointer(&size)), 0)
	if rc != 0 || size < 4 || size > 8192 || size%2 != 0 {
		return nil
	}
	path := make([]uint16, size/2)
	rc, _, _ = msg.Call(id, 0x811, uintptr(unsafe.Pointer(&path[0])), uintptr(size))
	if rc != 0 || path[len(path)-1] != 0 {
		return nil
	}
	var dev *audioCOM
	if enum.invoke(5, uintptr(unsafe.Pointer(&path[0])), uintptr(unsafe.Pointer(&dev))) < 0 || dev == nil {
		return nil
	}
	return dev
}

// Same fallback as the guard, without muting or routing during a settings poll.
func skyCoreCaptureAvailable() bool {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if windows.CoInitializeEx(0, windows.COINIT_MULTITHREADED) != nil {
		return false
	}
	defer windows.CoUninitialize()
	enum := skyEnumerator()
	if enum == nil {
		return false
	}
	defer enum.invoke(2)
	return skyCoreCable(enum) != ""
}
