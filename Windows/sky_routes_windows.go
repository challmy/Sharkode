package main

import (
	"golang.org/x/sys/windows"
	"strings"
	"time"
	"unsafe"
)

// Windows exposes selection via the versioned policy COM interfaces.
// Do not edit the registry, hide devices or clear global app preferences.
func skyDefaultPolicy(enum *audioCOM) (*captureRoute, func()) {
	cls, _ := windows.GUIDFromString("{870AF99C-171D-4F9E-AF0D-E63DF40C2BC9}")
	iid, _ := windows.GUIDFromString("{F8679F50-850A-41CF-9C72-430F290290C8}")
	var policy *audioCOM
	hr, _, _ := windows.NewLazySystemDLL("ole32.dll").NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&cls)), 0, 23, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&policy)))
	if int32(hr) < 0 {
		policy = nil
	}
	return &captureRoute{
		read: func(role int) (string, bool) {
			var dev *audioCOM
			if enum.invoke(4, 1, uintptr(role), uintptr(unsafe.Pointer(&dev))) < 0 || dev == nil {
				return "", false
			}
			defer dev.invoke(2)
			key := skyDeviceKey(dev)
			return key, key != ""
		},
		set: func(role int, key string) bool {
			if policy == nil {
				return false
			}
			id, err := windows.UTF16PtrFromString(key)
			return err == nil && policy.invoke(13, uintptr(unsafe.Pointer(id)), uintptr(role)) >= 0
		},
	}, func() {
		if policy != nil {
			policy.invoke(2)
		}
	}
}

var (
	skyRT           = windows.NewLazySystemDLL("combase.dll")
	skyCreateString = skyRT.NewProc("WindowsCreateString")
	skyDeleteString = skyRT.NewProc("WindowsDeleteString")
	skyRawString    = skyRT.NewProc("WindowsGetStringRawBuffer")
)

func skyString(text string) uintptr {
	p, e := windows.UTF16FromString(text)
	if e != nil {
		return 0
	}
	var h uintptr
	hr, _, _ := skyCreateString.Call(uintptr(unsafe.Pointer(&p[0])), uintptr(len(p)-1), uintptr(unsafe.Pointer(&h)))
	if int32(hr) < 0 {
		return 0
	}
	return h
}

type skyAppKey struct {
	pid  uint32
	role int
}
type skyAppRoutes struct {
	factory  *audioCOM
	target   string
	old      map[skyAppKey]string
	handles  map[uint32]windows.Handle
	nextScan time.Time
}

func newSkyAppRoutes(id string) *skyAppRoutes {
	if skyRT.Load() != nil {
		return nil
	}
	for _, fn := range []*windows.LazyProc{skyCreateString, skyDeleteString, skyRawString, skyRT.NewProc("RoGetActivationFactory")} {
		if fn.Find() != nil {
			return nil
		}
	}
	name := skyString("Windows.Media.Internal.AudioPolicyConfig")
	if name == 0 {
		return nil
	}
	defer skyDeleteString.Call(name)
	for _, key := range []string{"ab3d4648-e242-459f-b02f-541c70306324", "2a59116d-6c4f-45e0-a74f-707e3fef9258"} {
		iid, _ := windows.GUIDFromString("{" + key + "}")
		var f *audioCOM
		hr, _, _ := skyRT.NewProc("RoGetActivationFactory").Call(name, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&f)))
		if int32(hr) >= 0 && f != nil {
			return &skyAppRoutes{factory: f, target: `\\?\SWD#MMDEVAPI#` + id + `#{2eef81be-33fa-4800-9670-1cd474972c3f}`, old: map[skyAppKey]string{}, handles: map[uint32]windows.Handle{}}
		}
	}
	return nil
}
func (a *skyAppRoutes) get(k skyAppKey) string {
	var h uintptr
	if a.factory.invoke(26, uintptr(k.pid), 1, uintptr(k.role), uintptr(unsafe.Pointer(&h))) < 0 || h == 0 {
		return ""
	}
	defer skyDeleteString.Call(h)
	var n uint32
	p, _, _ := skyRawString.Call(h, uintptr(unsafe.Pointer(&n)))
	if p == 0 || n == 0 || n > 4096 {
		return ""
	}
	return windows.UTF16ToString(unsafe.Slice((*uint16)(unsafe.Pointer(p)), int(n)))
}
func (a *skyAppRoutes) set(k skyAppKey, text string) bool {
	h := skyString(text)
	if h == 0 {
		return false
	}
	defer skyDeleteString.Call(h)
	return a.factory.invoke(25, uintptr(k.pid), 1, uintptr(k.role), h) >= 0
}
func (a *skyAppRoutes) sync() {
	if a == nil || time.Now().Before(a.nextScan) {
		return
	}
	a.nextScan = time.Now().Add(time.Second)
	snap, e := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if e != nil {
		return
	}
	defer windows.CloseHandle(snap)
	var pe windows.ProcessEntry32
	pe.Size = uint32(unsafe.Sizeof(pe))
	for e = windows.Process32First(snap, &pe); e == nil; e = windows.Process32Next(snap, &pe) {
		name := windows.UTF16ToString(pe.ExeFile[:])
		if !strings.EqualFold(name, "ChatGPT.exe") && !strings.EqualFold(name, "Skydive.exe") {
			continue
		}
		pid := pe.ProcessID
		if _, seen := a.handles[pid]; seen {
			continue
		}
		h, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
		if err != nil {
			continue
		}
		a.handles[pid] = h
		// Only replace explicit, restorable capture overrides. Apps using
		// the system default inherit the session route without a persistent write.
		var before [3]string
		for role := range before {
			before[role] = a.get(skyAppKey{pid, role})
		}
		for role, prev := range before {
			if !strings.HasSuffix(strings.ToLower(prev), "#{2eef81be-33fa-4800-9670-1cd474972c3f}") || strings.EqualFold(prev, a.target) {
				continue
			}
			k := skyAppKey{pid, role}
			if a.set(k, a.target) {
				a.old[k] = prev
			}
		}
	}
}
func (a *skyAppRoutes) close() {
	if a == nil {
		return
	}
	for k, prev := range a.old {
		if state, e := windows.WaitForSingleObject(a.handles[k.pid], 0); e == nil && state == uint32(windows.WAIT_TIMEOUT) && strings.EqualFold(a.get(k), a.target) {
			for attempt := 0; attempt < 3; attempt++ {
				if !strings.EqualFold(a.get(k), a.target) {
					break
				}
				if a.set(k, prev) && strings.EqualFold(a.get(k), prev) {
					break
				}
				time.Sleep(30 * time.Millisecond)
			}
		}
	}
	for _, h := range a.handles {
		windows.CloseHandle(h)
	}
	a.factory.invoke(2)
}
