package main

import "testing"

func TestCaptureRouteRestore(t *testing.T) {
	initial := [3]string{"usb", "usb", "headset"}
	for _, failure := range []int{-1, 0, 1, 2} {
		devices := initial
		r := captureRoute{
			read: func(i int) (string, bool) { return devices[i], true },
			set: func(i int, key string) bool {
				if failure == i && key == "cable" {
					return false
				}
				devices[i] = key
				if i == 0 {
					devices[1] = key
				}
				return true
			},
		}
		if r.take("cable") != (failure == -1 || failure == 1) {
			t.Fatal("take", failure)
		}
		if !r.restore() || devices != initial {
			t.Fatal("rollback", failure, devices)
		}
	}
}
func TestCaptureRoutePreservesChanges(t *testing.T) {
	d := [3]string{"cable", "mic", "headset"}
	writes := 0
	r := captureRoute{
		read: func(i int) (string, bool) { return d[i], true },
		set:  func(i int, k string) bool { writes++; d[i] = k; return true },
	}
	if !r.take("cable") || writes != 2 {
		t.Fatal("did not skip preselected role")
	}
	d[2] = "manual"
	if r.selected() || !r.restore() || d != [3]string{"cable", "mic", "manual"} {
		t.Fatal("lost user selection", d)
	}
	d[2] = ""
	if r.take("cable") || writes != 3 {
		t.Fatal("partial snapshot")
	}
}
