package main

import (
	"context"
	"errors"
	"github.com/gorilla/websocket"
	"time"
)

const pilotSpeechURL = "wss://gateway.example.invalid/v1/pilot/speech/live"

type pilotTranscript struct {
	text string
	err  error
}
type pilotStream struct {
	audio  chan []byte
	result chan pilotTranscript
	cancel context.CancelFunc
}

func startPilotStream(parent context.Context, token, endpoint string) *pilotStream {
	ctx, cancel := context.WithTimeout(parent, 100*time.Second)
	s := &pilotStream{make(chan []byte, 4500), make(chan pilotTranscript, 1), cancel}
	go func() {
		defer cancel()
		text, err := pilotSpeechRequest(ctx, &websocket.Dialer{HandshakeTimeout: 8 * time.Second}, endpoint, token, s.audio)
		s.result <- pilotTranscript{text, err}
	}()
	return s
}
func (s *pilotStream) stop() {
	if s != nil {
		s.cancel()
	}
}
func (s *pilotStream) finish(ctx context.Context) (string, error) {
	if s == nil {
		return "", errors.New("请重新登录电脑并检查语音授权。")
	}
	defer s.stop()
	close(s.audio)
	timer := time.NewTimer(12 * time.Second)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case <-timer.C:
		return "", errors.New("听写超时，未执行。")
	case r := <-s.result:
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		return r.text, r.err
	}
}
