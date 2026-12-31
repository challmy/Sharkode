package main

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"testing"
)

func TestCanvasTimelineSearch(t *testing.T) {
	rows := []canvasLocalLine{{"0", "tool", "secret"}, {"1", "user", "测试"}}
	for i := 2; i < 46; i++ {
		rows = append(rows, canvasLocalLine{strconv.Itoa(i), "assistant", strings.Repeat("🙂文", 200) + "DeepSeek 测试"})
	}
	page := object{}
	q := canvasRequest{Timeline: true}
	if localTimeline(rows, q, page) != "" || page["cursor"] != "questions" || len(page["lines"].([]object)) != 1 {
		t.Fatal(page)
	}
	q.SearchText = "deepseek"
	page = object{}
	if localTimeline(rows, q, page) != "" || page["more"] != true || page["cursor"] != "matches" {
		t.Fatal(page)
	}
	lines := page["lines"].([]object)
	if len(lines) != 40 || lines[0]["id"] != "45" || !strings.Contains(cs(lines[0]["text"]), "DeepSeek") {
		t.Fatal("missing long answer")
	}
	q.Before = cs(lines[39]["id"])
	page = object{}
	if localTimeline(rows, q, page) != "" || len(page["lines"].([]object)) != 4 {
		t.Fatal("pagination")
	}
	q.Before = "stale"
	if localTimeline(rows, q, page) == "" {
		t.Fatal("missing cursor accepted")
	}
	if timelineExcerpt("tool", "secret", "secret") != "" {
		t.Fatal("tool leak")
	}
}

func TestCanvasSearchRPC(t *testing.T) {
	h := newHost(nil)
	c := &h.canvas
	c.epoch = h.instance
	c.catalog = map[string]object{"a": {"id": "a"}}
	c.call = func(method string, p object) (object, error) {
		if method != "thread/read" {
			t.Fatal(method)
		}
		return object{"thread": object{"id": "a", "turns": []any{object{"items": []any{
			object{"type": "reasoning", "id": "hidden", "text": "Hello"},
			object{"type": "userMessage", "id": "u", "content": []any{object{"type": "text", "text": "hello"}}},
			object{"type": "agentMessage", "id": "a", "text": "Hello world"},
		}}}}}, nil
	}
	for _, term := range []string{"", "HELLO"} {
		raw, _ := json.Marshal(object{"_0": object{"op": "read", "thread": "a", "session": h.instance, "timeline": true, "searchText": term}})
		res := h.canvasRPC(context.Background(), raw, nil)
		page := co(co(co(res["state"])["_0"])["agentPage"])
		if page == nil {
			t.Fatal(res)
		}
		lines := page["lines"].([]object)
		if term == "" && (page["cursor"] != "questions" || len(lines) != 1 || lines[0]["id"] != "u") {
			t.Fatal(page)
		}
		if term != "" && (page["cursor"] != "matches" || len(lines) != 2 || lines[0]["id"] != "a") {
			t.Fatal(page)
		}
	}
	if c.timer != nil {
		c.timer.Stop()
	}
}
