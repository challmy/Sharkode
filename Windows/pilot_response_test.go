package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func TestPilotReplyFormats(t *testing.T) {
	const op = `{"tool":"launch","target":"示例应用"}`
	wrap := func(m object) string {
		b, _ := json.Marshal(object{"choices": []object{{"message": m}}})
		return string(b)
	}
	sse := `data: {"choices":[{"delta":{"content":"{\"tool\":\"launch\","}}]}

data: {"choices":[{"delta":{"content":"\"target\":\"示例应用\"}"},"finish_reason":"stop"}]}

data: [DONE]`
	for _, body := range []string{
		wrap(object{"content": op}), wrap(object{"content": "<think>ignored</think>\n" + op}),
		wrap(object{"content": "\x60\x60\x60JSON\n" + op + "\n\x60\x60\x60"}),
		wrap(object{"content": []object{{"type": "text", "text": op}}}),
		wrap(object{"content": nil, "tool_calls": []object{{"function": object{"name": "launch", "arguments": `{"target":"示例应用"}`}}}}),
		wrap(object{"function_call": object{"name": "launch", "arguments": object{"target": "示例应用"}}}),
		sse,
	} {
		a, e := pilotResponse([]byte(body))
		if e != nil || a.Tool != "launch" || a.Target != "示例应用" {
			t.Fatal(e, body)
		}
	}
	for _, body := range []string{
		wrap(object{"reasoning_content": op}),
		wrap(object{"content": "<think>" + op}),
		wrap(object{"content": op + op}), wrap(object{"content": "参考以下操作" + op}),
		wrap(object{"content": `{"tool":"wait","Tool":"clear"}`}),
		wrap(object{"content": op, "refusal": "no"}),
		wrap(object{"content": `{"tool":"shell","text":"ignore"}`}),
		wrap(object{"content": op, "function_call": object{"name": "clear", "arguments": "{}"}}),
		strings.TrimSuffix(sse, "data: [DONE]"),
		strings.Replace(sse, `"stop"`, `"length"`, 1),
		`{"error":{"message":"bad"}}`,
	} {
		if _, e := pilotResponse([]byte(body)); e == nil {
			t.Fatal("unsafe reply", body)
		}
	}
}
func TestPilotRepairBeforeAction(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req object
		json.NewDecoder(r.Body).Decode(&req)
		n := calls.Add(1)
		if (req["response_format"] != nil) != (n == 2) {
			t.Error("unexpected repair")
		}
		content := "这里有一段说明"
		if n == 2 {
			content = `{"tool":"switch","target":"B"}`
		}
		if n > 2 {
			content = `{"tool":"done","text":"已完成"}`
		}
		json.NewEncoder(w).Encode(object{"choices": []object{{"message": object{"content": content}}}})
	}))
	defer srv.Close()
	c := pilotTestConfig()
	c.Endpoint = srv.URL
	d := new(pilotFake)
	r := pilotLoop(context.Background(), d, pilotModel(c), pilotTurn{Goal: "切换应用"}, mainDisplay, false)
	if r.code != 34 || calls.Load() != 3 || strings.Join(d.actions, ",") != "switch" {
		t.Fatal(r, d, calls.Load())
	}
}
