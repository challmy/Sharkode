package main

import "testing"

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
