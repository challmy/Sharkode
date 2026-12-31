package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"strings"
	"sync"
	"time"
)

const androidWatches = "android-watch"

// One wake signal per device is shared across the phones currently watching it.
type androidWaiters struct {
	mu    sync.Mutex
	byKey map[string]*androidSignal
	count int
}
type androidSignal struct {
	wake  chan struct{}
	count int
}

func (w *androidWaiters) listen(key string) (<-chan struct{}, func()) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.count >= 5000 {
		return nil, nil
	}
	if w.byKey == nil {
		w.byKey = make(map[string]*androidSignal)
	}
	signal := w.byKey[key]
	if signal == nil {
		signal = &androidSignal{wake: make(chan struct{})}
		w.byKey[key] = signal
	}
	signal.count++
	w.count++
	return signal.wake, func() {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.count--
		signal.count--
		if signal.count == 0 && w.byKey[key] == signal {
			delete(w.byKey, key)
		}
	}
}
func (w *androidWaiters) notify(key string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if signal := w.byKey[key]; signal != nil {
		delete(w.byKey, key)
		close(signal.wake)
	}
}

type androidEvent struct {
	Seq                                   uint64
	ID, Task, Kind, Title, Window, Source string
	At                                    int64
}
type androidSubscription struct {
	watchRecord
	Events  []androidEvent
	Running *androidEvent `json:",omitempty"`
}

func androidEach(tx *bolt.Tx, prefix string, visit func(string, *androidSubscription) error) error {
	c := bucket(tx, androidWatches).Cursor()
	p := []byte(prefix)
	for k, v := c.Seek(p); k != nil && bytes.HasPrefix(k, p); k, v = c.Next() {
		var s androidSubscription
		if e := json.Unmarshal(v, &s); e != nil {
			return e
		}
		if e := visit(string(k), &s); e != nil {
			return e
		}
	}
	return nil
}
func (g *gateway) androidWatch(w http.ResponseWriter, r *http.Request) {
	u, code := g.authorizeDevice(r, false)
	if code != 200 {
		w.WriteHeader(code)
		return
	}
	var q struct {
		Install, Task, Window, Source       string
		After                               uint64
		Progress                            *string
		Approval, Input, Failure, Completed bool
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&q) != nil || !watchID.MatchString(q.Install) {
		w.WriteHeader(400)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	prefix := u + "/" + r.PathValue("device") + "/"
	op := r.PathValue("op")
	if op == "poll" {
		// Only requested by an explicitly started foreground monitoring service.
		until := time.NewTimer(12 * time.Second)
		defer until.Stop()
		for {
			wake, release := g.androidSignals.listen(prefix)
			if release == nil {
				w.WriteHeader(429)
				return
			}
			events := []androidEvent{}
			running := []androidEvent{}
			var version strings.Builder
			active := false
			now := time.Now().Unix()
			err := g.biz.db.View(func(t *bolt.Tx) error {
				return androidEach(t, prefix, func(k string, s *androidSubscription) error {
					if !strings.HasSuffix(k, "/"+q.Install) {
						return nil
					}
					if s.Expires > now {
						active = true
						if q.Progress != nil && s.Completed && s.Running != nil && s.Running.At > now-3600 {
							running = append(running, *s.Running)
							version.WriteString(s.Running.Task)
							version.WriteString(s.Running.ID)
						}
					}
					for _, e := range s.Events {
						if e.Seq > q.After && e.At > now-300 {
							events = append(events, e)
						}
					}
					return nil
				})
			})
			if err != nil {
				release()
				w.WriteHeader(500)
				return
			}
			result := map[string]any{"events": events, "active": active}
			// A compact cursor covers additions and removals in stable bucket order.
			changed := false
			if q.Progress != nil {
				cursor := ""
				if len(running) > 0 {
					digest := sha256.Sum256([]byte(version.String()))
					cursor = hex.EncodeToString(digest[:])
				}
				result["progress"], result["running"] = cursor, running
				changed = cursor != *q.Progress
			}
			if !active || len(events) > 0 || changed {
				release()
				respond(w, result)
				return
			}
			select {
			case <-r.Context().Done():
				release()
				return
			case <-until.C:
				release()
				respond(w, result)
				return
			case <-wake:
				release()
			}
		}
	}
	if !watchID.MatchString(q.Task) {
		w.WriteHeader(400)
		return
	}
	key := prefix + q.Task + "/" + q.Install
	var sub androidSubscription
	if op == "set" {
		active := q.Input || q.Approval || q.Completed || q.Failure
		if active && !g.requireProFeature(w, u, taskReminders) {
			return
		}
		if active && (len(q.Window) == 0 || len(q.Window) > 256) {
			w.WriteHeader(400)
			return
		}
		if !g.publicBudget(r, "android-watch", 120, time.Hour) {
			w.WriteHeader(429)
			return
		}
		err := g.biz.db.Update(func(t *bolt.Tx) error {
			b := bucket(t, androidWatches)
			if !active {
				return b.Delete([]byte(key))
			}
			stale := []string{}
			n := 0
			now := time.Now().Unix()
			if err := androidEach(t, u+"/", func(k string, s *androidSubscription) error {
				if s.Expires <= now && (len(s.Events) == 0 || s.Events[len(s.Events)-1].At < now-300) {
					stale = append(stale, k)
				} else {
					n++
				}
				return nil
			}); err != nil {
				return err
			}
			for _, k := range stale {
				if err := b.Delete([]byte(k)); err != nil {
					return err
				}
			}
			if n >= 128 && b.Get([]byte(key)) == nil {
				return errInboxFull
			}
			if err := load(t, androidWatches, key, &sub); err != nil {
				return err
			}
			if !q.Completed || sub.Expires <= now || sub.Window != q.Window {
				sub.Running = nil
			}
			sub.watchRecord = watchRecord{Window: q.Window, Source: watchSource(q.Source), Expires: now + 86400, MuteInput: !q.Input, MuteApproval: !q.Approval, MuteFailure: !q.Failure, Completed: q.Completed, Last: sub.Last}
			return save(t, androidWatches, key, sub)
		})
		if err != nil {
			w.WriteHeader(503)
			return
		}
		g.androidSignals.notify(prefix)
	} else if op == "status" {
		if err := g.biz.db.View(func(t *bolt.Tx) error { return load(t, androidWatches, key, &sub) }); err != nil {
			w.WriteHeader(500)
			return
		}
	} else {
		w.WriteHeader(404)
		return
	}
	active := sub.Expires > time.Now().Unix()
	respond(w, map[string]bool{"input": active && !sub.MuteInput, "approval": active && !sub.MuteApproval, "failure": active && !sub.MuteFailure, "completed": active && sub.Completed})
}
func (g *gateway) androidWatchEvent(key, task, id, kind, source string, permitted bool) error {
	// Avoid a write transaction on iOS-only events.
	found := false
	if err := g.biz.db.View(func(t *bolt.Tx) error {
		k, _ := bucket(t, androidWatches).Cursor().Seek([]byte(key + "/"))
		found = bytes.HasPrefix(k, []byte(key+"/"))
		return nil
	}); err != nil || !found {
		return err
	}
	err := g.biz.db.Update(func(t *bolt.Tx) error {
		updates := map[string]androidSubscription{}
		now := time.Now().Unix()
		err := androidEach(t, key+"/", func(k string, s *androidSubscription) error {
			if s.Expires <= now || s.Last == id {
				return nil
			}
			for _, ev := range s.Events {
				if ev.ID == id {
					return nil
				}
			}
			if kind == "running" && (!permitted || !s.Completed) {
				return nil
			}
			if !permitted && s.Running == nil && kind != "failed" && kind != "finished" {
				return nil
			}
			s.Running = nil
			label := watchSource(source)
			if label == "" {
				label = s.Source
			}
			if kind == "running" {
				s.Running = &androidEvent{ID: id, Task: task, Kind: kind, Window: s.Window, Source: label, At: now}
			} else if permitted && s.enabled(kind) {
				seq, err := bucket(t, androidWatches).NextSequence()
				if err != nil {
					return err
				}
				s.Events = append(s.Events, androidEvent{seq, id, task, kind, watchAlertTitle(kind, label), s.Window, label, now})
				if len(s.Events) > 32 {
					s.Events = s.Events[len(s.Events)-32:]
				}
			}
			s.Last = id
			if kind == "finished" || kind == "failed" {
				s.Expires = now
			}
			updates[k] = *s
			return nil
		})
		if err != nil {
			return err
		}
		for k, s := range updates {
			if err := save(t, androidWatches, k, s); err != nil {
				return err
			}
		}
		return nil
	})
	if err == nil {
		g.androidSignals.notify(strings.TrimSuffix(key, task))
	}
	return err
}
