package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A real OpenCode client with a loopback-only test provider. No account or paid inference.
func localChatEndpoint(t *testing.T) string {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Messages []struct {
				Role    string
				Content any
			}
			Stream bool
		}
		if r.URL.Path != "/v1/chat/completions" || json.NewDecoder(r.Body).Decode(&body) != nil {
			http.Error(w, "unknown path", 404)
			return
		}
		reply := "title"
		for _, msg := range body.Messages {
			if msg.Role != "user" {
				continue
			}
			for _, tag := range []string{"alpha", "beta", "gamma"} {
				if strings.Contains(fmt.Sprint(msg.Content), "ask-"+tag) {
					reply = "reply-" + tag
				}
			}
		}
		t.Log("loopback", r.URL.Path, body.Stream, reply)
		if !body.Stream {
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprintf(w, `{"id":"qa","created":1734000000,"model":"qa","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":%q},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}`, reply)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprintf(w, "data: "+`{"id":"qa","created":1734000000,"object":"chat.completion.chunk","model":"qa","choices":[{"index":0,"delta":{"role":"assistant","content":%q},"finish_reason":null}]}`+"\n\n", reply)
		fmt.Fprint(w, "data: "+`{"id":"qa","created":1734000000,"object":"chat.completion.chunk","model":"qa","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}`+"\n\ndata: [DONE]\n\n")
	}))
	t.Cleanup(server.Close)
	return server.URL + "/v1"
}

func localOpenCodeProvider(t *testing.T, home string) {
	endpoint := localChatEndpoint(t)
	config := filepath.Join(home, "fixture.json")
	writeACPCatalogFile(t, config, fmt.Sprintf(`{"enabled_providers":["localqa"],"model":"localqa/qa","small_model":"localqa/qa","provider":{"localqa":{"npm":"@ai-sdk/openai-compatible","name":"Local QA","options":{"apiKey":"local-only","baseURL":"%s"},"models":{"qa":{"name":"qa","limit":{"context":64000,"output":1024}}}}}}`, endpoint))
	t.Setenv("OPENCODE_CONFIG", config)
	t.Setenv("OPENCODE_CONFIG_CONTENT", "{}")
	t.Setenv("OPENCODE_DISABLE_DEFAULT_PLUGINS", "true")
}

func verifyOpenCodeMessages(t *testing.T, run func(canvasRequest) object, q canvasRequest, id string, c *canvasClient) {
	t.Helper()
	other := cs(co(run(q)["thread"])["id"])
	if other == "" || other == id {
		t.Fatal("second session not unique")
	}
	verifyAlternatingACP(t, run, id, other, c)
}
func verifyAlternatingACP(t *testing.T, run func(canvasRequest) object, id, other string, c *canvasClient) {
	t.Helper()
	for _, tc := range []struct{ id, tag, excluded string }{{id, "alpha", "beta"}, {other, "beta", "alpha"}, {id, "gamma", "beta"}} {
		view := canvasRequest{Op: "read", Thread: tc.id}
		before := run(view)
		send := canvasRequest{Op: "send", Thread: tc.id, Text: "ask-" + tc.tag, ID: uuid(), Revision: cs(before["revision"])}
		if run(send)["receipt"] != "accepted" {
			t.Fatal("no send receipt", tc.tag)
		}
		deadline := time.Now().Add(15 * time.Second)
		for {
			page := run(view)
			phase := cs(co(page["thread"])["phase"])
			if phase == "failed" || time.Now().After(deadline) {
				t.Fatal("incomplete", tc.tag, phase, page["note"])
			}
			if phase == "turn_finished" {
				lines := fmt.Sprint(page["lines"])
				if !strings.Contains(lines, "reply-"+tc.tag) || strings.Contains(lines, tc.excluded) || (tc.tag == "gamma" && !strings.Contains(lines, "reply-alpha")) {
					t.Fatal("wrong reply", tc.tag, lines)
				}
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
	}
	c.mu.Lock()
	c.acpJobs = nil
	c.acpHistory = nil
	c.mu.Unlock()
	// Drop host-side turn snapshots and reload through a new CLI process.
	for _, tc := range []struct{ id, need, exclude string }{{id, "gamma", "beta"}, {other, "beta", "alpha"}} {
		page := run(canvasRequest{Op: "read", Thread: tc.id})
		lines := fmt.Sprint(page["lines"])
		if !strings.Contains(lines, "reply-"+tc.need) || strings.Contains(lines, tc.exclude) {
			t.Fatal("replay mismatch", tc.need, lines)
		}
	}
}
