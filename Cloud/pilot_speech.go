package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

// Only expose the speech route in this process. Never open the account DB
// or acquire the main gateway's signing key in the transcription service.
func runPilotSpeech() error {
	dir := os.Getenv("STATE_DIRECTORY")
	if dir == "" {
		dir = "pilot-speech-state"
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	g := &gateway{dir: dir, requests: make(chan struct{}, 4)}
	server := http.Server{Addr: "127.0.0.1:48709", Handler: g.pilotHandler(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
	return server.ListenAndServe()
}
func (g *gateway) pilotHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/pilot/speech/live", g.pilotSpeech)
	mux.HandleFunc("GET /internal/voice-summary", g.speechSummary)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	return mux
}

var bindingClient = &http.Client{
	Timeout:       3 * time.Second,
	Transport:     &http.Transport{MaxIdleConnsPerHost: 4, IdleConnTimeout: 30 * time.Second},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

// Validate the Host's existing device token on each new utterance. Only the
// local account service sees the token. Invalid credentials cannot fall back
// to the guest path.
func pilotBinding(r *http.Request, endpoint string) bool {
	id := deviceScope(r)
	if !deviceOK.MatchString(id) || !strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
		return false
	}
	body, _ := json.Marshal(map[string]string{"device": id})
	req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return false
	}
	req.Header.Set("Authorization", r.Header.Get("Authorization"))
	req.Header.Set("Content-Type", "application/json")
	response, err := bindingClient.Do(req)
	if err != nil {
		return false
	}
	defer response.Body.Close()
	var reply struct{ State string }
	return response.StatusCode == 200 && json.NewDecoder(io.LimitReader(response.Body, 1024)).Decode(&reply) == nil && reply.State == "active"
}

func (g *gateway) pilotSpeech(w http.ResponseWriter, r *http.Request) {
	g.acceptPilotSpeech(w, r, "http://127.0.0.1:48700/v1/commerce/binding-state")
}

func (g *gateway) acceptPilotSpeech(w http.ResponseWriter, r *http.Request, bindingURL string) {
	if r.Header.Get("Origin") != "" || r.Header.Get("Cookie") != "" {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if _, ok := r.Header["Authorization"]; ok && (len(r.Header.Values("Authorization")) != 1 || !deviceOK.MatchString(deviceScope(r))) {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if !websocket.IsWebSocketUpgrade(r) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	mode := pilotGuest
	if r.Header.Get("Authorization") != "" {
		if !g.publicBudget(r, "pilot-bound-minute", 40, time.Minute) {
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		if !pilotBinding(r, bindingURL) {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		mode = pilotBound
	} else if !g.publicBudget(r, "pilot-asr-minute", 20, time.Minute) || !g.publicBudget(r, "pilot-asr-hour", 180, time.Hour) {
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	g.streamSpeech(w, r, mode)
}
