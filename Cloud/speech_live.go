package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"github.com/gorilla/websocket"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

type speechMode uint8

const (
	phoneSpeech speechMode = iota
	pilotGuest
	pilotBound
)

// Audio is forwarded in memory. Only the authenticated server sees the provider key.
func (g *gateway) liveSpeech(w http.ResponseWriter, r *http.Request) {
	owner := g.principal(r)
	if owner == "" || deviceScope(r) != "" {
		w.WriteHeader(401)
		return
	}
	g.streamSpeech(w, r, phoneSpeech)
}

func (g *gateway) streamSpeech(w http.ResponseWriter, r *http.Request, mode speechMode) {
	pilot := mode != phoneSpeech
	ws, key := os.Getenv("PULSE_DASHSCOPE_WORKSPACE"), os.Getenv("DASHSCOPE_API_KEY")
	if key == "" || !strings.HasPrefix(ws, "ws-") || strings.Trim(ws, "abcdefghijklmnopqrstuvwxyz0123456789-") != "" {
		w.WriteHeader(503)
		return
	}
	if !websocket.IsWebSocketUpgrade(r) {
		w.WriteHeader(400)
		return
	}
	select {
	case g.requests <- struct{}{}:
		defer func() { <-g.requests }()
	default:
		w.WriteHeader(429)
		return
	}
	client, e := (&websocket.Upgrader{HandshakeTimeout: 5 * time.Second}).Upgrade(w, r, nil)
	if e != nil {
		return
	}
	defer client.Close()
	fail := func(message string) {
		client.SetWriteDeadline(time.Now().Add(3 * time.Second))
		_ = client.WriteJSON(map[string]any{"done": true, "text": "", "error": message})
	}
	if !pilot && !g.publicBudget(r, "live-speech", 40, time.Minute) {
		fail("语音请求较频繁，请稍后再试。")
		return
	}
	now := time.Now()
	if mode == pilotGuest {
		// Only anonymous trials use the shared day allowance. Bound devices
		// still count against the service's monthly cost budget.
		limit, err := strconv.Atoi(os.Getenv("PULSE_PILOT_SPEECH_DAILY_LIMIT"))
		day := now.In(time.FixedZone("Asia/Shanghai", 8*3600)).Format("2006-01-02")
		if err != nil || limit < 1 {
			fail("免登录听写暂未开放，可切换到本机听写。")
			return
		}
		if err := g.reserveSpeechCount("pilot-asr-"+day, limit); err != nil {
			if err == errSpeechMonthlyLimit {
				fail("今日访客试用已用完，绑定手机后可继续云端听写，或使用本机听写。")
			} else {
				fail("免登录听写暂不可用，可切换到本机听写。")
			}
			return
		}
	}
	if err := g.reserveSpeech(now); err != nil {
		if err == errSpeechMonthlyLimit {
			fail("本月云端语音转写额度已用完，可使用键盘继续输入。")
		} else {
			fail("语音服务暂不可用，请稍后再试。")
		}
		return
	}
	var sample *speechSample
	if pilot {
		sample = &speechSample{}
		defer func() { g.speechStats(now, sample) }()
	}
	dial := websocket.Dialer{NetDialContext: dialSpeech, HandshakeTimeout: 5 * time.Second}
	upstream, _, e := dial.DialContext(r.Context(), "wss://"+ws+".cn-beijing.maas.aliyuncs.com/api-ws/v1/inference", http.Header{"Authorization": {"Bearer " + key}})
	if e != nil {
		fail("暂时无法连接云端语音服务，请稍后再试。")
		return
	}
	defer upstream.Close()
	bridgeSpeechSample(client, upstream, pilot, sample)
}

func bridgeSpeech(c, u *websocket.Conn, pilot bool) {
	bridgeSpeechSample(c, u, pilot, nil)
}
func bridgeSpeechSample(c, u *websocket.Conn, pilot bool, sample *speechSample) {
	var id [16]byte
	if _, e := io.ReadFull(rand.Reader, id[:]); e != nil {
		return
	}
	id[6] = (id[6] & 15) | 64
	id[8] = (id[8] & 63) | 128
	h := hex.EncodeToString(id[:])
	tid := h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
	command := func(action string, payload map[string]any) error {
		u.SetWriteDeadline(time.Now().Add(5 * time.Second))
		return u.WriteJSON(map[string]any{"header": map[string]string{"action": action, "streaming": "duplex", "task_id": tid}, "payload": payload})
	}
	if command("run-task", map[string]any{"task_group": "audio", "task": "asr", "function": "recognition", "model": "qwen-audio-3.1-asr-flash-streaming", "input": map[string]any{}, "parameters": map[string]any{"format": "pcm", "sample_rate": 16000, "vocabulary": map[string]int{"Sharkode": 4, "Codex": 3, "SwiftUI": 3, "GitHub": 3, "OpenClaw": 3}}}) != nil {
		return
	}
	u.SetReadLimit(128 << 10)
	c.SetReadLimit(8192)
	u.SetReadDeadline(time.Now().Add(7 * time.Second))
	var msg struct {
		Header struct {
			Event string `json:"event"`
			ID    string `json:"task_id"`
		} `json:"header"`
		Payload struct {
			Output struct {
				Sentence struct {
					Text      string
					End       bool `json:"sentence_end"`
					Heartbeat bool
				} `json:"sentence"`
			} `json:"output"`
		} `json:"payload"`
	}
	if err := u.ReadJSON(&msg); err != nil || msg.Header.Event != "task-started" || msg.Header.ID != tid {
		return
	}
	deadline := time.Now().Add(100 * time.Second)
	u.SetReadDeadline(deadline)
	c.SetReadDeadline(deadline)
	go func() {
		total := 0
		for {
			kind, b, e := c.ReadMessage()
			if e != nil {
				break
			}
			if kind == websocket.TextMessage && string(b) == "finish" {
				if command("finish-task", map[string]any{"input": map[string]string{}}) == nil {
					return
				}
				break
			}
			total += len(b)
			if kind != websocket.BinaryMessage || len(b) == 0 || len(b)%2 != 0 || total > 90*32000 {
				break
			}
			u.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if u.WriteMessage(kind, b) != nil {
				break
			}
			if sample != nil {
				sample.bytes.Add(int64(len(b)))
			}
		}
		u.Close()
	}()
	committed := ""
	last := ""
	for {
		_, b, e := u.ReadMessage()
		if e != nil {
			return
		}
		m := msg
		m.Payload.Output.Sentence.Text = ""
		m.Payload.Output.Sentence.End = false
		m.Payload.Output.Sentence.Heartbeat = false
		if json.Unmarshal(b, &m) != nil || m.Header.ID != tid {
			return
		}
		done := false
		switch m.Header.Event {
		case "result-generated":
			s := m.Payload.Output.Sentence
			if s.Heartbeat || s.Text == "" {
				continue
			}
			last = committed + s.Text
			if s.End {
				committed = last
			}
		case "task-finished":
			done = true
			if sample != nil {
				sample.recognized = strings.TrimSpace(last) != ""
			}
		default:
			return
		}
		c.SetWriteDeadline(time.Now().Add(4 * time.Second))
		// Preserve cumulative text for older clients. A committed sentence
		// can be acted on while the same audio stream is still open.
		reply := map[string]any{"text": last, "done": done}
		if pilot && !done && m.Payload.Output.Sentence.End {
			reply["sentenceEnd"] = true
		}
		if c.WriteJSON(reply) != nil || done {
			return
		}
	}
}
