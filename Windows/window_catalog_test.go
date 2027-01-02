package main

import "testing"

func TestWindowSelection(t *testing.T) {
	for _, tc := range []struct {
		name string
		w    catalogWindow
		want bool
	}{
		{"open", catalogWindow{visible: true, bounds: true, title: "Document"}, true},
		{"minimized", catalogWindow{visible: true, minimized: true, title: "Document"}, true},
		{"titled desktop", catalogWindow{visible: true, bounds: true, title: "Program Manager", class: "Progman"}, false},
		{"titled taskbar", catalogWindow{visible: true, bounds: true, title: "Taskbar", class: "Shell_TrayWnd"}, false},
		{"titled tool", catalogWindow{visible: true, bounds: true, title: "StatusBarWnd", extended: 0x80}, false},
		{"titled overlay", catalogWindow{visible: true, bounds: true, title: "Input", extended: 0x08000000}, false},
		{"titled child", catalogWindow{visible: true, bounds: true, title: "Pane", style: 0x40000000}, false},
		{"explorer folder", catalogWindow{visible: true, bounds: true, title: "Program Manager", class: "CabinetWClass"}, true},
		{"notepad save as", catalogWindow{visible: true, bounds: true, title: "Save as", class: "#32770", owned: true, style: 0x96cc02c4, extended: 0x10101}, true},
		{"standalone standard dialog", catalogWindow{visible: true, bounds: true, title: "Login", class: "#32770"}, true},
		{"owned dialog", catalogWindow{visible: true, bounds: true, title: "Save as", class: "#32770", owned: true, extended: 0x80}, true},
		{"owned popup", catalogWindow{visible: true, bounds: true, title: "Sign in", owned: true}, true},
		{"cloaked host", catalogWindow{visible: true, bounds: true, title: "Settings", cloaked: true}, false},
		{"cloaked untitled", catalogWindow{visible: true, bounds: true, style: 0xc00000, cloaked: true}, false},
		{"nonactivating dialog", catalogWindow{visible: true, bounds: true, title: "Hint", class: "#32770", extended: 0x08000080}, false},
		{"hidden tray", catalogWindow{title: "Tray"}, false},
		{"untitled resizable", catalogWindow{visible: true, bounds: true, style: 0x40000}, true},
		{"untitled app", catalogWindow{visible: true, bounds: true, extended: 0x40000}, true},
		{"untitled borderless", catalogWindow{visible: true, bounds: true, large: true, style: 0x80000000}, true},
		{"toolbar", catalogWindow{visible: true, bounds: true, style: 0xc00000, extended: 0x80}, false},
		{"shell", catalogWindow{visible: true, bounds: true, style: 0xc00000, class: "WorkerW"}, false},
		{"empty bounds", catalogWindow{visible: true, title: "empty"}, false},
		{"overlay", catalogWindow{visible: true, bounds: true, large: true, style: 0x80000000, extended: 0x08000000}, false},
	} {
		if tc.w.selectable(smartWindows) != tc.want {
			t.Error(tc.name)
		}
	}
}

func TestWindowListModes(t *testing.T) {
	for _, tc := range []struct {
		name                   string
		w                      catalogWindow
		original, basic, smart bool
	}{
		{"desktop", catalogWindow{class: "Progman"}, true, false, false},
		{"worker", catalogWindow{class: "WorkerW"}, true, false, false},
		{"primary taskbar", catalogWindow{class: "Shell_TrayWnd"}, true, false, false},
		{"secondary taskbar", catalogWindow{class: "Shell_SecondaryTrayWnd"}, true, false, false},
		{"folder", catalogWindow{class: "CabinetWClass"}, true, true, true},
		{"minimized app", catalogWindow{minimized: true, cloaked: true, extended: 0x80}, true, true, true},
		{"cloaked", catalogWindow{cloaked: true}, true, true, false},
		{"nonactivating tool", catalogWindow{extended: 0x08080088}, true, true, false},
		{"menu", catalogWindow{class: "#32768"}, true, true, false},
		{"tooltip", catalogWindow{class: "tooltips_class32"}, true, true, false},
		{"tool window", catalogWindow{extended: 0x10180}, true, true, false},
		{"standard tool dialog", catalogWindow{class: "#32770", extended: 0x10180}, true, true, true},
		{"cloaked dialog", catalogWindow{class: "#32770", cloaked: true}, true, true, false},
		{"owned tool dialog", catalogWindow{class: "#32770", extended: 0x10180, owned: true}, true, true, true},
		{"save dialog", catalogWindow{class: "#32770", extended: 0x10101, owned: true}, true, true, true},
	} {
		w := tc.w
		w.visible, w.bounds, w.title = true, !w.minimized, "same title"
		for mode, want := range map[windowListMode]bool{allWindows: tc.original, basicWindows: tc.basic, smartWindows: tc.smart} {
			if w.selectable(mode) != want {
				t.Errorf("%s mode %d: want %v", tc.name, mode, want)
			}
		}
	}
}
