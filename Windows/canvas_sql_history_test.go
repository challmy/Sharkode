package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDatabaseCatalog(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, base)
	}
	setup := func(rel, sql string) {
		path := filepath.Join(base, filepath.FromSlash(rel))
		if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
			t.Fatal(e)
		}
		seedCanvasSQL(t, path, sql)
	}
	setup("Cursor/User/globalStorage/state.vscdb", `
 CREATE TABLE cursorDiskKV(key TEXT PRIMARY KEY,value BLOB);
 INSERT INTO cursorDiskKV VALUES
 ('composerData:a','{"composerId":"a","name":"inline","lastUpdatedAt":1760000000000,"conversation":[{"type":1,"text":"ask"},{"type":2,"text":"answer"},{"type":3,"text":"hidden"}]}'),
 ('composerData:b','{"composerId":"b","name":"split","fullConversationHeadersOnly":[{"bubbleId":"2"},{"bubbleId":"1"}]}'),
 ('composerData:c','{"composerId":"c","isArchived":true}'),
 ('bubbleId:b:1','{"type":2,"text":"**reply**"}'),
 ('bubbleId:b:2','{"type":1,"text":"go"}'),
 ('bubbleId:a:2','{"type":1,"text":"hidden"}');`)
	setup("CherryStudio/Data/agents.db", `
 CREATE TABLE sessions(id TEXT PRIMARY KEY,name TEXT,updated_at TEXT);
 CREATE TABLE session_messages(id TEXT,session_id TEXT,role TEXT,content TEXT,created_at TEXT);
 INSERT INTO sessions VALUES ('y','agent','2026-12-25T12:00:00.000Z');
 INSERT INTO session_messages VALUES
 ('1','y','user','{"blocks":[{"type":"main_text","content":"question"}]}','1'),
 ('2','y','assistant','{"blocks":[{"type":"thinking","content":"hidden"},{"type":"main_text","content":"answer Bearer abcdefghijklmnop"},{"type":"tool","content":"hidden"}]}','2'),
 ('3','y','system','{"blocks":[{"type":"main_text","content":"hidden"}]}','3');`)
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	c.call = func(string, object) (object, error) { return object{"data": []any{}}, nil }
	run := func(op, id string) object {
		raw, _ := json.Marshal(object{"_0": object{"session": h.instance, "op": op, "thread": id, "chatOptions": map[string]string{"list": "includeWindows"}[op]}})
		r := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(r["state"])["_0"])["agentPage"])
	}
	for _, key := range []string{canvasEditors, canvasCherry} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	run("list", "")
	if len(c.editors) != 0 || sharingPreference(canvasCherry) {
		t.Fatal("default")
	}
	on := true
	panelSwitch(canvasEditors, &on)
	run("list", "")
	if len(c.editors) != 2 {
		t.Fatal("cursor count", len(c.editors))
	}
	panelSwitch(canvasCherry, &on)
	run("list", "")
	if len(c.editors) != 3 {
		t.Fatal("agent count", len(c.editors))
	}
	for id, r := range c.editors {
		p := run("read", id)
		rows, _ := p["lines"].([]object)
		if len(rows) != 2 || rows[0]["role"] != "user" || rows[1]["role"] != "assistant" {
			t.Fatal(p)
		}
		b, _ := json.Marshal(p)
		if strings.Contains(string(b), "hidden") || strings.Contains(string(b), "abcdefghijklmnop") {
			t.Fatal("unfiltered")
		}
		if r.native == "b" && rows[1]["text"] != "**reply**" {
			t.Fatal(rows)
		}
		if r.native != "b" && r.summary["updated"].(int64) == 0 {
			t.Fatal("bad timestamp")
		}
		if run("send", id) != nil {
			t.Fatal("write allowed")
		}
	}
	on = false
	panelSwitch(canvasCherry, &on)
	panelSwitch(canvasEditors, &on)
	for id := range c.editors {
		if run("read", id) != nil {
			t.Fatal("revocation")
		}
	}
}

func TestCursorHeaders(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "state.vscdb")
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	run := func(sql string) {
		seedCanvasSQL(t, path, sql)
	}
	run(`CREATE TABLE cursorDiskKV(key TEXT PRIMARY KEY,value BLOB);
 INSERT INTO cursorDiskKV VALUES
 ('composerData:c','{"composerId":"c","fullConversationHeadersOnly":[{"bubbleId":"first"},{"bubbleId":"x"},{"bubbleId":"y"},{"bubbleId":"last"},{"bubbleId":"last"}]}'),
 ('bubbleId:c:x','{"type":2,"text":"other session","composerId":"other"}'),
 ('bubbleId:c:y','{"type":2,"text":"other bubble","bubbleId":"wrong"}'),
 ('bubbleId:c:last','{"type":2,"text":"answer"}'),
 ('composerData:p','{"composerId":"p","conversation":[{"bubbleId":"q","type":1},{"bubbleId":"a","type":2,"text":"inline"}],"fullConversationHeadersOnly":[{"bubbleId":"q"},{"bubbleId":"a"}]}'),
 ('bubbleId:p:q','{"type":1,"text":"question"}'),
 ('bubbleId:p:branch','{"type":2,"text":"other branch"}');`)
	r := editorRecord{native: "c", path: "state.vscdb", provider: "Cursor"}
	before, _ := r.databaseMessages(root)
	run(`INSERT INTO cursorDiskKV VALUES('bubbleId:c:first','{"type":1,"text":"first"}');`)
	after, partial := r.databaseMessages(root)
	if !partial || len(before) != 1 || len(after) != 2 || before[0].ID != after[1].ID || after[0].Text != "first" || after[1].Text != "answer" {
		t.Errorf("expected stable unique messages, got %v then %v", before, after)
	}
	r.native = "p"
	mixed, partial := r.databaseMessages(root)
	if partial || len(mixed) != 2 || mixed[0].Text != "question" || mixed[1].Text != "inline" {
		t.Errorf("incomplete mixed history: %v", mixed)
	}
	var sql strings.Builder
	sql.WriteString("BEGIN;")
	headers := []object{}
	for i := 0; i < 1502; i++ {
		key := fmt.Sprintf("%04d", i)
		headers = append(headers, object{"bubbleId": key})
		fmt.Fprintf(&sql, `INSERT INTO cursorDiskKV VALUES('bubbleId:long:%s','{"type":2,"text":"reply %s"}');`, key, key)
	}
	data, _ := json.Marshal(object{"composerId": "long", "fullConversationHeadersOnly": headers})
	fmt.Fprintf(&sql, "INSERT INTO cursorDiskKV VALUES('composerData:long','%s');COMMIT;", data)
	run(sql.String())
	r.native = "long"
	started := time.Now()
	all, partial := r.databaseMessages(root)
	if !partial || len(all) != 1500 || all[0].Text != "reply 0002" || all[1499].Text != "reply 1501" {
		t.Fatalf("window length %d", len(all))
	}
	t.Logf("read 1500/1502 using SQLite in %v", time.Since(started))
	for end := 1500; end > 0; {
		q := canvasRequest{}
		if end < len(all) {
			q.Before = all[end].ID
		}
		page, more, partial := canvasLocalPage(all, q)
		if partial || len(page) == 0 || more != (end > len(page)) {
			t.Fatal("cursor at", end)
		}
		for i, row := range page {
			if row["text"] != fmt.Sprintf("reply %04d", 2+end-len(page)+i) {
				t.Fatal("wrong page", end, i)
			}
		}
		end -= len(page)
	}
	// Each row carries about 3 MiB of irrelevant metadata. SQLite key order
	// is oldest first, so a plain IN query would lose the newest response.
	run(`INSERT INTO cursorDiskKV VALUES('composerData:heavy','{"composerId":"heavy","fullConversationHeadersOnly":[{"bubbleId":"0"},{"bubbleId":"1"},{"bubbleId":"2"},{"bubbleId":"3"},{"bubbleId":"4"},{"bubbleId":"5"},{"bubbleId":"6"}]}');
 WITH RECURSIVE counter(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM counter WHERE i<6)
 INSERT INTO cursorDiskKV SELECT 'bubbleId:heavy:'||i,'{"type":2,"text":"r'||i||'","extra":"'||hex(zeroblob(1572864))||'"}' FROM counter;`)
	r.native = "heavy"
	heavy, partial := r.databaseMessages(root)
	if !partial || len(heavy) != 5 || heavy[0].Text != "r2" || heavy[4].Text != "r6" {
		t.Fatalf("budget dropped newest reply %v", heavy)
	}
	// The same page boundary must survive when the oldest record arrives late.
	point := canvasRequest{Before: before[0].ID}
	older, _, _ := canvasLocalPage(after, point)
	if len(older) != 1 || older[0]["text"] != "first" {
		t.Fatal("late write", older)
	}
}

func TestCursorRecentUpdate(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("APPDATA", base)
	path := filepath.Join(base, "Cursor", "User", "globalStorage", "state.vscdb")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	seedCanvasSQL(t, path, `
 CREATE TABLE cursorDiskKV(key TEXT PRIMARY KEY,value BLOB);
 INSERT INTO cursorDiskKV VALUES('composerData:old','{}');
 WITH RECURSIVE nums(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM nums WHERE n<200)
 INSERT INTO cursorDiskKV SELECT 'composerData:'||n,'{"composerId":"'||n||'","updatedAt":1700000000}' FROM nums;
 UPDATE cursorDiskKV SET value=CAST('{"composerId":"old","lastUpdatedAt":1780000000000,"name":"recent","conversation":[{"type":1,"text":"body"}]}' AS BLOB) WHERE key='composerData:old';
 INSERT INTO cursorDiskKV VALUES ('composerData:bad','{'),('composerData:hidden','{"composerId":"hidden","isArchived":true,"updatedAt":1790000000}');`)
	c := canvasClient{}
	start := time.Now()
	rows := c.discoverEditors(context.Background(), object{})
	t.Log("catalog", len(rows), time.Since(start))
	if len(rows) != 32 || rows[0]["title"] != "recent" {
		t.Fatal("updated thread missing")
	}
	root := editorRoot()
	defer root.Close()
	if lines, partial := c.editors[cs(rows[0]["id"])].databaseMessages(root); partial || len(lines) != 1 || lines[0].Text != "body" {
		t.Fatal("body missing")
	}
}

func TestCursorHeaderIndex(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("APPDATA", base)
	path := filepath.Join(base, "Cursor", "User", "globalStorage", "state.vscdb")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	seedCanvasSQL(t, path, `
 CREATE TABLE cursorDiskKV(key TEXT PRIMARY KEY,value BLOB);
 CREATE TABLE ItemTable(key TEXT PRIMARY KEY,value BLOB);
 INSERT INTO cursorDiskKV VALUES
 ('composerData:old','{"composerId":"old","name":"changed","lastUpdatedAt":1780000000000,"conversation":[{"type":2,"text":"answer"}]}'),
 ('composerData:other','{"composerId":"bad","name":"wrong","lastUpdatedAt":1790000000000}'),
 ('composerData:gone','{"composerId":"gone","isArchived":true,"name":"hidden","lastUpdatedAt":1790000000000}');
 WITH RECURSIVE nums(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM nums WHERE n<1200)
 INSERT INTO cursorDiskKV SELECT 'composerData:'||n,'{"composerId":"'||n||'","updatedAt":1700000000}' FROM nums;
 INSERT INTO ItemTable VALUES ('composer.composerHeaders',CAST('{"allComposers":[{"composerId":"gone"},{"composerId":"other"},{"composerId":"missing"},{"composerId":"old","name":"stale","lastUpdatedAt":1780000000000},{"composerId":"old"},{"composerId":"1200"}]}' AS BLOB));`)
	c := canvasClient{}
	rows := c.discoverEditors(context.Background(), object{})
	if len(rows) != 32 || rows[0]["title"] != "changed" {
		t.Fatalf("missing recently updated old conversation, got %d rows", len(rows))
	}
	seen := map[string]bool{}
	for _, row := range rows {
		id := cs(row["id"])
		if seen[id] || row["title"] == "hidden" || row["title"] == "wrong" || row["title"] == "stale" {
			t.Fatal("stale or duplicate header")
		}
		seen[id] = true
	}
	root := editorRoot()
	defer root.Close()
	if lines, partial := c.editors[cs(rows[0]["id"])].databaseMessages(root); partial || len(lines) != 1 || lines[0].Text != "answer" {
		t.Fatal("lost indexed body")
	}
	legacy := cursorLegacyRecords(path)
	if len(legacy) == 0 || legacy[0][0] != "composerData:old" || !strings.Contains(legacy[0][1], "changed") {
		t.Fatal("legacy lookup missing")
	}
	if len(legacy) != 1024 {
		t.Fatal("legacy candidate limit")
	}
	rawIDs := map[string]bool{}
	for _, record := range legacy {
		if rawIDs[record[0]] {
			t.Fatal("duplicate legacy key")
		}
		rawIDs[record[0]] = true
	}
	seedCanvasSQL(t, path, `UPDATE cursorDiskKV SET value='{"composerId":"old","isArchived":1,"lastUpdatedAt":1780000000000,"conversation":[{"type":2,"text":"archived"}]}' WHERE key='composerData:old';`)
	if lines, _ := c.editors[cs(rows[0]["id"])].databaseMessages(root); len(lines) != 0 {
		t.Fatal("archived body readable")
	}
	if updated := c.discoverEditors(context.Background(), object{}); len(updated) != 32 || updated[0]["id"] == rows[0]["id"] {
		t.Fatal("archived session listed")
	}
	seedCanvasSQL(t, path, `UPDATE ItemTable SET value='{' WHERE key='composer.composerHeaders';`)
	if rows := c.discoverEditors(context.Background(), object{}); len(rows) != 32 {
		t.Fatal("broken index suppressed legacy fallback")
	}
}
