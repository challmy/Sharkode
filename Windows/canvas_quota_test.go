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
	var reserveErr error
	failed := false
	sends := 0
	measure := func(id, phase string) error {
		phases = append(phases, phase)
		if phase == "reserve" {
			action = id
			return reserveErr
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
			return nil, context.DeadlineExceeded
		}
		return object{"queuedSubmission": object{"id": "one", "clientUserMessageId": p["clientUserMessageId"]}}, nil
	}
	run := func(op, id string) object {
		raw, _ := json.Marshal(object{"_0": object{"op": op, "thread": "thread", "id": id, "session": h.instance, "text": "message"}})
		return h.canvasRPC(context.Background(), raw, measure)
	}
	checkReceipt := func(op, id, want string) {
		t.Helper()
		got := co(co(co(run(op, id)["state"])["_0"])["agentPage"])["receipt"]
		if got != want {
			t.Fatalf("%s: receipt = %v, want %s", op, got, want)
		}
	}
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	for _, tc := range []struct {
		err             error
		message, phases string
	}{
		{accountStatusError(402), "发送次数已用完", "reserve"},
		{accountStatusError(403), "消息未发送", "reserve"},
		{context.DeadlineExceeded, "消息未发送", "reserve,release"},
	} {
		phases = nil
		reserveErr = tc.err
		id := uuid()
		if msg := cs(co(run("send", id)["rejected"])["_0"]); !strings.Contains(msg, tc.message) {
			t.Fatalf("reserve %v: unexpected rejection %q", tc.err, msg)
		}
		checkReceipt("receipt", id, "rejected")
		// A late duplicate must not spend newly available quota.
		reserveErr = nil
		checkReceipt("send", id, "rejected")
		if sends != 0 || strings.Join(phases, ",") != tc.phases {
			t.Fatalf("reserve %v: %d dispatches, phases %v", tc.err, sends, phases)
		}
	}
	phases = nil
	id := uuid()
	checkReceipt("send", id, "accepted")
	checkReceipt("send", id, "accepted")
	checkReceipt("receipt", id, "accepted")
	if sends != 1 || strings.Join(phases, ",") != "reserve,commit" {
		t.Fatal(sends, phases)
	}
	// A failure after dispatch may mean only the reply was lost.
	failed = true
	id = uuid()
	run("send", id)
	checkReceipt("receipt", id, "unknown")
	checkReceipt("send", id, "unknown")
	if sends != 2 || strings.Join(phases, ",") != "reserve,commit,reserve,release" {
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
