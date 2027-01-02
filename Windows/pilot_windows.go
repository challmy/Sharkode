package main

import (
	"context"
	"errors"
	"fmt"
	"golang.org/x/sys/windows"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"
	"unsafe"
)

func pilotProtect(b []byte, encrypt bool) ([]byte, error) { return protect(b, encrypt) }
func pilotEscape() bool                                   { v, _, _ := user.NewProc("GetAsyncKeyState").Call(27); return v&0x8000 != 0 }

func pilotWindows() []windowTarget {
	list := catalog{}
	user.NewProc("EnumWindows").Call(enumerate, uintptr(unsafe.Pointer(&list)))
	return list.entries
}

var _ pilotLocalDesktop = (*winPilot)(nil)
var _ pilotLauncher = (*winPilot)(nil)
var _ pilotSwitcher = (*winPilot)(nil)

type winPilot struct {
	reader pilotReader
	index  *pilotIndex
	opened string
	desk   winDesktop
	ocr    bool
}

func pilotNative(ocr bool) pilotDesktop { return &winPilot{ocr: ocr} }

// Only constant scripts, no model-supplied script or command line.
func pilotPS(ctx context.Context, script string, env ...string) (string, error) {
	cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", script)
	hideCanvas(cmd)
	cmd.Env = append(os.Environ(), env...)
	data, e := cmd.Output()
	return string(data), e
}

func (d *winPilot) closeReader() { d.reader.close() }

func (d *winPilot) controls(ctx context.Context, sc screenContext) string {
	ctx, cancel := context.WithTimeout(ctx, 2200*time.Millisecond)
	defer cancel()
	out, err := d.reader.read(ctx, sc, func() *exec.Cmd {
		cmd := exec.Command(filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", pilotReadScript)
		hideCanvas(cmd)
		return cmd
	})
	if err != nil {
		return ""
	}
	return out
}

const pilotReadScript = `
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
function Read-PilotControls([long]$handle,[int]$left,[int]$width,[int]$top,[int]$height){
if($handle -eq 0){
$f=[System.Windows.Automation.AutomationElement]::FocusedElement
if(!$f){return ''}
$c=$f.Current
if($c.IsPassword -or !$c.HasKeyboardFocus -or !$c.IsEnabled -or $c.IsOffscreen -or $c.ControlType.ProgrammaticName -ne 'ControlType.Edit'){return ''}
$b=$c.BoundingRectangle
$x=[int](1000*($b.X+$b.Width/2-($left))/$width)
$y=[int](1000*($b.Y+$b.Height/2-($top))/$height)
$p=$f.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
if(!$p -or $p.Current.IsReadOnly -or $p.Current.Value.Length -ne 0){return ''}
if(!$f.Current.HasKeyboardFocus){return ''}
return "EMPTY $x $y $($c.Name.Trim())"
}
$r=[System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$handle)
$f=[System.Windows.Automation.AutomationElement]::FocusedElement
if($f -and $f.Current.IsPassword){return 'PASSWORD'}
$nodes=$r.FindAll([System.Windows.Automation.TreeScope]::Descendants,[System.Windows.Automation.Automation]::ControlViewCondition)
$sb=New-Object System.Text.StringBuilder
for($i=0;$i -lt [Math]::Min(500,$nodes.Count) -and $sb.Length -lt 7500;$i++){
 try {
  $c=$nodes[$i].Current
  if($c.IsPassword -or $c.IsOffscreen -or !$c.IsEnabled){continue}
  $b=$c.BoundingRectangle
  if($b.IsEmpty -or $b.Width -lt 2 -or $b.Height -lt 2){continue}
  $x=[int](1000*($b.X+$b.Width/2-($left))/$width)
  $y=[int](1000*($b.Y+$b.Height/2-($top))/$height)
  if($x -lt 0 -or $x -gt 1000 -or $y -lt 0 -or $y -gt 1000){continue}
  $name=$c.Name.Trim().Replace([char]10,' ').Replace([char]13,' ')
  if($name.Length -eq 0 -and !$c.HasKeyboardFocus){continue}
  $role=$c.ControlType.ProgrammaticName
  $label=$name.Substring(0,[Math]::Min(180,$name.Length))
  [void]$sb.AppendLine("$x,$y $role $label focus=$($c.HasKeyboardFocus)")
 }catch{continue}
}
return $sb.ToString()
}
while($null -ne ($line=[Console]::ReadLine())){
 try{
  $q=$line.Split(' ')
  $result=Read-PilotControls $q[0] $q[1] $q[2] $q[3] $q[4]
  [Console]::WriteLine('OK:'+ [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$result)))
 }catch{[Console]::WriteLine('OK:')}
 [Console]::Out.Flush()
}
`

var pilotChanged = errors.New("画面或前台窗口已变化，已暂停操作。")

func pilotFresh(ctx context.Context, s pilotScene) bool {
	if ctx.Err() != nil || pilotEscape() || captureDesktopAccess() != nil {
		return false
	}
	fresh, e := displayGeometry(s.Screen)
	return e == nil && fresh.monitor == s.sc.monitor && fresh.window == s.sc.window && windowID(fresh.window) == s.Foreground && titleOf(fresh.window) == s.sc.title
}
func (d *winPilot) observe(ctx context.Context, id string, vision bool) (pilotScene, error) {
	scene, err := d.observeOnce(ctx, id, vision)
	if !errors.Is(err, pilotChanged) || ctx.Err() != nil || pilotEscape() {
		return scene, err
	}
	// A newly opened window may replace its splash or change its title.
	// Re-observe once before planning. Never resend a previous action.
	select {
	case <-ctx.Done():
		return scene, ctx.Err()
	case <-time.After(250 * time.Millisecond):
	}
	return d.observeOnce(ctx, id, vision)
}
func (d *winPilot) observeOnce(ctx context.Context, id string, vision bool) (pilotScene, error) {
	s := pilotScene{Screen: id, Time: time.Now().Format(time.RFC3339), Windows: map[string]string{}}
	if e := captureDesktopAccess(); e != nil {
		return s, e
	}
	sc, e := displayGeometry(id)
	if e != nil || sc.window == 0 {
		return s, pilotChanged
	}
	sc.title = titleOf(sc.window)
	s.sc = sc
	s.focus = focusedChild(sc.window)
	s.Foreground = windowID(sc.window)
	for _, w := range pilotWindows() {
		if !isDisplay(w.ID) && len(s.Windows) < 60 {
			s.Windows[w.ID] = w.App + " · " + w.Title
		}
	}
	s.Windows[s.Foreground] = filepath.Base(windowPath(sc.window)) + " · " + sc.title
	s.Controls = d.controls(ctx, sc)
	if s.Controls == "PASSWORD" {
		return s, errors.New("请在电脑上自行输入密码。")
	}
	if !pilotFresh(ctx, s) {
		return s, pilotChanged
	}
	if vision || d.ocr && strings.Count(s.Controls, "\n") < 6 {
		img, _, _, err := capturePixelsSized(sc, 0, 0, false)
		if err != nil {
			return s, err
		}
		if vision {
			s.Image = img
		}
		if d.ocr && strings.Count(s.Controls, "\n") < 6 {
			s.Controls += "\n" + pilotOCR(ctx, img)
		}
	}
	if !pilotFresh(ctx, s) {
		return s, pilotChanged
	}
	return s, nil
}

func (d *winPilot) act(ctx context.Context, s pilotScene, a pilotAction) error {
	if !pilotFresh(ctx, s) {
		return pilotChanged
	}
	if a.Tool == "type" || a.Tool == "key" || a.Tool == "replace" {
		if s.focus == 0 || s.focus != focusedChild(s.sc.window) {
			return pilotChanged
		}
		switch strings.ToLower(filepath.Base(windowPath(s.sc.window))) {
		case "cmd.exe", "powershell.exe", "pwsh.exe", "windowsterminal.exe", "conhost.exe", "regedit.exe", "credentialuibroker.exe":
			return errors.New("该窗口需手动输入。")
		}
	}
	switch a.Tool {
	case "switch":
		if _, ok := s.Windows[a.Target]; ok {
			return d.activatePilot(ctx, a.Target)
		}
	case "launch":
		started, err := d.openApp(ctx, s.Screen, a.Target)
		if err != nil {
			return err
		}
		if !started {
			return errors.New("未找到唯一匹配的开始菜单应用，请使用完整名称。")
		}
		return nil
	case "type", "replace":
		if a.Text == "" || strings.ContainsRune(a.Text, 0) {
			break
		}
		codes := utf16.Encode([]rune(a.Text))
		wrote := false
		for len(codes) > 0 {
			if win, _, _ := foreground.Call(); win != s.sc.window || ctx.Err() != nil || pilotEscape() || focusedChild(s.sc.window) != s.focus || captureDesktopAccess() != nil {
				if wrote {
					return pilotPartial
				}
				return pilotChanged
			}
			n := min(128, len(codes))
			if n < len(codes) && codes[n-1] >= 0xd800 && codes[n-1] <= 0xdbff {
				n--
			}
			var records []inputRecord
			if !wrote && a.Tool == "replace" {
				records = append(records, keyRecord(17, false, false), keyRecord(65, false, false), keyRecord(65, false, true), keyRecord(17, false, true))
			}
			for _, c := range codes[:n] {
				records = append(records, keyRecord(c, true, false), keyRecord(c, true, true))
			}
			if e := send(records); e != nil {
				return e
			}
			wrote = true
			codes = codes[n:]
		}
		return nil
	case "key":
		keys := map[string]uint16{"tab": 9, "enter": 13, "backspace": 8, "left": 37, "up": 38, "right": 39, "down": 40, "home": 36, "pageup": 33, "pagedown": 34, "end": 35, "space": 32, "volumeup": 175, "volumedown": 174, "mute": 173, "playpause": 179}
		k := strings.ToLower(a.Target)
		if code, ok := keys[k]; ok {
			return send([]inputRecord{keyRecord(code, false, false), keyRecord(code, false, true)})
		}
		if len(k) == 6 && strings.HasPrefix(k, "ctrl+") && strings.Contains("snflacvz", k[5:]) {
			code := uint16(k[5] - 32)
			return send([]inputRecord{keyRecord(17, false, false), keyRecord(code, false, false), keyRecord(code, false, true), keyRecord(17, false, true)})
		}
	case "scroll":
		if a.Steps != 0 && a.Steps >= -8 && a.Steps <= 8 {
			return send([]inputRecord{mouseRecord(0x800, uint32(a.Steps*120))})
		}
	case "activate", "click", "double", "right", "drag", "move":
		if a.Tool == "activate" {
			c, n := pilotLocate(s.Controls, a.Target)
			if n != 1 {
				return pilotRelocate
			}
			fresh := d.controls(ctx, s.sc)
			if fresh == "PASSWORD" {
				return errors.New("请在电脑上自行输入密码。")
			}
			if !pilotFresh(ctx, s) {
				return pilotChanged
			}
			match, count := pilotLocate(fresh, a.Target)
			if count != 1 || match != c {
				return pilotRelocate
			}
			a.X, a.Y = &c.x, &c.y
		}
		x, y, ok := pilotPoint(s.sc, a.X, a.Y)
		if !ok || len(s.Image) == 0 && !strings.Contains("\n"+s.Controls, fmt.Sprintf("\n%d,%d ", *a.X, *a.Y)) {
			break
		}
		if a.Tool == "activate" {
			packed := uintptr(uint32(x)) | uintptr(uint32(y))<<32
			hit, _, _ := user.NewProc("WindowFromPoint").Call(packed)
			root, _, _ := user.NewProc("GetAncestor").Call(hit, 2)
			if root != s.sc.window || !pilotFresh(ctx, s) {
				return pilotRelocate
			}
		}
		move := func(x, y int) bool {
			ok, _, _ := user.NewProc("SetCursorPos").Call(uintptr(x), uintptr(y))
			return ok != 0
		}
		if a.Tool == "drag" {
			tx, ty, valid := pilotPoint(s.sc, a.ToX, a.ToY)
			if !valid || len(s.Image) == 0 {
				break
			}
			if !move(x, y) {
				return pilotChanged
			}
			if e := send([]inputRecord{mouseRecord(2, 0)}); e != nil {
				return e
			}
			defer send([]inputRecord{mouseRecord(4, 0)})
			for i := 1; i <= 24; i++ {
				if ctx.Err() != nil || pilotEscape() || !move(x+(tx-x)*i/24, y+(ty-y)*i/24) {
					return pilotChanged
				}
				time.Sleep(12 * time.Millisecond)
			}
			return nil
		}
		if !move(x, y) {
			return pilotChanged
		}
		if a.Tool == "move" {
			return nil
		}
		down, up := uint32(2), uint32(4)
		if a.Tool == "right" {
			down, up = 8, 16
		}
		pair := []inputRecord{mouseRecord(down, 0), mouseRecord(up, 0)}
		if a.Tool == "double" {
			pair = append(pair, pair...)
		}
		return send(pair)
	}
	return errors.New("无法确认该操作或目标位置，请换个说法。")
}

func (d *winPilot) openApp(ctx context.Context, screen, name string) (bool, error) {
	if err := captureDesktopAccess(); err != nil {
		return false, err
	}
	if _, err := displayGeometry(screen); err != nil {
		return false, err
	}
	names := pilotNames(name)
	list := pilotWindows()
	id, err := pilotRunning(names, list)
	if err != nil {
		return false, err
	}
	if ctx.Err() != nil || pilotEscape() {
		return false, context.Canceled
	}
	if id != "" {
		err := d.activatePilot(ctx, id)
		if err == nil {
			d.opened = id
		}
		return true, err
	}
	exe, err := d.pilotRegistered(ctx, names)
	if err != nil {
		return false, err
	}
	if exe == "" {
		exe, err = pilotAppPaths(names)
		if err != nil {
			return false, err
		}
	}
	if exe != "" {
		if existing, err := pilotByExe(list, exe); err != nil {
			return false, err
		} else if existing != "" {
			err = d.activatePilot(ctx, existing)
			if err == nil {
				d.opened = existing
			}
			return true, err
		}
		if err := pilotStartNative(ctx, exe); err != nil {
			return false, err
		}
	} else {
		launched, err := pilotStart(ctx, name)
		if err != nil || !launched {
			return launched, err
		}
	}
	for i := 0; i < 46; i++ {
		if !pilotPoll(ctx, i, 200*time.Millisecond) || pilotEscape() {
			return true, context.Canceled
		}
		h, _, _ := foreground.Call()
		if h == 0 {
			continue
		}
		path := windowPath(h)
		if exe != "" && strings.EqualFold(path, exe) || pilotMatches(names, filepath.Base(path)) {
			d.opened = windowID(h)
			return true, nil
		}
	}
	return true, errors.New("已向 Windows 发出启动请求，尚未确认应用前台窗口，请检查电脑。")
}
func pilotStart(ctx context.Context, name string) (bool, error) {
	if strings.TrimSpace(name) == "" || strings.ContainsAny(name, "/\\:\r\n\x00") {
		return false, nil
	}
	job, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	out, e := pilotPS(job, `$ErrorActionPreference='Stop'
$key=$env:SHARK_PILOT_APP -replace '\s',''
$m=@(Get-StartApps | Where-Object { ($_.Name -replace '\s','') -eq $key })
if($m.Count -ne 1){[Console]::Write('no-match');exit 0}
$app=$m[0].AppID
if(!$app -or $app.Contains('"')){exit 1}
Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList ('"shell:AppsFolder\'+$app+'"')
[Console]::Write('started')`, "SHARK_PILOT_APP="+name)
	if e != nil || strings.TrimSpace(out) == "" {
		return false, errors.New("Windows 未能执行应用启动请求，请检查系统是否允许 PowerShell 访问开始菜单。")
	}
	return strings.TrimSpace(out) == "started", nil
}

func (d *winPilot) activatePilot(ctx context.Context, id string) error {
	if ctx.Err() != nil || pilotEscape() {
		return context.Canceled
	}
	if err := d.desk.reveal(id); err != nil {
		return err
	}
	for i := 0; i < 15; i++ {
		if !pilotPoll(ctx, i, 75*time.Millisecond) || pilotEscape() {
			return context.Canceled
		}
		h, _, _ := foreground.Call()
		if h != 0 && windowID(h) == id {
			return nil
		}
	}
	return errors.New("目标应用已运行，Windows 未允许切到前台。")
}

func (*winPilot) geometry(screen string) (screenContext, error) {
	if err := captureDesktopAccess(); err != nil {
		return screenContext{}, err
	}
	return displayGeometry(screen)
}
func (d *winPilot) openedWindow() string { return d.opened }
func (d *winPilot) controlWindow(ctx context.Context, screen, op, name, expected string) (string, error) {
	sc, e := d.geometry(screen)
	if e != nil {
		return "", e
	}
	h := sc.window
	id := windowID(h)
	if expected != "" && id != expected {
		return "", pilotChanged
	}
	if name != "" {
		names := pilotNames(name)
		list := pilotWindows()
		id, e = pilotRunning(names, list)
		if e != nil {
			return "", e
		}
		if id == "" {
			exe, err := d.pilotRegistered(ctx, names)
			if err != nil {
				return "", err
			}
			if exe != "" {
				id, e = pilotByExe(list, exe)
				if e != nil {
					return "", e
				}
			}
		}
		if id == "" {
			return "", errors.New("没有找到该应用的可操作窗口，请说出完整应用名。")
		}
		_, raw, _ := strings.Cut(id, "/")
		v, err := strconv.ParseUint(raw, 16, 64)
		if err != nil {
			return "", pilotChanged
		}
		h = uintptr(v)
	}
	if h == 0 || windowID(h) != id || !describeWindow(h, allWindows).selectable(allWindows) || ctx.Err() != nil || pilotEscape() {
		return "", pilotChanged
	}
	self, _ := os.Executable()
	path := windowPath(h)
	if path == "" || strings.EqualFold(path, self) {
		return "", errors.New("无法操作此系统窗口或被控端自身。")
	}
	if enabled, _, _ := user.NewProc("IsWindowEnabled").Call(h); enabled == 0 {
		return "", errors.New("请先处理应用中的弹窗。")
	}
	if name == "" {
		if current, _, _ := foreground.Call(); current != h {
			return "", pilotChanged
		}
	}
	if ctx.Err() != nil || pilotEscape() || windowID(h) != id {
		return "", pilotChanged
	}
	var sent uintptr
	if op == "close" {
		sent, _, _ = user.NewProc("PostMessageW").Call(h, 0x10, 0, 0)
	} else {
		cmd := map[string]uintptr{"minimize": 6, "maximize": 3, "restore": 9}[op]
		if cmd == 0 {
			return "", pilotChanged
		}
		sent, _, _ = user.NewProc("ShowWindowAsync").Call(h, cmd)
	}
	if sent == 0 {
		return "", errors.New("Windows 拒绝了窗口操作，请检查应用权限。")
	}
	for i := 0; i < 28; i++ {
		if !pilotPoll(ctx, i, 80*time.Millisecond) || pilotEscape() {
			return "", context.Canceled
		}
		visible, _, _ := user.NewProc("IsWindowVisible").Call(h)
		if windowID(h) != id || visible == 0 {
			if op == "close" {
				return "窗口已关闭或已隐藏到托盘。", nil
			}
			return "", pilotChanged
		}
		mini, _, _ := user.NewProc("IsIconic").Call(h)
		maxi, _, _ := user.NewProc("IsZoomed").Call(h)
		if op == "minimize" && mini != 0 || op == "maximize" && maxi != 0 && mini == 0 || op == "restore" && mini == 0 && maxi == 0 {
			return "窗口状态已更新。", nil
		}
	}
	return "", errors.New("窗口状态未确认，请检查是否有保存或退出提示。")
}

// Inspect only the focused control. Its value is never sent to the host or model.
func (d *winPilot) writeEmpty(ctx context.Context, s pilotScene, c pilotControl, text string) error {
	if !pilotFresh(ctx, s) || s.focus == 0 || focusedChild(s.sc.window) != s.focus {
		return pilotNoField
	}
	// HWND zero requests only an empty-field check. No input text crosses the pipe.
	probe := s.sc
	probe.window = 0
	result := d.controls(ctx, probe)
	if result != fmt.Sprintf("EMPTY %d %d %s", c.x, c.y, c.label) || !pilotFresh(ctx, s) {
		return pilotNoField
	}
	return d.act(ctx, s, pilotAction{Tool: "type", Text: text})
}

func pilotByExe(list []windowTarget, exe string) (string, error) {
	var id string
	for _, w := range list {
		if !strings.EqualFold(w.App, strings.TrimSuffix(filepath.Base(exe), filepath.Ext(exe))) {
			continue
		}
		_, raw, _ := strings.Cut(w.ID, "/")
		v, e := strconv.ParseUint(raw, 16, 64)
		if e != nil || !strings.EqualFold(windowPath(uintptr(v)), exe) {
			continue
		}
		if id != "" {
			return "", pilotAmbiguous
		}
		id = w.ID
	}
	return id, nil
}

// Z-order gives the most recent eligible app without injecting Alt+Tab.
func (d *winPilot) previousWindow(ctx context.Context, screen string) (string, error) {
	sc, e := d.geometry(screen)
	if e != nil {
		return "", e
	}
	self, _ := os.Executable()
	for _, w := range pilotWindows() {
		_, raw, _ := strings.Cut(w.ID, "/")
		v, err := strconv.ParseUint(raw, 16, 64)
		h := uintptr(v)
		if err != nil || h == sc.window || w.Minimized || w.Title == "" || w.App == "Windows" {
			continue
		}
		style, _, _ := user.NewProc("GetWindowLongW").Call(h, 0xffffffec)
		enabled, _, _ := user.NewProc("IsWindowEnabled").Call(h)
		owner, _, _ := user.NewProc("GetWindow").Call(h, 4)
		if enabled == 0 || style&0x08000080 != 0 || owner != 0 && style&0x40000 == 0 {
			continue
		}
		var cloaked uint32
		windows.NewLazySystemDLL("dwmapi.dll").NewProc("DwmGetWindowAttribute").Call(h, 14, uintptr(unsafe.Pointer(&cloaked)), 4)
		if cloaked != 0 || strings.EqualFold(windowPath(h), self) {
			continue
		}
		if now, _, _ := foreground.Call(); now != sc.window {
			return "", pilotChanged
		}
		if err = d.activatePilot(ctx, w.ID); err != nil {
			return "", err
		}
		d.opened = w.ID
		return "已切换到上一个窗口。", nil
	}
	return "", errors.New("没有找到其他可切换的窗口。")
}
