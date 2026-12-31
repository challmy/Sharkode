package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

type speechSample struct {
	bytes      atomic.Int64
	recognized bool
}
type speechUsage struct {
	Month                                string
	Requests, Samples, Recognized, Bytes int64
}

func (g *gateway) speechStats(now time.Time, s *speechSample) (speechUsage, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	month := now.In(voiceZone).Format("2006-01")
	file := filepath.Join(g.dir, "pilot-stats-"+month)
	a := speechUsage{Month: month}
	if b, err := os.ReadFile(file); err == nil {
		if err = json.Unmarshal(b, &a); err != nil {
			return a, err
		}
	} else if !os.IsNotExist(err) {
		return a, err
	}
	if s == nil {
		b, err := os.ReadFile(filepath.Join(g.dir, "qwen-asr-"+month))
		if os.IsNotExist(err) {
			return a, nil
		}
		if err != nil {
			return a, err
		}
		a.Requests, err = strconv.ParseInt(string(b), 10, 64)
		return a, err
	}
	a.Samples++
	a.Bytes += s.bytes.Load()
	if s.recognized {
		a.Recognized++
	}
	b, err := json.Marshal(a)
	if err != nil {
		return a, err
	}
	if err = os.WriteFile(file+".tmp", b, 0600); err != nil {
		return a, err
	}
	return a, os.Rename(file+".tmp", file)
}
func (g *gateway) speechSummary(w http.ResponseWriter, r *http.Request) {
	if !strings.HasPrefix(r.RemoteAddr, "127.0.0.1:") {
		w.WriteHeader(403)
		return
	}
	a, err := g.speechStats(time.Now(), nil)
	if err != nil {
		w.WriteHeader(503)
		return
	}
	respond(w, a)
}
func readSpeechUsage() *speechUsage {
	res, err := (&http.Client{Timeout: time.Second, Transport: bindingClient.Transport, CheckRedirect: bindingClient.CheckRedirect}).Get("http://127.0.0.1:48709/internal/voice-summary")
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	var s speechUsage
	if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&s) != nil {
		return nil
	}
	return &s
}
