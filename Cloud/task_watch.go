package main

import (
	"bytes"
	"encoding/json"
	"errors"
	bolt "go.etcd.io/bbolt"
	"io"
	"log"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

type watchRecord struct {
	islandTask                               string // delivery only, no account identifier
	PendingKind                              string
	PendingAt                                int64
	Island                                   islandRegistration
	Token, Window, Environment, Last, Source string
	MuteApproval, MuteInput, MuteFailure     bool
	Completed                                bool
	Expires                                  int64
}

var watchID = regexp.MustCompile("^[a-f0-9]{32}$")
var pushToken = regexp.MustCompile("^[a-f0-9]{64,200}$")
var apnsCache struct {
	sync.Mutex
	token string
	at    time.Time
}

func pushAuth() (string, error) {
	apnsCache.Lock()
	defer apnsCache.Unlock()
	if apnsCache.token != "" && time.Since(apnsCache.at) < 50*time.Minute {
		return apnsCache.token, nil
	}
	kid, iss := os.Getenv("SHARKODE_APNS_KID"), os.Getenv("SHARKODE_APNS_TEAM")
	if kid == "" || iss == "" {
		return "", errors.New("APNs not configured")
	}
	s, e := signAppleClaims(os.Getenv("SHARKODE_APNS_KEY"), kid, map[string]any{"iss": iss, "iat": time.Now().Unix()})
	if e == nil {
		apnsCache.token = s
		apnsCache.at = time.Now()
	}
	return s, e
}
func (g *gateway) taskWatch(w http.ResponseWriter, r *http.Request) {
	dev, task, op := r.PathValue("device"), r.PathValue("task"), r.PathValue("op")
	event := op == "event"
	u, code := g.authorizeDevice(r, event)
	if code != 200 {
		w.WriteHeader(code)
		return
	}
	if (op == "arm" || event) && !g.requireProFeature(w, u, taskReminders) {
		return
	}
	if !watchID.MatchString(task) {
		w.WriteHeader(400)
		return
	}
	key := u + "/" + dev + "/" + task
	var f struct {
		Island                                       islandRegistration
		Token, Window, Environment, Kind, ID, Source string
		Completed                                    bool
		MuteApproval, MuteInput, MuteFailure         bool
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&f) != nil {
		w.WriteHeader(400)
		return
	}
	var sub watchRecord
	if e := g.biz.db.View(func(t *bolt.Tx) error { return load(t, "task-watch", key, &sub) }); e != nil {
		w.WriteHeader(500)
		return
	}
	if op == "island" {
		g.registerIsland(w, key, f.Token, f.Environment, f.Island)
		return
	}
	if op == "arm" {
		if _, e := pushAuth(); e != nil {
			w.WriteHeader(503)
			return
		}
		if !pushToken.MatchString(f.Token) || len(f.Window) == 0 || len(f.Window) > 256 || (f.Environment != "development" && f.Environment != "production") {
			w.WriteHeader(400)
			return
		}
		if !g.publicBudget(r, "watch-arm", 120, time.Hour) {
			w.WriteHeader(429)
			return
		}
		sub = watchRecord{Token: f.Token, Window: f.Window, Source: watchSource(f.Source), Environment: f.Environment, Completed: f.Completed, MuteApproval: f.MuteApproval, MuteInput: f.MuteInput, MuteFailure: f.MuteFailure, Expires: time.Now().Add(24 * time.Hour).Unix()}
		e := g.biz.db.Update(func(t *bolt.Tx) error {
			b := bucket(t, "task-watch")
			c := b.Cursor()
			for k, v := c.First(); k != nil; k, v = c.Next() {
				var old watchRecord
				if json.Unmarshal(v, &old) == nil && old.Expires <= time.Now().Unix() {
					if e := c.Delete(); e != nil {
						return e
					}
				}
			}
			return save(t, "task-watch", key, sub)
		})
		if e != nil {
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(204)
		return
	}
	if op == "cancel" {
		if e := g.biz.db.Update(func(t *bolt.Tx) error { return bucket(t, "task-watch").Delete([]byte(key)) }); e != nil {
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(204)
		return
	}
	if op == "status" {
		if f.Token != "" {
			if !pushToken.MatchString(f.Token) || (f.Environment != "development" && f.Environment != "production") {
				w.WriteHeader(400)
				return
			}
			if sub.Expires > time.Now().Unix() && (sub.Token != f.Token || sub.Environment != f.Environment) {
				err := g.biz.db.Update(func(tx *bolt.Tx) error {
					sub = watchRecord{}
					if err := load(tx, "task-watch", key, &sub); err != nil {
						return err
					}
					if sub.Expires <= time.Now().Unix() {
						return nil
					}
					sub.Island = islandRegistration{}
					sub.Token, sub.Environment = f.Token, f.Environment
					return save(tx, "task-watch", key, sub)
				})
				if err != nil {
					w.WriteHeader(500)
					return
				}
			}
		}
		respond(w, map[string]bool{"active": sub.Expires > time.Now().Unix(), "approval": !sub.MuteApproval, "input": !sub.MuteInput, "failure": !sub.MuteFailure, "completed": sub.Completed})
		return
	}
	if !event || !watchID.MatchString(f.ID) || (f.Kind != "running" && f.Kind != "input_required" && f.Kind != "approval" && f.Kind != "turn_failed" && f.Kind != "turn_finished" && f.Kind != "finished" && f.Kind != "failed") {
		w.WriteHeader(400)
		return
	}
	ok, err := g.biz.allowWatch(u, key, f.ID, f.Kind, sub)
	if err != nil {
		w.WriteHeader(500)
		return
	}
	// Clear stale progress even when the next alert is muted or over quota.
	// A running state never enters the Android alert queue.
	if e := g.androidWatchEvent(key, task, f.ID, f.Kind, f.Source, ok); e != nil {
		w.WriteHeader(500)
		return
	}
	if (!ok && f.Kind != "finished" && f.Kind != "failed") ||
		(f.Kind == "running" && (sub.Island.LiveToken == "" || !sub.Completed)) {
		w.WriteHeader(204)
		return
	}
	if sub.Expires <= time.Now().Unix() || sub.Last == f.ID {
		log.Printf("watch event task=%s kind=%s skipped_expired=%t duplicate=%t", task[:12], f.Kind, sub.Expires <= time.Now().Unix(), sub.Last == f.ID)
		w.WriteHeader(204)
		return
	}
	log.Printf("watch event task=%s kind=%s enabled=%t env=%s", task[:12], f.Kind, sub.enabled(f.Kind), sub.Environment)
	var islandAuth string
	if f.Kind == "running" {
		islandAuth, _ = pushAuth()
	} else if ok && sub.enabled(f.Kind) {
		auth, e := pushAuth()
		islandAuth = auth
		if e != nil {
			w.WriteHeader(503)
			return
		}
		origin := "https://api.push.apple.com"
		if sub.Environment == "development" {
			origin = "https://api.sandbox.push.apple.com"
		}
		source := watchSource(f.Source)
		if source == "" {
			source = sub.Source
		}
		title := watchAlertTitle(f.Kind, source)
		msg := map[string]string{"input_required": "点开任务，补充信息后继续。", "turn_finished": "点开查看这轮回复。", "approval": "点开查看请求，再决定是否允许。", "finished": "点开查看运行结果。", "turn_failed": "点开查看本轮失败原因。", "failed": "点开查看错误信息。"}[f.Kind]
		body, _ := json.Marshal(map[string]any{"aps": map[string]any{"alert": map[string]string{"title": title, "body": msg}, "sound": "default", "thread-id": "watch-" + dev}, "device": dev, "window": sub.Window, "task": task, "kind": f.Kind, "eventID": f.ID, "source": source})
		req, _ := http.NewRequestWithContext(r.Context(), "POST", origin+"/3/device/"+sub.Token, bytes.NewReader(body))
		req.Header.Set("authorization", "bearer "+auth)
		req.Header.Set("apns-topic", "org.example.community.mobile")
		req.Header.Set("apns-push-type", "alert")
		req.Header.Set("apns-collapse-id", f.ID)
		// Allow brief network interruptions while the phone is locked.
		req.Header.Set("apns-expiration", strconv.FormatInt(time.Now().Add(5*time.Minute).Unix(), 10))
		res, e := (&http.Client{Timeout: 8 * time.Second}).Do(req)
		if e != nil {
			w.WriteHeader(502)
			return
		}
		var reply struct{ Reason string }
		if res.StatusCode != 200 {
			_ = json.NewDecoder(io.LimitReader(res.Body, 1024)).Decode(&reply)
		}
		res.Body.Close()
		log.Printf("watch APNs task=%s kind=%s status=%d reason=%q id=%s", task[:12], f.Kind, res.StatusCode, reply.Reason, res.Header.Get("apns-id"))
		if res.StatusCode != 200 {
			w.WriteHeader(502)
			return
		}
	}
	var delivery watchRecord
	e := g.biz.db.Update(func(t *bolt.Tx) error {
		var now watchRecord
		if e := load(t, "task-watch", key, &now); e != nil {
			return e
		}
		if now.Token != sub.Token || now.Expires != sub.Expires {
			return nil
		}
		if now.Last != f.ID {
			now.PendingKind, now.PendingAt = "", 0
			if ok && (f.Kind == "approval" || f.Kind == "input_required") && now.enabled(f.Kind) {
				now.PendingKind, now.PendingAt = f.Kind, time.Now().Unix()
			}
			delivery = now
			delivery.Last = f.ID
			delivery.islandTask = dev + "/" + task
			if islandAuth != "" && now.Island.LiveToken != "" && now.Island.Count > 1 {
				delivery = priorityWatch(t, u+"/", key, delivery, time.Now().Unix())
			}
		}
		if f.Kind == "finished" || f.Kind == "failed" {
			return bucket(t, "task-watch").Delete([]byte(key))
		}
		now.Last = f.ID
		return save(t, "task-watch", key, now)
	})
	if e != nil {
		w.WriteHeader(500)
		return
	}
	if delivery.Island.LiveToken != "" && islandAuth != "" {
		kind, source, id := f.Kind, f.Source, f.ID
		if delivery.PendingKind != "" && delivery.islandTask != dev+"/"+task {
			kind, source, id = delivery.PendingKind, delivery.Source, delivery.Last
		}
		go sendIsland(delivery, kind, source, id, islandAuth, time.Now())
	}
	w.WriteHeader(204)
}

// Return only opaque handles for this authenticated host. Never expose APNs tokens.
func (g *gateway) watchedWindows(w http.ResponseWriter, r *http.Request) {
	user, code := g.authorizeDevice(r, true)
	if code != 200 {
		w.WriteHeader(code)
		return
	}
	prefix := []byte(user + "/" + r.PathValue("device") + "/")
	out := map[string]string{}
	err := g.biz.db.View(func(t *bolt.Tx) error {
		c := bucket(t, "task-watch").Cursor()
		for k, v := c.Seek(prefix); k != nil && bytes.HasPrefix(k, prefix); k, v = c.Next() {
			var rec watchRecord
			if err := json.Unmarshal(v, &rec); err != nil {
				return err
			}
			if rec.Expires > time.Now().Unix() {
				out[string(k[len(prefix):])] = rec.Window
			}
		}
		return androidEach(t, string(prefix), func(k string, s *androidSubscription) error {
			if s.Expires > time.Now().Unix() {
				task, _, _ := strings.Cut(k[len(prefix):], "/")
				if _, exists := out[task]; !exists {
					out[task] = s.Window
				}
			}
			return nil
		})
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, out)
}

func (s watchRecord) enabled(kind string) bool {
	switch kind {
	case "approval":
		return !s.MuteApproval
	case "input_required":
		return !s.MuteInput
	case "failed", "turn_failed":
		return !s.MuteFailure
	case "finished", "turn_finished":
		return s.Completed
	}
	return false
}

func watchSource(raw string) string {
	clean := strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, raw))
	switch strings.ToLower(clean) {
	case "doubaowork", "doubao work":
		return "豆包工作"
	case "workbuddy":
		return "WorkBuddy"
	case "codex":
		return "Codex"
	}
	chars := []rune(clean)
	if len(chars) > 40 {
		return string(chars[:40])
	}
	return clean
}

func watchAlertTitle(kind, source string) string {
	title := map[string]string{"input_required": "💬 需要你回答", "turn_finished": "✅ 本轮回复已完成", "approval": "✋ 等你审批", "finished": "✅ 命令已完成", "turn_failed": "⚠️ 本轮任务失败", "failed": "⚠️ 命令执行失败"}[kind]
	if source == "" {
		return title
	}
	icon, message, _ := strings.Cut(title, " ")
	return icon + " " + source + " · " + message
}

// Only registrations for this account, phone and Live Activity can compete.
// A running update for a different task must not hide an outstanding decision.
func priorityWatch(tx *bolt.Tx, prefix, current string, best watchRecord, now int64) watchRecord {
	c := bucket(tx, "task-watch").Cursor()
	p := []byte(prefix)
	for k, v := c.Seek(p); k != nil && bytes.HasPrefix(k, p); k, v = c.Next() {
		if string(k) == current {
			continue
		}
		var other watchRecord
		if json.Unmarshal(v, &other) != nil || other.PendingAt <= best.PendingAt || other.PendingAt <= now-900 || other.Expires <= now || other.Token != best.Token || other.Island.LiveToken != best.Island.LiveToken || other.Environment != best.Environment || !other.enabled(other.PendingKind) || other.Last == "" {
			continue
		}
		other.islandTask = strings.TrimPrefix(string(k), prefix)
		other.Island = best.Island
		best = other
	}
	return best
}
