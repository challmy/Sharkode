package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// Resolve the registered shortcut through IShellLinkW. Never start the link
// itself: only a local executable without shortcut arguments is eligible.
func pilotLinkTarget(path string) string {
	cls, _ := windows.GUIDFromString("{00021401-0000-0000-C000-000000000046}")
	iid, _ := windows.GUIDFromString("{000214F9-0000-0000-C000-000000000046}")
	persist, _ := windows.GUIDFromString("{0000010B-0000-0000-C000-000000000046}")
	var l, f *audioCOM
	hr, _, _ := windows.NewLazySystemDLL("ole32.dll").NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&cls)), 0, 1, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&l)))
	if int32(hr) < 0 || l == nil {
		return ""
	}
	defer l.invoke(2)
	if l.invoke(0, uintptr(unsafe.Pointer(&persist)), uintptr(unsafe.Pointer(&f))) < 0 || f == nil {
		return ""
	}
	defer f.invoke(2)
	p, err := windows.UTF16PtrFromString(path)
	if err != nil || f.invoke(5, uintptr(unsafe.Pointer(p)), 0) < 0 {
		return ""
	}
	var buf [32768]uint16
	if l.invoke(10, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf))) < 0 || buf[0] != 0 {
		return ""
	}
	if l.invoke(3, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 4) != 0 {
		return ""
	}
	exe := windows.UTF16ToString(buf[:])
	if !filepath.IsAbs(exe) || len(filepath.VolumeName(exe)) != 2 || !strings.EqualFold(filepath.Ext(exe), ".exe") {
		return ""
	}
	if st, e := os.Stat(exe); e != nil || !st.Mode().IsRegular() {
		return ""
	}
	return filepath.Clean(exe)
}

// Only shortcut names are cached. Resolve the matching link again at use time.
type pilotIndex struct {
	ready chan struct{}
	links map[string][]string
}

var currentIndex atomic.Pointer[pilotIndex]

func (d *winPilot) prepareApps(ctx context.Context) {
	idx := currentIndex.Load()
	if idx == nil {
		next := &pilotIndex{ready: make(chan struct{}), links: make(map[string][]string)}
		if currentIndex.CompareAndSwap(nil, next) {
			idx = next
			go func() {
				defer close(next.ready)
				scan, cancel := context.WithTimeout(context.Background(), 4*time.Second)
				defer cancel()
				if err := next.scan(scan); err != nil {
					next.links = nil
					currentIndex.CompareAndSwap(next, nil)
					return
				}
				time.AfterFunc(45*time.Second, func() { currentIndex.CompareAndSwap(next, nil) })
			}()
		} else {
			idx = currentIndex.Load()
		}
	}
	d.index = idx
}
func (index *pilotIndex) scan(ctx context.Context) error {
	for _, folder := range []*windows.KNOWNFOLDERID{windows.FOLDERID_Programs, windows.FOLDERID_CommonPrograms, windows.FOLDERID_Desktop, windows.FOLDERID_PublicDesktop} {
		root, err := windows.KnownFolderPath(folder, 0)
		if err != nil || len(filepath.VolumeName(root)) != 2 {
			continue
		}
		err = filepath.WalkDir(root, func(path string, d fs.DirEntry, e error) error {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if e != nil {
				return nil
			}
			if d.IsDir() {
				if path != root && (folder == windows.FOLDERID_Desktop || folder == windows.FOLDERID_PublicDesktop || d.Type()&os.ModeSymlink != 0) {
					return fs.SkipDir
				}
				return nil
			}
			ext := filepath.Ext(d.Name())
			if !d.Type().IsRegular() || !strings.EqualFold(ext, ".lnk") {
				return nil
			}
			key := pilotAppKey(strings.TrimSuffix(d.Name(), ext))
			index.links[key] = append(index.links[key], path)
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}
func (d *winPilot) pilotRegistered(ctx context.Context, names []string) (string, error) {
	if d.index == nil {
		d.prepareApps(ctx)
	}
	if d.index == nil {
		return "", nil
	}
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case <-d.index.ready:
	}
	var paths []string
	seen := map[string]bool{}
	for _, name := range names {
		for _, path := range d.index.links[name] {
			if !seen[path] {
				seen[path] = true
				paths = append(paths, path)
			}
		}
	}
	if len(paths) == 0 {
		return "", nil
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := windows.NewLazySystemDLL("ole32.dll")
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 2)
	if int32(hr) < 0 {
		return "", nil
	}
	defer ole.NewProc("CoUninitialize").Call()
	var found string
	for _, path := range paths {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		if info, e := os.Lstat(path); e != nil || !info.Mode().IsRegular() {
			continue
		}
		exe := pilotLinkTarget(path)
		if exe == "" {
			continue
		}
		if found != "" && !strings.EqualFold(found, exe) {
			return "", pilotAmbiguous
		}
		found = exe
	}
	return found, nil
}

// App Paths is a registered executable catalog, not a command search path.
func pilotAppPaths(names []string) (string, error) {
	var found string
	for _, root := range []registry.Key{registry.CURRENT_USER, registry.LOCAL_MACHINE} {
		for _, view := range []uint32{registry.WOW64_64KEY, registry.WOW64_32KEY} {
			for _, name := range names {
				if name == "" || strings.ContainsAny(name, "/\\:\x00") {
					continue
				}
				key, err := registry.OpenKey(root, `Software\Microsoft\Windows\CurrentVersion\App Paths\`+name+".exe", registry.QUERY_VALUE|view)
				if err != nil {
					continue
				}
				exe, kind, err := key.GetStringValue("")
				key.Close()
				if err != nil {
					continue
				}
				if kind == registry.EXPAND_SZ {
					exe, err = registry.ExpandString(exe)
					if err != nil {
						continue
					}
				}
				exe = strings.Trim(exe, "\"")
				if !filepath.IsAbs(exe) || len(filepath.VolumeName(exe)) != 2 || !strings.EqualFold(filepath.Base(exe), name+".exe") {
					continue
				}
				if info, e := os.Stat(exe); e != nil || !info.Mode().IsRegular() {
					continue
				}
				if found != "" && !strings.EqualFold(found, exe) {
					return "", pilotAmbiguous
				}
				found = exe
			}
		}
	}
	return found, nil
}

func pilotStartNative(ctx context.Context, exe string) error {
	if ctx.Err() != nil || pilotEscape() {
		return context.Canceled
	}
	if err := captureDesktopAccess(); err != nil {
		return err
	}
	p, err := windows.UTF16PtrFromString(exe)
	if err != nil {
		return err
	}
	dir, _ := windows.UTF16PtrFromString(filepath.Dir(exe))
	if err := windows.ShellExecute(0, windows.StringToUTF16Ptr("open"), p, nil, dir, windows.SW_SHOWNORMAL); err != nil {
		return errors.New("Windows 拒绝启动应用，请检查程序权限。")
	}
	return nil
}

// IAudioEndpointVolume on the default multimedia playback device.
// -1 and -2 explicitly set/clear mute; never toggle a state blindly.
func (d *winPilot) adjustLevel(ctx context.Context, order pilotLevel) (string, error) {
	if order.light {
		return pilotBrightness(ctx, order)
	}
	amount := order.value
	fail := errors.New("无法确认 Windows 默认播放设备的音量。")
	if amount < -100 || amount > 100 {
		return "", fail
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := windows.NewLazySystemDLL("ole32.dll")
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 0)
	if int32(hr) < 0 {
		return "", fail
	}
	defer ole.NewProc("CoUninitialize").Call()
	cls, _ := windows.GUIDFromString("{BCDE0395-E52F-467C-8E3D-C4579291692E}")
	iid, _ := windows.GUIDFromString("{A95664D2-9614-4F35-A746-DE8DB63617E6}")
	volumeID, _ := windows.GUIDFromString("{5CDF2C82-841E-4546-9722-0CF74078229A}")
	var enum, dev, volume *audioCOM
	hr, _, _ = ole.NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&cls)), 0, 1, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&enum)))
	if int32(hr) < 0 {
		return "", fail
	}
	defer enum.invoke(2)
	if enum.invoke(4, 0, 1, uintptr(unsafe.Pointer(&dev))) < 0 {
		return "", fail
	}
	defer dev.invoke(2)
	if dev.invoke(3, uintptr(unsafe.Pointer(&volumeID)), 23, 0, uintptr(unsafe.Pointer(&volume))) < 0 {
		return "", fail
	}
	defer volume.invoke(2)
	if ctx.Err() != nil || pilotEscape() || captureDesktopAccess() != nil {
		return "", fail
	}
	if order.read || order.relative {
		var current float32
		if volume.invoke(9, uintptr(unsafe.Pointer(&current))) < 0 {
			return "", fail
		}
		n := int(math.Round(float64(current) * 100))
		if order.read {
			var muted int32
			if volume.invoke(15, uintptr(unsafe.Pointer(&muted))) < 0 {
				return "", fail
			}
			if muted != 0 {
				return fmt.Sprintf("系统音量 %d%%，已静音。", n), nil
			}
			return fmt.Sprintf("系统音量 %d%%。", n), nil
		}
		amount = max(0, min(100, n+amount))
	}
	if amount < 0 {
		var state int32
		var want uintptr
		if amount == -1 {
			want = 1
		}
		if volume.invoke(14, want, 0) < 0 || volume.invoke(15, uintptr(unsafe.Pointer(&state))) < 0 || uintptr(state) != want {
			return "", fail
		}
		if want == 1 {
			return "已静音。", nil
		}
		return "已取消静音。", nil
	}
	if runtime.GOARCH == "arm64" {
		return "", errors.New("此架构暂不支持精确设置音量。")
	}
	var result float32
	if volume.invoke(7, uintptr(math.Float32bits(float32(amount)/100)), 0) < 0 || volume.invoke(9, uintptr(unsafe.Pointer(&result))) < 0 || math.Abs(float64(result)*100-float64(amount)) > 1 {
		return "", fail
	}
	return fmt.Sprintf("系统音量已调至 %.0f%%。", result*100), nil
}

// WMI brightness is not indexed by the remote display ID. Only operate
// when there is one screen and a unique matching active WMI endpoint.
func pilotBrightness(ctx context.Context, order pilotLevel) (string, error) {
	if ctx.Err() != nil || pilotEscape() || captureDesktopAccess() != nil {
		return "", context.Canceled
	}
	if len(monitors()) != 1 {
		return "", errors.New("多屏环境无法唯一确定亮度设备，请在电脑上调节。")
	}
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	mode := "set"
	if order.read {
		mode = "read"
	} else if order.relative {
		mode = "delta"
	}
	out, e := pilotPS(ctx, `
$ErrorActionPreference='Stop'
function Levels { Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightness | Where-Object Active }
$list=@(Levels)
if($list.Count -ne 1){exit 1}
$item=$list[0]
if($env:PILOT_MODE -eq 'read'){[Console]::Write([int]$item.CurrentBrightness);exit}
$device=@(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightnessMethods | Where-Object { $_.Active -and $_.InstanceName -eq $item.InstanceName })
if($device.Count -ne 1){exit 1}
$value=[int]$env:PILOT_LEVEL
if($env:PILOT_MODE -eq 'delta'){$value+=[int]$item.CurrentBrightness}
$value=[Math]::Max(1,[Math]::Min(100,$value))
$result=Invoke-CimMethod -InputObject $device[0] -MethodName WmiSetBrightness -Arguments @{Timeout=[uint32]0;Brightness=[byte]$value}
if($result.ReturnValue -ne 0){exit 1}
for($i=0;$i -lt 6;$i++){
 Start-Sleep -Milliseconds 120
 $now=@(Levels)
 if($now.Count -ne 1 -or $now[0].InstanceName -ne $item.InstanceName){exit 1}
 if([Math]::Abs([int]$now[0].CurrentBrightness-$value) -le 1){[Console]::Write([int]$now[0].CurrentBrightness);exit}
}
exit 1`, "PILOT_MODE="+mode, "PILOT_LEVEL="+strconv.Itoa(order.value))
	n, err := strconv.Atoi(strings.TrimSpace(out))
	if e != nil || err != nil || n < 0 || n > 100 {
		return "", errors.New("无法确认屏幕亮度，请检查显示器是否支持 Windows 亮度控制。")
	}
	return fmt.Sprintf("当前屏幕亮度 %d%%。", n), nil
}
