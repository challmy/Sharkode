package main

import (
	"encoding/binary"
	"runtime"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"sharkode/peer"
)

// IMMDeviceEnumerator -> default render endpoint -> IAudioClient -> IAudioCaptureClient.
// All interfaces and buffers remain on the initializing COM thread.
type audioCOM struct{ vtable *[27]uintptr }

//go:uintptrescapes
func (c *audioCOM) invoke(index int, args ...uintptr) int32 {
	hr, _, _ := syscall.SyscallN(c.vtable[index], append([]uintptr{uintptr(unsafe.Pointer(c))}, args...)...)
	return int32(hr)
}

func (s *peerSession) systemAudio(h *host, p *peer.Link) {
	valid := func(id int64) bool {
		if id == 0 || p.SpeakerRequest() != id || !s.valid(p) {
			return false
		}
		h.Lock()
		allowed := !h.paused
		h.Unlock()
		return allowed
	}
	var failed int64
	for s.alive(p) {
		time.Sleep(100 * time.Millisecond)
		id := p.SpeakerRequest()
		if !valid(id) {
			continue
		}
		if failed != id {
			renderLoopback(func() bool { return valid(id) }, func(b []byte) { p.SendSpeaker(id, b) })
		}
		if valid(id) {
			failed = id
			p.SendSpeaker(id, []byte{2})
		}
	}
}

func renderLoopback(active func() bool, send func([]byte)) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := windows.NewLazySystemDLL("ole32.dll")
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 0)
	if int32(hr) < 0 {
		return
	}
	defer ole.NewProc("CoUninitialize").Call()
	cls, _ := windows.GUIDFromString("{BCDE0395-E52F-467C-8E3D-C4579291692E}")
	enumID, _ := windows.GUIDFromString("{A95664D2-9614-4F35-A746-DE8DB63617E6}")
	audioID, _ := windows.GUIDFromString("{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}")
	captureID, _ := windows.GUIDFromString("{C8ADBD64-E71E-48A0-A4DE-185C395CD317}")
	var enum, device, client, reader *audioCOM
	hr, _, _ = ole.NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&cls)), 0, 1, uintptr(unsafe.Pointer(&enumID)), uintptr(unsafe.Pointer(&enum)))
	if int32(hr) < 0 {
		return
	}
	defer enum.invoke(2)
	if enum.invoke(4, 0, 0, uintptr(unsafe.Pointer(&device))) < 0 {
		return
	}
	defer device.invoke(2)
	if device.invoke(3, uintptr(unsafe.Pointer(&audioID)), 1, 0, uintptr(unsafe.Pointer(&client))) < 0 {
		return
	}
	defer client.invoke(2)
	var fmt *byte
	if client.invoke(8, uintptr(unsafe.Pointer(&fmt))) < 0 {
		return
	}
	defer ole.NewProc("CoTaskMemFree").Call(uintptr(unsafe.Pointer(fmt)))
	header := unsafe.Slice(fmt, 18)
	if binary.LittleEndian.Uint16(header[16:]) >= 22 {
		header = unsafe.Slice(fmt, 40)
	}
	mix, ok := newOutputMix(header)
	if !ok || !active() {
		return
	}
	// Shared mode, AUDCLNT_STREAMFLAGS_LOOPBACK, 100 ms endpoint buffer.
	if client.invoke(3, 0, 0x20000, 1000000, 0, uintptr(unsafe.Pointer(fmt)), 0) < 0 {
		return
	}
	if client.invoke(14, uintptr(unsafe.Pointer(&captureID)), uintptr(unsafe.Pointer(&reader))) < 0 {
		return
	}
	defer reader.invoke(2)
	if client.invoke(10) < 0 {
		return
	}
	defer client.invoke(11)
	var last time.Time
	for active() {
		if time.Since(last) >= 600*time.Millisecond {
			send([]byte{1})
			last = time.Now()
		}
		var data *byte
		var frames, flags uint32
		status := reader.invoke(3, uintptr(unsafe.Pointer(&data)), uintptr(unsafe.Pointer(&frames)), uintptr(unsafe.Pointer(&flags)), 0, 0)
		if status < 0 {
			return
		}
		if frames == 0 {
			time.Sleep(6 * time.Millisecond)
			continue
		}
		if frames > mix.rate {
			return
		}
		if flags&2 != 0 || data == nil {
			mix.reset()
		} else {
			mix.push(unsafe.Slice(data, int(frames)*mix.stride), send)
		}
		if reader.invoke(4, uintptr(frames)) < 0 {
			return
		}
	}
}
