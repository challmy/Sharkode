package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestCanvasSendQuota(t *testing.T) {
	h := newHost(nil)
	c := &h.canvas
	c.epoch = h.instance
	c.catalog = map[string]object{"thread": {"id": "thread"}}
	c.receipts = map[string]string{}
	var phases []string
	var action string
	blocked, failed := true, false
	sends := 0
	measure := func(id, phase string) error {
		phases = append(phases, phase)
		if phase == "reserve" {
			if blocked {
				return accountStatusError(402)
			}
			action = id
		} else if id != action {
			t.Fatal("meter key changed")
		}
		return nil
	}
	c.call = func(method string, p object) (object, error) {
		if method != "thread/queue/add" {
			t.Fatal(method)
		}
		sends++
		if failed {
			return nil, errors.New("failed")
		}
		return object{"queuedSubmission": object{"id": "one", "clientUserMessageId": p["clientUserMessageId"]}}, nil
	}
	run := func(op, id string) object {
		raw, _ := json.Marshal(object{"_0": object{"op": op, "thread": "thread", "id": id, "session": h.instance, "text": "message"}})
		return h.canvasRPC(context.Background(), raw, measure)
	}
	id := uuid()
	if run("send", id)["rejected"] == nil || sends != 0 {
		t.Fatal("over quota was dispatched")
	}
	defer c.timer.Stop()
	blocked = false
	run("send", id)
	run("send", id)
	run("receipt", id)
	if sends != 1 || strings.Join(phases, ",") != "reserve,reserve,commit" {
		t.Fatal(sends, phases)
	}
	failed = true
	run("send", uuid())
	if sends != 2 || strings.Join(phases, ",") != "reserve,reserve,commit,reserve,release" {
		t.Fatal(sends, phases)
	}
}

func TestDesktopFallbackReceipts(t *testing.T) {
	h := newHost(nil)
	c := &h.canvas
	c.epoch = h.instance
	thread := uuid()
	c.catalog = map[string]object{thread: {"id": thread}}
	c.receipts = map[string]string{}
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	var count int
	var phases []string
	measure := func(_ string, phase string) error { phases = append(phases, phase); return nil }
	reason := "unknown variant `thread/queue/add`"
	c.call = func(method string, p object) (object, error) {
		if method == "thread/read" {
			turns := []any{}
			if count > 0 {
				turns = append(turns, object{"items": []any{object{"id": "item", "type": "userMessage", "content": []any{object{"type": "text", "text": "hello"}}}}})
			}
			return object{"thread": object{"id": thread, "status": object{"type": "idle"}, "turns": turns}}, nil
		}
		if method != "thread/queue/add" {
			t.Fatal(method)
		}
		return nil, errors.New(reason)
	}
	c.deliver = func(ctx context.Context, id, text string) string {
		if id != thread || text != "hello" {
			t.Fatal("wrong destination")
		}
		count++
		return "accepted"
	}
	send := func(id string) {
		raw, _ := json.Marshal(object{"_0": object{"op": "send", "thread": thread, "id": id, "session": h.instance, "text": "hello"}})
		h.canvasRPC(context.Background(), raw, measure)
	}
	id := uuid()
	send(id)
	send(id)
	if count != 1 || strings.Join(phases, ",") != "reserve,commit" {
		t.Fatal(count, phases)
	}
	c.catalog[thread]["phase"] = "running"
	send(uuid())
	c.catalog[thread]["phase"] = "idle"
	reason = "timeout"
	send(uuid())
	if count != 1 || strings.Join(phases, ",") != "reserve,commit,reserve,release,reserve,release" {
		t.Fatal(count, phases)
	}
}
