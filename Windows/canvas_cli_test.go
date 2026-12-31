package main

import (
	"os"
	"os/exec"
	"testing"
)

func TestCanvasQueueWithLocalCLI(t *testing.T) {
	if os.Getenv("SHARKODE_TEST_CLI") != "1" {
		t.Skip()
	}
	if _, err := exec.LookPath("codex"); err != nil {
		t.Skip()
	}
	root := t.TempDir()
	t.Setenv("CODEX_HOME", root)
	c := &canvasClient{}
	defer c.disconnect()
	if e := c.connect(); e != nil {
		t.Fatal(e)
	}
	r, e := c.call("thread/start", object{"cwd": root, "sandbox": "read-only", "approvalPolicy": "on-request"})
	if e != nil {
		t.Fatal("isolated start", e)
	}
	id := cs(co(r["thread"])["id"])
	if id == "" {
		t.Fatal("missing thread")
	}
	key := uuid()
	r, e = c.call("thread/queue/add", object{"threadId": id, "input": []object{{"type": "text", "text": "test", "text_elements": []string{}}}, "clientUserMessageId": key})
	if e != nil || cs(co(r["queuedSubmission"])["clientUserMessageId"]) != key {
		t.Fatal("queue unavailable", e)
	}
}
