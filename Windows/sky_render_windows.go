package main

import (
	"golang.org/x/sys/windows"
	"runtime"
	"unsafe"
)

// The WebRTC callback feeds a separate bounded playout queue. The receiver
// only acknowledges frames accepted by the device, never a speculative enqueue.
type skyRender struct {
	owner    uintptr
	identity string
	input    chan []byte
	result   chan skyWriteResult
	done     chan struct{}
	fallback skyOutput
}

func startSkyRender(id, owner uintptr, identity string) *skyRender {
	r := &skyRender{owner: owner, identity: identity, input: make(chan []byte), result: make(chan skyWriteResult), done: make(chan struct{})}
	go r.play(id)
	select {
	case <-r.done:
		return nil
	case <-r.result:
		return r
	}
}
func (r *skyRender) alive() bool { return keepSkyOwner(&r.owner, &r.identity) }
func (r *skyRender) close() {
	if r.fallback != nil {
		r.fallback.close()
		return
	}
	close(r.input)
	<-r.done
}
func (r *skyRender) write(b []byte) skyWriteResult {
	if r.fallback != nil {
		return r.fallback.write(b)
	}
	r.input <- b
	result := <-r.result
	if result != skyFailed {
		return result
	}
	// Release an invalidated device before reopening. Resolve again, never
	// redirect the microphone to the system speakers or repeat a prior frame.
	<-r.done
	id, ok := skyDeviceID()
	if !ok || !r.alive() {
		return skyFailed
	}
	r.fallback, _ = openWaveCable(id, r.owner, r.identity)
	if r.fallback == nil {
		return skyFailed
	}
	return skyBusy
}

func (r *skyRender) play(id uintptr) {
	defer close(r.done)
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if windows.CoInitializeEx(0, windows.COINIT_MULTITHREADED) != nil {
		return
	}
	defer windows.CoUninitialize()
	if !cableName(id) {
		return
	}
	dev := skyEndpoint(0, id)
	if dev == nil {
		return
	}
	defer dev.invoke(2)
	if !cableName(id) {
		return
	}
	clientID, _ := windows.GUIDFromString("{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}")
	renderID, _ := windows.GUIDFromString("{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}")
	var client, render *audioCOM
	if dev.invoke(3, uintptr(unsafe.Pointer(&clientID)), 23, 0, uintptr(unsafe.Pointer(&client))) < 0 || client == nil {
		return
	}
	defer client.invoke(2)
	// Shared WASAPI, native PCM16 input, let Windows resample to the cable mix.
	const convertPCM = 0x80000000
	const srcQuality = 0x08000000
	format := skyWaveFormat{tag: 1, channels: 1, rate: 16000, bytes: 32000, align: 2, bits: 16}
	if client.invoke(3, 0, convertPCM|srcQuality, 1000000, 0, uintptr(unsafe.Pointer(&format)), 0) < 0 {
		return
	}
	var size uint32
	if client.invoke(4, uintptr(unsafe.Pointer(&size))) < 0 || size < 320 {
		return
	}
	if client.invoke(14, uintptr(unsafe.Pointer(&renderID)), uintptr(unsafe.Pointer(&render))) < 0 || render == nil {
		return
	}
	defer render.invoke(2)
	if !r.alive() || !cableName(id) {
		return
	}
	r.result <- skyQueued
	started := false
	for b := range r.input {
		result := writeSkyPCM(client, render, size, b)
		if result == skyQueued && !started {
			if client.invoke(10) < 0 {
				result = skyFailed
			} else {
				started = true
				defer client.invoke(11)
			}
		}
		r.result <- result
		if result == skyFailed {
			return
		}
	}
}

func writeSkyPCM(client, render *audioCOM, size uint32, b []byte) skyWriteResult {
	var padding uint32
	if len(b) != 640 || client.invoke(6, uintptr(unsafe.Pointer(&padding))) < 0 || padding > size {
		return skyFailed
	}
	if size-padding < 320 {
		return skyBusy
	}
	var dst *byte
	if render.invoke(3, 320, uintptr(unsafe.Pointer(&dst))) < 0 || dst == nil {
		return skyFailed
	}
	copy(unsafe.Slice(dst, 640), b)
	if render.invoke(4, 320, 0) < 0 {
		return skyFailed
	}
	return skyQueued
}
