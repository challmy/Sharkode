package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestPilotLiveProfiles(t *testing.T) {
	for _, p := range []string{"qwen", "openai", "gemini", "gemini-bearer"} {
		c := pilotConfig{Protocol: p, Endpoint: "https://example.invalid", Model: "demo", Key: "private", Vision: true}
		r, e := c.liveRequest()
		if e != nil || r.URL.Scheme != "wss" || strings.Contains(r.URL.String(), c.Key) {
			t.Fatal(p)
		}
		if _, e = json.Marshal(c.liveSetup()); e != nil {
			t.Fatal(e)
		}
		g := new(skyGate)
		g.pilot.enable(c, "test")
		s := &pilotSession{gate: g, ctx: context.Background(), watching: func() bool { return true }, source: func() string { return mainDisplay }}
		if s.receive(skyMsg(20, 1), time.Now())[0] != 42 || s.receive(append(skyMsg(22, 2), skyMsg(20, 1)[1:]...), time.Now())[0] != 29 {
			t.Fatal(p)
		}
		s.close()
		g.pilot.disable()
	}
}
func TestPilotConversationCaptions(t *testing.T) {
	for _, q := range []string{"你可以在屏幕上为我显示字幕吗？", "你能为我产出字幕吗", "显示我们交互的字幕"} {
		if !pilotCaptionOn.MatchString(pilotCaptionText(q)) {
			t.Error(q, pilotCaptionText(q))
		}
	}
	if !pilotCaptionOff.MatchString(pilotCaptionText("关闭字幕")) || pilotCaptionOn.MatchString(pilotCaptionText("打开视频字幕")) {
		t.Fatal("caption intent")
	}
}
func TestCaptionAdjustments(t *testing.T) {
	m := &pilotMarks{captions: true}
	if !m.captionStyle("字儿太大了，你给我调到二十号。", true) || m.style.size != 20 {
		t.Fatal(m.style)
	}
	if !m.captionStyle("你把字幕给我调到二十字号，然后把颜色换成蓝色。", true) || m.style.size != 20 || m.style.color != 0xffad66 {
		t.Fatal(m.style)
	}
	if m.captionStyle("文档字号改到三十号", true) {
		t.Fatal("document")
	}
}

func TestLiveProviderRecovery(t *testing.T) {
	for raw, want := range map[string]string{
		`{"type":"invalid_request_error"}`:                          "request",
		`{"type":"invalid_request_error","code":"invalid_api_key"}`: "fatal",
		`{"code":"conversation_already_has_active_response"}`:       "keep",
		`{"type":"server_error"}`:                                   "temporary",
		`{"code":"insufficient_quota"}`:                             "fatal",
	} {
		if got := liveErrorKind(json.RawMessage(raw)); got != want {
			t.Errorf("got %s want %s", got, want)
		}
	}
}
