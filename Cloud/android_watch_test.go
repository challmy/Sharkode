package main

import (
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestAndroidWatchReceivesHostEventAlongsideApple(t *testing.T) {
	f := mailSetup(t)
	u := "android-watcher"
	c := credential{Salt: random(16), Hash: random(32)}
	if err := publishCredential(f.g.dir, u, c, false); err != nil {
		t.Fatal(err)
	}
	token := f.g.issue(u, c, "session", time.Hour)
	device := "00000000-0000-4000-8000-000000000010"
	task := strings.Repeat("a", 32)
	install := strings.Repeat("d", 32)
	request := func(path, body string) string {
		t.Helper()
		req := httptest.NewRequest("POST", "/v1/"+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, req)
		if w.Code/100 != 2 {
			t.Fatalf("%s: HTTP %d", path, w.Code)
		}
		return w.Body.String()
	}
	android := "android/watch/" + device + "/"
	params := `"install":"` + install + `","task":"` + task + `"`
	request(android+"set", "{"+params+`,"Input":true,"Completed":true,"Source":"Codex","Window":"W1"}`)
	if s := request("watch/"+device+"/windows", "{}"); !strings.Contains(s, "W1") {
		t.Fatal(s)
	}
	event := `{"ID":"` + strings.Repeat("c", 32) + `","kind":"input_required"}`
	for i := 0; i < 2; i++ {
		request("watch/"+device+"/"+task+"/event", event)
	}
	var poll struct {
		Events []androidEvent
		Active bool
	}
	if err := json.Unmarshal([]byte(request(android+"poll", "{"+params+"}")), &poll); err != nil || !poll.Active || len(poll.Events) != 1 || poll.Events[0].Title != "💬 Codex · 需要你回答" {
		t.Fatal(err, poll)
	}
	if other := request(android+"poll", `{"install":"`+strings.Repeat("e", 32)+`"}`); strings.Contains(other, "W1") {
		t.Fatal("wrong installation received task")
	}
	request(android+"set", "{"+params+`,"Input":true,"Approval":true,"Failure":true,"Completed":true,"Window":"W1"}`)
	for i, kind := range []string{"approval", "turn_failed", "turn_finished"} {
		event := `{"ID":"` + strings.Repeat(string(rune('1'+i)), 32) + `","kind":"` + kind + `"}`
		for j := 0; j < 2; j++ {
			request("watch/"+device+"/"+task+"/event", event)
		}
	}
	if err := json.Unmarshal([]byte(request(android+"poll", "{"+params+"}")), &poll); err != nil || !poll.Active || len(poll.Events) != 4 || poll.Events[2].Kind != "turn_failed" || poll.Events[3].Kind != "turn_finished" {
		t.Fatal(err, poll)
	}
	request("watch/"+device+"/"+task+"/event", `{"ID":"`+strings.Repeat("9", 32)+`","kind":"failed"}`)
	if s := request("watch/"+device+"/windows", "{}"); strings.Contains(s, "W1") {
		t.Fatal("terminal watch still active")
	}
	request(android+"set", "{"+params+`,"Input":true,"Window":"W1"}`)
	request(android+"set", "{"+params+"}")
	if s := request("watch/"+device+"/windows", "{}"); strings.Contains(s, "W1") {
		t.Fatal(s)
	}
}

func TestAndroidProgressIsSilentAndScoped(t *testing.T) {
	f := mailSetup(t)
	u := "progress-watcher"
	c := credential{Salt: random(16), Hash: random(32)}
	if err := publishCredential(f.g.dir, u, c, false); err != nil {
		t.Fatal(err)
	}
	token := f.g.issue(u, c, "session", time.Hour)
	device := "00000000-0000-4000-8000-000000000011"
	android := "android/watch/" + device + "/"
	install := strings.Repeat("d", 32)
	a, b := strings.Repeat("a", 32), strings.Repeat("b", 32)
	request := func(path, body string) string {
		t.Helper()
		req := httptest.NewRequest("POST", "/v1/"+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, req)
		if w.Code/100 != 2 {
			t.Fatalf("%s: HTTP %d", path, w.Code)
		}
		return w.Body.String()
	}
	set := func(task, flags string) {
		request(android+"set", `{"install":"`+install+`","task":"`+task+`","window":"chat/`+task+`","source":"Codex"`+flags+`}`)
	}
	event := func(task, id, kind string) {
		request("watch/"+device+"/"+task+"/event", `{"ID":"`+strings.Repeat(id, 32)+`","kind":"`+kind+`"}`)
	}
	cursor := ""
	poll := func(wantRunning, wantEvents int) []androidEvent {
		t.Helper()
		var got struct {
			Running, Events []androidEvent
			Progress        string
		}
		body := request(android+"poll", `{"install":"`+install+`","progress":"`+cursor+`"}`)
		if err := json.Unmarshal([]byte(body), &got); err != nil || len(got.Running) != wantRunning || len(got.Events) != wantEvents {
			t.Fatalf("unexpected state %s", body)
		}
		cursor = got.Progress
		return got.Running
	}
	set(a, `,"completed":true,"approval":true`)
	set(b, `,"completed":true`)
	event(a, "1", "running")
	event(a, "1", "running")
	event(b, "2", "running")
	if got := poll(2, 0); got[0].Task != a || got[1].Task != b || got[1].Source != "Codex" || cursor == "" {
		t.Fatal(got)
	}
	if other := request(android+"poll", `{"install":"`+strings.Repeat("f", 32)+`","progress":""}`); strings.Contains(other, "chat/") {
		t.Fatal(other)
	}
	event(a, "3", "approval")
	if got := poll(1, 1); got[0].Window != "chat/"+b {
		t.Fatal(got)
	}
	if old := request(android+"poll", `{"install":"`+install+`"}`); strings.Contains(old, "running") || strings.Contains(old, "progress") {
		t.Fatal(old)
	}
	event(b, "4", "input_required") // Muted, but must clear the previous state.
	poll(0, 1)
	event(a, "5", "running")
	poll(1, 1)
	event(a, "6", "turn_finished")
	poll(0, 2)
	event(b, "7", "running")
	set(b, `,"approval":true`)
	event(b, "8", "running")
	poll(0, 2)
	set(b, "")
	event(a, "9", "running")
	poll(1, 2)
	event(a, "c", "failed")
	poll(0, 2)
}
