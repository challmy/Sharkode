package main

import (
	"context"
	"github.com/gorilla/websocket"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestPilotWhileHeld(t *testing.T) {
	for _, mode := range []string{"release", "cancel", "gap", "early"} {
		t.Run(mode, func(t *testing.T) {
			heard := make(chan struct{})
			ended := make(chan bool, 1)
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				c, e := (&websocket.Upgrader{}).Upgrade(w, r, nil)
				if e != nil {
					return
				}
				defer c.Close()
				c.SetReadDeadline(time.Now().Add(3 * time.Second))
				kind, pcm, e := c.ReadMessage()
				if e != nil || kind != websocket.BinaryMessage || len(pcm) != 1280 {
					return
				}
				c.WriteJSON(object{"text": "错误的中间结果", "done": mode == "early"})
				close(heard)
				kind, data, e := c.ReadMessage()
				if e == nil && kind == websocket.BinaryMessage && len(data) == 640 {
					kind, data, e = c.ReadMessage()
				}
				finish := kind == websocket.TextMessage && string(data) == "finish"
				if finish {
					c.WriteJSON(object{"text": "你能为我产出字幕吗？", "done": true})
				}
				ended <- finish
			}))
			defer srv.Close()
			s := newPilotTest(t)
			pressPilot(t, s, 2)
			s.permission.token = "test:dev.fake"
			s.stream = startPilotStream(context.Background(), "test", "ws"+srv.URL[4:])
			stream := s.stream
			defer stream.stop()
			for n := 0; n < 2; n++ {
				s.receive(voiceFrame(2, uint32(n)), time.Now())
			}
			select {
			case <-heard:
			case <-time.After(2 * time.Second):
				t.Fatal("no audio before release")
			}
			if s.job != nil || !s.recording {
				t.Fatal("acted on partial")
			}
			switch mode {
			case "cancel":
				s.receive(skyMsg(3, 2), time.Now())
			case "gap":
				s.receive(voiceFrame(2, 4), time.Now())
			case "early":
				select {
				case result := <-stream.result:
					if result.err == nil || result.text != "" {
						t.Fatal("premature result accepted")
					}
				case <-time.After(time.Second):
					t.Fatal("unexpected wait")
				}
			case "release":
				stream.audio <- make([]byte, 640)
				text, e := stream.finish(context.Background())
				if e != nil || text != "你能为我产出字幕吗？" {
					t.Fatal(e, text)
				}
			}
			select {
			case finish := <-ended:
				if finish != (mode == "release") {
					t.Fatal("bad finish", finish)
				}
			case <-time.After(2 * time.Second):
				t.Fatal("session not closed")
			}
			if s.job != nil {
				t.Fatal("unexpected execution")
			}
		})
	}
}
