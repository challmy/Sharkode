package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"github.com/gorilla/websocket"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

func pilotTestConfig() pilotConfig {
	return pilotConfig{"https://example.invalid/v1/chat/completions", "model", "local-test", false, false, ""}
}
func newPilotTest(t *testing.T) *pilotSession {
	g := new(skyGate)
	g.pilot.enable(pilotTestConfig(), "test")
	s := &pilotSession{gate: g, ctx: context.Background(), watching: func() bool { return true }, source: func() string { return mainDisplay }}
	t.Cleanup(func() { s.close(); g.pilot.disable() })
	if s.receive(skyMsg(20, 1), time.Now())[0] != 21 {
		t.Fatal("arm")
	}
	return s
}
func pressPilot(t *testing.T, s *pilotSession, id byte) {
	if s.receive(append(skyMsg(22, id), skyMsg(20, 1)[1:]...), time.Now())[0] != 2 {
		t.Fatal("grant")
	}
}
func voiceFrame(id byte, n uint32) []byte {
	return append(binary.BigEndian.AppendUint32(skyMsg(28, id), n), make([]byte, 640)...)
}
func TestPilotSequence(t *testing.T) {
	s := newPilotTest(t)
	var calls atomic.Int32
	s.run = func(ctx context.Context, p *pilotPermission, id string, data []byte, history []string) pilotReply {
		if len(data) != 1280 || id != mainDisplay {
			t.Error("incorrect speech")
		}
		calls.Add(1)
		return pilotReply{34, strings.Repeat("好", 240), "测试"}
	}
	pressPilot(t, s, 2)
	if s.receive(voiceFrame(2, 1), time.Now())[0] != 29 {
		t.Fatal("gap accepted")
	}
	s.receive(binary.BigEndian.AppendUint32(skyMsg(23, 2), 2), time.Now())
	pressPilot(t, s, 3)
	if s.receive(voiceFrame(3, 0), time.Now())[0] != 9 {
		t.Fatal("heard")
	}
	s.receive(voiceFrame(3, 1), time.Now())
	for i := 0; i < 3; i++ {
		s.receive(binary.BigEndian.AppendUint32(skyMsg(23, 3), 2), time.Now())
	}
	for i := 0; i < 100 && s.job != nil; i++ {
		time.Sleep(time.Millisecond)
		s.tick(time.Now())
	}
	first := s.receive(append(skyMsg(31, 1), 0), time.Now())
	next := s.receive(append(skyMsg(31, 1), 1), time.Now())
	if len(first) != 688 || len(next) < 29 || first[0] != 37 || next[0] != 37 || first[17] != 34 || first[18] != 0 || next[18] != 1 || first[19] != 2 || string(first[20:28]) != string(next[20:28]) || string(first[28:])+string(next[28:]) != strings.Repeat("好", 240) {
		t.Fatal("paged reply")
	}
	if poll := skyMsg(31, 1); poll != nil {
		r := s.receive(poll, time.Now())
		if len(r) > 700 || r[0] != 34 || !utf8.Valid(r[17:]) || calls.Load() != 1 || len(s.memory) != 1 {
			t.Fatal("result", len(r), calls.Load())
		}
	}
	if s.receive(append(skyMsg(22, 3), skyMsg(20, 1)[1:]...), time.Now())[0] != 4 {
		t.Fatal("replay")
	}
}
func TestPilotRevocation(t *testing.T) {
	for _, mode := range []string{"stop", "switch", "timeout", "disable", "close"} {
		t.Run(mode, func(t *testing.T) {
			s := newPilotTest(t)
			done := make(chan struct{})
			s.run = func(ctx context.Context, p *pilotPermission, id string, b []byte, h []string) pilotReply {
				<-ctx.Done()
				close(done)
				return pilotReply{}
			}
			pressPilot(t, s, 2)
			s.receive(voiceFrame(2, 0), time.Now())
			s.receive(binary.BigEndian.AppendUint32(skyMsg(23, 2), 1), time.Now())
			now := time.Now()
			switch mode {
			case "stop":
				s.watching = func() bool { return false }
			case "switch":
				s.source = func() string { return "$display-2" }
			case "timeout":
				now = now.Add(6 * time.Second)
			case "disable":
				s.gate.pilot.disable()
			case "close":
				s.receive(skyMsg(24, 1), now)
			}
			s.tick(now)
			select {
			case <-done:
			case <-time.After(time.Second):
				t.Fatal("not cancelled")
			}
			if s.active || !s.gate.lease.TryLock() {
				t.Fatal("still live")
			}
			s.gate.lease.Unlock()
		})
	}
}
func TestPilotSpeechContract(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer device" {
			t.Error("auth")
		}
		c, e := (&websocket.Upgrader{}).Upgrade(w, r, nil)
		if e != nil {
			t.Error(e)
			return
		}
		defer c.Close()
		count := 0
		for {
			kind, b, e := c.ReadMessage()
			if e != nil {
				return
			}
			if kind == 1 && string(b) == "finish" {
				break
			}
			count += len(b)
		}
		if count != 6400 {
			t.Error("incomplete")
		}
		c.WriteJSON(object{"text": "部分", "done": false})
		c.WriteJSON(object{"text": "完整指令", "done": true})
	}))
	defer srv.Close()
	live := startPilotStream(context.Background(), "device", "ws"+srv.URL[4:])
	for i := 0; i < 10; i++ {
		live.audio <- make([]byte, 640)
	}
	x, e := live.finish(context.Background())
	if x != "完整指令" || e != nil {
		t.Fatal(x, e)
	}
}

type pilotFake struct{ actions []string }

func (d *pilotFake) observe(context.Context, string, bool) (pilotScene, error) {
	return pilotScene{Foreground: []string{"A", "B", "B"}[len(d.actions)], Image: []byte("secret")}, nil
}
func (d *pilotFake) act(ctx context.Context, s pilotScene, a pilotAction) error {
	d.actions = append(d.actions, a.Tool)
	return nil
}
func TestPilotModelLoop(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		i := int(n.Add(1)) - 1
		if strings.Contains(string(raw), "image_url") || r.Header.Get("Authorization") != "Bearer local-test" || !strings.Contains(string(raw), "目标") {
			t.Error("privacy or missing context")
		}
		if i == 1 && !strings.Contains(string(raw), `Foreground\":\"B`) {
			t.Error("stale observation")
		}
		content := []string{`{"tool":"switch","target":"B"}`, `{"tool":"type","text":"测试"}`, `{"tool":"done","text":"已写入"}`, `{"tool":"click","bad":1}`}[i]
		json.NewEncoder(w).Encode(object{"choices": []object{{"message": object{"content": content}}}})
	}))
	defer srv.Close()
	c := pilotTestConfig()
	c.Endpoint = srv.URL
	d := new(pilotFake)
	plan := pilotModel(c)
	r := pilotLoop(context.Background(), d, plan, pilotTurn{Goal: "目标"}, mainDisplay, false)
	if r.code != 34 || strings.Join(d.actions, ",") != "switch,type" {
		t.Fatal(r, d)
	}
	if _, e := plan(context.Background(), pilotTurn{Goal: "目标"}); e == nil {
		t.Fatal("unknown field")
	}
}
func TestPilotBounds(t *testing.T) {
	c := pilotTestConfig()
	if !c.valid() {
		t.Fatal("config")
	}
	for _, s := range []string{"http://a/chat/completions", "https://user@e/chat/completions", "https://a/chat/completions?secret=a"} {
		c.Endpoint = s
		if c.valid() {
			t.Fatal(s)
		}
	}
	sc := screenContext{width: 1920, height: 1080, left: -1920, top: 50}
	z, n, bad := 0, 1000, 1001
	if x, y, ok := pilotPoint(sc, &n, &z); !ok || x != -1 || y != 50 {
		t.Fatal(x, y)
	}
	if _, _, ok := pilotPoint(sc, &bad, &n); ok {
		t.Fatal("bounds")
	}
	if (pilotPaths{{{10}, {1, 3}}}).valid() || !(pilotPaths{{{2, 3}, {4, 5}}}).valid() {
		t.Fatal("paths")
	}
	m := pilotMarks{ctx: context.Background(), layers: []pilotPaths{{}}}
	if m.apply(sc, pilotAction{Tool: "erase", Steps: 2}) == nil || len(m.layers) != 1 {
		t.Fatal("ambiguous erase")
	}
	if m.apply(sc, pilotAction{Tool: "clear"}) != nil || len(m.layers) != 0 {
		t.Fatal("clear")
	}
	m.stop()
}

func TestPilotBaseURL(t *testing.T) {
	for from, to := range map[string]string{
		"https://api.example.com":                   "https://api.example.com/v1/chat/completions",
		"https://api.example.com/v1/":               "https://api.example.com/v1/chat/completions",
		" https://api.example.com:8000/proxy/v1 ":   "https://api.example.com:8000/proxy/v1/chat/completions",
		"https://api.example.com/chat/completions/": "https://api.example.com/chat/completions",
	} {
		got, err := pilotEndpoint(from)
		if err != nil || got != to {
			t.Fatalf("%s -> %s %v", from, got, err)
		}
	}
	for _, invalid := range []string{"http://example.com/v1", "https://u:p@example.com/v1", "https://example.com/v1?key=x", "https://example.com/v1#part"} {
		if _, err := pilotEndpoint(invalid); err == nil {
			t.Fatal("invalid address accepted")
		}
	}
	var g pilotGate
	g.enable(pilotTestConfig(), "test")
	defer g.disable()
	original := g.current.Load()
	r := httptest.NewRequest("POST", "/", strings.NewReader("pilotAction=enable&endpoint=http://invalid"))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if g.configure(&profile{Username: "test", Server: productionServer, Allowed: true, Token: "test:dev.test.test:test"}, r) == nil || g.current.Load() != original || original.ctx.Err() != nil {
		t.Fatal("invalid edit must not revoke current permission")
	}
}

type pilotOpenFake struct {
	pilotFake
	target string
}

func (d *pilotOpenFake) openApp(_ context.Context, screen, name string) (bool, error) {
	d.target = name
	return screen == mainDisplay && name == "示例编辑器", nil
}
func TestPilotOpenWithoutVision(t *testing.T) {
	d := new(pilotOpenFake)
	for _, goal := range []string{"帮我打开示例编辑器。", "请启动示例编辑器", "打开一下示例编辑器", "open 示例编辑器"} {
		r, ok := pilotDirect(context.Background(), d, goal, mainDisplay)
		if !ok || r.code != 34 || d.target != "示例编辑器" {
			t.Fatal(goal, r)
		}
	}
	for _, goal := range []string{"打开示例编辑器，然后写文件", "打开示例编辑器并搜索", "打开 C:\\x", "关闭示例编辑器"} {
		if _, ok := pilotDirect(context.Background(), d, goal, mainDisplay); ok {
			t.Fatal(goal)
		}
	}
}
func TestPilotStageReply(t *testing.T) {
	s := newPilotTest(t)
	sent := make(chan struct{})
	s.run = func(ctx context.Context, _ *pilotPermission, _ string, _ []byte, _ []string) pilotReply {
		pilotProgress(ctx, "正在思考")
		close(sent)
		<-ctx.Done()
		return pilotReply{code: 35}
	}
	pressPilot(t, s, 2)
	s.receive(voiceFrame(2, 0), time.Now())
	s.receive(binary.BigEndian.AppendUint32(skyMsg(23, 2), 1), time.Now())
	select {
	case <-sent:
	case <-time.After(time.Second):
		t.Fatal("no dispatch")
	}
	b := s.receive(append(skyMsg(31, 1), 0), time.Now())
	if len(b) < 17 || b[0] != 33 || string(b[17:]) != "正在思考" {
		t.Fatal(b)
	}
}

func TestPilotRejectedVision(t *testing.T) {
	n := 0
	plan := func(ctx context.Context, turn pilotTurn) (pilotAction, error) {
		n++
		if n == 1 {
			return pilotAction{}, pilotHTTPError(415)
		}
		if len(turn.Scene.Image) > 0 {
			t.Fatal("image repeated")
		}
		return pilotAction{Tool: "ask", Text: "请确认"}, nil
	}
	r := pilotLoop(context.Background(), new(pilotFake), plan, pilotTurn{Goal: "测试"}, mainDisplay, true)
	if r.code != 36 || n != 2 {
		t.Fatal(r, n)
	}
}

func TestPilotOutcomePrivacy(t *testing.T) {
	g := new(pilotGate)
	g.enable(pilotTestConfig(), "test")
	for _, code := range []byte{34, 35, 36} {
		g.current.Load().remember(pilotSummary(pilotReply{code, "PRIVATE", "PRIVATE"}, "正在转写"))
		if s := g.lastStatus(); s == "" || strings.Contains(s, "PRIVATE") {
			t.Fatal("unexpected content")
		}
	}
	g.disable()
	if g.lastStatus() != "" {
		t.Fatal("stale status")
	}
}

type pilotSoundFake struct {
	pilotFake
	amount int
}

func (d *pilotSoundFake) adjustLevel(ctx context.Context, order pilotLevel) (string, error) {
	d.amount = order.value
	return "完成", nil
}
func TestPilotSystemRouting(t *testing.T) {
	for _, tc := range []struct{ spoken, exe string }{
		{"帮我打开网易云音乐。", "cloudmusic.exe"}, {"打开网易云", "cloudmusic.exe"}, {"打开“示例编辑器”", "示例编辑器.exe"}, {"帮我把计算器打开", "CalculatorApp.exe"}, {"打开 Visual Studio Code", "Visual Studio Code.exe"}, {"请打开微信", "Weixin.exe"}} {
		names := pilotNames(pilotOpenName(tc.spoken))
		app := windowTarget{ID: "1", App: tc.exe, Title: "无关文档"}
		fake := windowTarget{ID: "2", App: "Browser", Title: tc.spoken}
		id, e := pilotRunning(names, []windowTarget{app, fake})
		if id != "1" || e != nil {
			t.Fatal(tc, names, id, e)
		}
		app.ID = "3"
		if _, e := pilotRunning(names, []windowTarget{app, {ID: "4", App: tc.exe}}); e != pilotAmbiguous {
			t.Fatal("ambiguous target")
		}
	}
	d := new(pilotSoundFake)
	for cmd, n := range map[string]int{"帮我把音量调到35%。": 35, "将系统音量设置为零": 0, "静音": -1, "取消静音": -2, "请把电脑声音调成 50": 50, "音量调到120": -3, "静音然后打开应用": -3} {
		r, ok := pilotDirect(context.Background(), d, cmd, mainDisplay)
		if ok != (n != -3) || ok && (r.code != 34 || d.amount != n) {
			t.Fatal(cmd, d.amount, r)
		}
	}
	for _, s := range []string{"不要把计算器打开", "打开计算器，再写文档", "打开 C:\\app.exe"} {
		if pilotOpenName(s) != "" {
			t.Fatal(s)
		}
	}
	if pilotFailureLabel("模型接口返回 401", "正在思考") != "模型密钥校验失败" {
		t.Fatal("label")
	}
}

func TestPilotLiveRetryKeepsMode(t *testing.T) {
	s := newPilotTest(t)
	ctx, cancel := context.WithCancel(s.ctx)
	s.live = &livePilot{ctx: ctx, cancel: cancel}
	s.recording = true
	s.lost()
	if ctx.Err() == nil || !s.active || s.live != nil || s.recording {
		t.Fatal("failed turn must release audio only")
	}
	if reply := s.receive(skyMsg(31, 1), time.Now()); len(reply) == 0 || reply[0] != 32 {
		t.Fatal("mode no longer responsive")
	}
	s.receive(skyMsg(24, 1), time.Now())
	if s.active {
		t.Fatal("manual exit ignored")
	}
}
