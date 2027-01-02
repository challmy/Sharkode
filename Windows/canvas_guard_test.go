package main

import (
	"context"
	"encoding/json"
	"slices"
	"testing"
)

func TestCanvasSendTurnGuard(t *testing.T) {
	for _, tc := range []struct {
		name, turn, prompt, want string
		complete, desktop        bool
	}{
		{name: "idle", want: "turn/start"},
		{name: "active", turn: "one", prompt: "one", want: "turn/steer"},
		{name: "missing turn", turn: "one"},
		{name: "replaced turn", turn: "two", prompt: "one"},
		{name: "completed before delivery", turn: "one", prompt: "one", complete: true},
		{name: "lost ownership", prompt: "one", desktop: true},
		{name: "desktop queue", desktop: true, want: "thread/queue/add"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("APPDATA", t.TempDir())
			t.Setenv("XDG_CONFIG_HOME", t.TempDir())
			h := newHost(nil)
			c := &h.canvas
			c.ensureEpoch(h.instance)
			defer func() {
				if c.timer != nil {
					c.timer.Stop()
				}
			}()
			const thread = "test"
			c.catalog[thread] = object{"id": thread}
			if !tc.desktop {
				c.drafts = map[string]*canvasDraft{thread: {turn: tc.turn, sent: true}}
			}
			if tc.complete {
				c.event(object{"method": "turn/completed", "params": object{
					"threadId": thread, "turn": object{"id": tc.turn, "status": "completed"},
				}})
			}
			var calls []string
			c.call = func(method string, params object) (object, error) {
				calls = append(calls, method)
				if method == "turn/steer" && params["expectedTurnId"] != tc.turn {
					t.Fatal("wrong target turn")
				}
				return object{"turn": object{"id": "new"}, "turnId": tc.turn,
					"queuedSubmission": object{"id": "queued", "clientUserMessageId": params["clientUserMessageId"]}}, nil
			}
			q := canvasRequest{Op: "send", Thread: thread, Session: h.instance, ID: uuid(), Prompt: tc.prompt, Text: "hello"}
			request := func(q canvasRequest) object {
				raw, err := json.Marshal(object{"_0": q})
				if err != nil {
					t.Fatal(err)
				}
				return h.canvasRPC(context.Background(), raw, func(_, phase string) error {
					calls = append(calls, phase)
					return nil
				})
			}
			result := request(q)
			// The phone may lose the first response and query the receipt or
			// repeat the original request after the turn has changed.
			receipt := func(r object) any { return co(co(co(r["state"])["_0"])["agentPage"])["receipt"] }
			status := receipt(request(canvasRequest{Op: "receipt", Thread: thread, Session: q.Session, ID: q.ID}))
			duplicate := receipt(request(q))
			if tc.want == "" {
				if result["rejected"] == nil || status != "rejected" || duplicate != status || len(calls) != 0 {
					t.Fatalf("stale send: receipt %v, duplicate %v, calls %v", status, duplicate, calls)
				}
				return
			}
			if receipt(result) != "accepted" || status != "accepted" || duplicate != status || !slices.Equal(calls, []string{"reserve", tc.want, "commit"}) {
				t.Fatalf("expected one %s and one debit, got %v", tc.want, calls)
			}
		})
	}
}

func TestCanvasSubmissionIdentity(t *testing.T) {
	c := &canvasClient{}
	c.ensureEpoch("session")
	q := canvasRequest{ID: uuid(), Thread: "a", Text: "hello", Op: "send"}
	if !c.bindSubmission(q) {
		t.Fatal("first send")
	}
	c.rememberCanvasReceipt("a/"+q.ID, "accepted")
	c.disconnect()
	if !c.bindSubmission(q) || len(c.receipts) != 1 {
		t.Fatal("lost receipt on transport disconnect")
	}
	changed := q
	changed.Thread = "b"
	if c.bindSubmission(changed) {
		t.Fatal("cross thread")
	}
	changed = q
	changed.Text = "changed"
	if c.bindSubmission(changed) {
		t.Fatal("changed body")
	}
	c.ensureEpoch("revoked")
	if len(c.receipts) != 0 || len(c.submissions) != 0 {
		t.Fatal("authorization reset")
	}
}

func TestCanvasOldPrompt(t *testing.T) {
	d := &canvasDraft{turn: "one"}
	c := &canvasClient{drafts: map[string]*canvasDraft{"a": d}}
	c.respond = func(any) error { t.Fatal("stale prompt reached Codex"); return nil }
	push := func() {
		c.event(object{"method": "item/commandExecution/requestApproval", "id": 7, "params": object{"threadId": "a", "turnId": "one"}})
	}
	push()
	if len(d.questions) != 1 {
		t.Fatal("missing prompt")
	}
	q := canvasRequest{Text: "decline", Thread: "b", Prompt: cs(d.questions[0].card["id"])}
	if c.answer(d, q) {
		t.Fatal("cross thread")
	}
	q.Thread = "a"
	d.turn = "two"
	if c.answer(d, q) {
		t.Fatal("cross turn")
	}
	d.turn = "one"
	c.event(object{"method": "serverRequest/resolved", "params": object{"threadId": "a", "requestId": "7"}})
	if len(d.questions) != 0 {
		t.Fatal("resolved prompt")
	}
	push()
	c.event(object{"method": "turn/started", "params": object{"threadId": "a", "turn": object{"id": "two"}}})
	push()
	if len(d.questions) != 0 {
		t.Fatal("old turn prompt")
	}
}
