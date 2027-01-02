package main

import (
	"golang.org/x/sys/windows"
	"testing"
	"unsafe"
)

// Build only temporary fixtures. Production connections remain read-only.
// Use Windows' bundled SQLite so these tests also run without sqlite3.exe.
func seedCanvasSQL(t *testing.T, path, sql string) {
	t.Helper()
	dll := windows.NewLazySystemDLL("winsqlite3.dll")
	open, execSQL, closeDB := dll.NewProc("sqlite3_open_v2"), dll.NewProc("sqlite3_exec"), dll.NewProc("sqlite3_close")
	for _, proc := range []*windows.LazyProc{open, execSQL, closeDB} {
		if e := proc.Find(); e != nil {
			t.Fatal(e)
		}
	}
	name, e := windows.BytePtrFromString(path)
	if e != nil {
		t.Fatal(e)
	}
	statement, e := windows.BytePtrFromString(sql)
	if e != nil {
		t.Fatal(e)
	}
	var db uintptr
	rc, _, _ := open.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&db)), 2|4, 0)
	if db != 0 {
		defer closeDB.Call(db)
	}
	if rc != 0 || db == 0 {
		t.Fatalf("fixture open status %d", rc)
	}
	rc, _, _ = execSQL.Call(db, uintptr(unsafe.Pointer(statement)), 0, 0, 0)
	if rc != 0 {
		t.Fatalf("fixture setup status %d", rc)
	}
}
