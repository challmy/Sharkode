package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
)

var (
	pilotBadFormat = errors.New("模型回复格式不符合单步操作要求，请确认模型支持 JSON。")
	pilotEmpty     = errors.New("模型没有返回可执行的正文。")
	pilotCut       = errors.New("模型回复未完整传输或被截断，已停止。")
	pilotMultiple  = errors.New("模型返回多个操作，未选择执行。")
	pilotProvider  = errors.New("模型接口返回错误或不兼容的响应，请检查模型与接口。")
	pilotBlocked   = errors.New("模型拒绝了本次请求，未执行。")
)

type pilotCall struct {
	Name      string
	Arguments json.RawMessage
}
type pilotMessage struct {
	Content      json.RawMessage
	Refusal      string
	ToolCalls    []struct{ Function pilotCall } `json:"tool_calls"`
	FunctionCall *pilotCall                     `json:"function_call"`
}
type pilotEnvelope struct {
	Error   json.RawMessage
	Choices []struct {
		Finish  string `json:"finish_reason"`
		Message pilotMessage
		Delta   pilotMessage
	}
}

// Only consume final assistant text. Never execute reasoning, examples in
// surrounding prose, incomplete stream fragments, or a batch of actions.
func pilotText(raw json.RawMessage) (string, error) {
	var text string
	if len(raw) == 0 || json.Unmarshal(raw, &text) == nil {
		return text, nil
	}
	var parts []struct{ Type, Text string }
	if json.Unmarshal(raw, &parts) != nil {
		return "", pilotBadFormat
	}
	var body strings.Builder
	for _, part := range parts {
		switch part.Type {
		case "text", "output_text":
			body.WriteString(part.Text)
		case "reasoning", "thinking":
			continue
		default:
			return "", pilotBadFormat
		}
	}
	return body.String(), nil
}
func pilotFinish(reason string) error {
	switch reason {
	case "", "stop", "tool_calls", "function_call", "end_turn":
		return nil
	case "content_filter", "refusal":
		return pilotBlocked
	default:
		return pilotCut
	}
}
func pilotResponse(data []byte) (pilotAction, error) {
	var zero pilotAction
	data = bytes.TrimSpace(bytes.TrimPrefix(data, []byte{0xef, 0xbb, 0xbf}))
	if bytes.HasPrefix(data, []byte("data:")) || bytes.HasPrefix(data, []byte(":")) {
		var text strings.Builder
		complete := false
		for _, line := range bytes.Split(data, []byte("\n")) {
			line = bytes.TrimSpace(line)
			if len(line) == 0 || line[0] == ':' {
				continue
			}
			if !bytes.HasPrefix(line, []byte("data:")) || complete {
				return zero, pilotBadFormat
			}
			part := bytes.TrimSpace(line[5:])
			if string(part) == "[DONE]" {
				complete = true
				continue
			}
			var frame pilotEnvelope
			if json.Unmarshal(part, &frame) != nil || len(frame.Error) > 0 && string(frame.Error) != "null" {
				return zero, pilotProvider
			}
			if len(frame.Choices) == 0 {
				continue
			}
			if len(frame.Choices) != 1 {
				return zero, pilotMultiple
			}
			choice := frame.Choices[0]
			if e := pilotFinish(choice.Finish); e != nil {
				return zero, e
			}
			if choice.Delta.Refusal != "" {
				return zero, pilotBlocked
			}
			if len(choice.Delta.ToolCalls) > 0 || choice.Delta.FunctionCall != nil {
				return zero, pilotBadFormat
			}
			s, e := pilotText(choice.Delta.Content)
			if e != nil {
				return zero, e
			}
			text.WriteString(s)
		}
		if !complete {
			return zero, pilotCut
		}
		return pilotDecodeAction(text.String(), "")
	}
	var envelope pilotEnvelope
	if json.Unmarshal(data, &envelope) != nil || len(envelope.Error) > 0 && string(envelope.Error) != "null" || len(envelope.Choices) == 0 {
		return zero, pilotProvider
	}
	if len(envelope.Choices) != 1 {
		return zero, pilotMultiple
	}
	choice := envelope.Choices[0]
	if e := pilotFinish(choice.Finish); e != nil {
		return zero, e
	}
	m := choice.Message
	if m.Refusal != "" {
		return zero, pilotBlocked
	}
	s, e := pilotText(m.Content)
	if e != nil {
		return zero, e
	}
	call := m.FunctionCall
	if len(m.ToolCalls) > 1 || call != nil && len(m.ToolCalls) > 0 {
		return zero, pilotMultiple
	}
	if len(m.ToolCalls) == 1 {
		call = &m.ToolCalls[0].Function
	}
	if call != nil {
		if strings.TrimSpace(s) != "" || call.Name == "" {
			return zero, pilotMultiple
		}
		args := string(call.Arguments)
		if strings.HasPrefix(args, "\"") {
			if json.Unmarshal(call.Arguments, &args) != nil {
				return zero, pilotBadFormat
			}
		}
		return pilotDecodeAction(args, call.Name)
	}
	return pilotDecodeAction(s, "")
}
func pilotDecodeAction(s, tool string) (pilotAction, error) {
	var a, zero pilotAction
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "<think>") {
		_, final, ok := strings.Cut(s, "</think>")
		if !ok {
			return zero, pilotCut
		}
		s = strings.TrimSpace(final)
	}
	if s == "" {
		return zero, pilotEmpty
	}
	if strings.HasPrefix(s, "\x60\x60\x60") && strings.HasSuffix(s, "\x60\x60\x60") && len(s) >= 6 {
		s = strings.TrimSpace(s[3 : len(s)-3])
		if len(s) >= 4 && strings.EqualFold(s[:4], "json") {
			s = strings.TrimSpace(s[4:])
		}
	}
	if !json.Valid([]byte(s)) || s[0] != '{' {
		return zero, pilotBadFormat
	}
	d := json.NewDecoder(strings.NewReader(s))
	_, _ = d.Token()
	seen := map[string]bool{}
	for d.More() {
		k, e := d.Token()
		if e != nil {
			return zero, pilotBadFormat
		}
		key := strings.ToLower(k.(string))
		if seen[key] {
			return zero, pilotMultiple
		}
		seen[key] = true
		var discard json.RawMessage
		if d.Decode(&discard) != nil {
			return zero, pilotBadFormat
		}
	}
	d = json.NewDecoder(strings.NewReader(s))
	d.DisallowUnknownFields()
	if d.Decode(&a) != nil || len(a.Text) > 16000 || len(a.Target) > 256 {
		return zero, pilotBadFormat
	}
	if tool != "" {
		if seen["tool"] {
			return zero, pilotMultiple
		}
		a.Tool = tool
	}
	a.Tool = strings.ToLower(strings.TrimSpace(a.Tool))
	if a.Verify != "" {
		switch a.Tool {
		case "click", "activate", "fill", "type", "key":
		default:
			return zero, pilotBadFormat
		}
		if len(a.Verify) > 256 || !pilotShortText(a.Verify) {
			return zero, pilotBadFormat
		}
		a.Verify = strings.TrimSpace(a.Verify)
	}
	switch a.Tool {
	case "fill":
		if strings.TrimSpace(a.Target) == "" || !pilotShortText(a.Text) {
			return zero, pilotBadFormat
		}
	case "launch", "key", "switch", "activate", "check":
		if strings.TrimSpace(a.Target) == "" {
			return zero, pilotBadFormat
		}
	case "type", "replace", "done", "ask":
		if a.Text == "" {
			return zero, pilotBadFormat
		}
	case "click", "double", "right", "drag", "move":
		if a.X == nil || a.Y == nil || a.Tool == "drag" && (a.ToX == nil || a.ToY == nil) {
			return zero, pilotBadFormat
		}
	case "clear", "erase", "scroll", "wait", "draw":
	default:
		return zero, pilotBadFormat
	}
	return a, nil
}
