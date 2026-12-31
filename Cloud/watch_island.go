package main

import (
	"bytes"
	"context"
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"log"
	"net/http"
	"strconv"
	"time"
)

// The ActivityKit token belongs to one running island, not the phone's alert
// channel. Never transfer it to another notification registration.
type islandRegistration struct {
	LiveToken string
	Started   float64 // Swift Date, seconds since 2001
	Count     int
}

func (g *gateway) registerIsland(w http.ResponseWriter, key, token, env string, reg islandRegistration) {
	now := time.Now()
	age := float64(now.Unix()-978307200) - reg.Started
	if !pushToken.MatchString(token) || !pushToken.MatchString(reg.LiveToken) || len(reg.LiveToken)%2 != 0 || reg.LiveToken == token || reg.Count < 1 || reg.Count > 10000 || age < -300 || age > 9*3600 {
		w.WriteHeader(400)
		return
	}
	status := http.StatusConflict
	err := g.biz.db.Update(func(tx *bolt.Tx) error {
		var sub watchRecord
		if err := load(tx, "task-watch", key, &sub); err != nil {
			return err
		}
		if sub.Token != token || sub.Environment != env || sub.Expires <= now.Unix() {
			return nil
		}
		status = 204
		if sub.Island == reg {
			return nil
		}
		sub.Island = reg
		return save(tx, "task-watch", key, sub)
	})
	if err != nil {
		status = 500
	}
	w.WriteHeader(status)
}

func islandRequest(ctx context.Context, sub watchRecord, kind, source, id, auth string, now time.Time) (*http.Request, error) {
	reg := sub.Island
	if reg.LiveToken == "" || !(sub.enabled(kind) || (kind == "running" && sub.Completed)) || sub.Expires <= now.Unix() || float64(now.Unix()-978307200)-reg.Started > 8*3600 {
		return nil, nil
	}
	host := "https://api.push.apple.com"
	if sub.Environment == "development" {
		host = "https://api.sandbox.push.apple.com"
	}
	app := watchSource(source)
	if app == "" {
		app = sub.Source
	}
	event := "update"
	if (kind == "finished" || kind == "failed") && reg.Count == 1 {
		event = "end"
	}
	// Existing widgets understand failed. A failed turn keeps its subscription alive.
	if kind == "turn_failed" {
		kind = "failed"
	}
	state := map[string]any{"watchedCount": reg.Count, "delivered": reg.Started, "sources": app, "eventKind": kind, "eventID": id, "eventSource": app}
	if sub.islandTask != "" {
		state["eventTask"] = sub.islandTask
		state["eventAt"] = sub.PendingAt
	}
	aps := map[string]any{"event": event, "timestamp": now.Unix(), "content-state": state}
	if event == "end" {
		aps["dismissal-date"] = now.Unix() + 60
	}
	body, err := json.Marshal(map[string]any{"aps": aps})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, "POST", host+"/3/device/"+reg.LiveToken, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("authorization", "bearer "+auth)
	req.Header.Set("apns-topic", "org.example.community.mobile.push-type.liveactivity")
	req.Header.Set("apns-push-type", "liveactivity")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-expiration", strconv.FormatInt(now.Unix()+120, 10))
	return req, nil
}

// A failed island update must not delay or duplicate the user's alert.
func sendIsland(sub watchRecord, kind, source, id, auth string, now time.Time) {
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	req, err := islandRequest(ctx, sub, kind, source, id, auth, now)
	if err != nil || req == nil {
		return
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		log.Printf("watch island transport failed kind=%s", kind)
		return
	}
	defer res.Body.Close()
	var reply struct{ Reason string }
	if res.StatusCode != 200 {
		_ = json.NewDecoder(res.Body).Decode(&reply)
	}
	log.Printf("watch island kind=%s status=%d reason=%q", kind, res.StatusCode, reply.Reason)
}
