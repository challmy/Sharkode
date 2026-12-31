package main

import (
	"bytes"
	"encoding/json"
	"errors"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Separate files are retry markers, never credentials. Write the marker before removing data.
// Existing sessions and account creation are refused while the marker is present.
func deletionMark(dir, u string) string { return filepath.Join(dir, ".erase-"+u) }
func erasing(dir, u string) bool        { _, e := os.Stat(deletionMark(dir, u)); return !os.IsNotExist(e) }
func (g *gateway) deleteAccount(w http.ResponseWriter, r *http.Request) {
	u := g.principal(r)
	if u == "" || deviceScope(r) != "" {
		w.WriteHeader(401)
		return
	}
	var req struct{ Confirm string }
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&req) != nil || req.Confirm != u {
		w.WriteHeader(400)
		return
	}
	g.eraseMu.Lock()
	defer g.eraseMu.Unlock()
	if g.principal(r) != u {
		w.WriteHeader(401)
		return
	}
	if e := os.WriteFile(deletionMark(g.dir, u), []byte("pending"), 0600); e != nil {
		w.WriteHeader(500)
		return
	}
	if err := g.eraseMarked(u); err != nil {
		w.WriteHeader(202)
		return
	}
	w.WriteHeader(204)
}
func (g *gateway) resumeDeletions() error {
	g.eraseMu.Lock()
	defer g.eraseMu.Unlock()
	files, e := filepath.Glob(filepath.Join(g.dir, ".erase-*"))
	if e != nil {
		return e
	}
	for _, p := range files {
		u := strings.TrimPrefix(filepath.Base(p), ".erase-")
		if nameOK.MatchString(u) {
			if e = g.eraseMarked(u); e != nil {
				return e
			}
		}
	}
	return nil
}
func (g *gateway) eraseMarked(u string) error {
	// Serialize with the route writer so an already queued sample cannot
	// recreate a removed daily key after the deletion transaction.
	g.routes.writer.Lock()
	defer g.routes.writer.Unlock()
	g.routes.Lock()
	for i := 0; i < 7; i++ {
		delete(g.routes.usage, g.watchKey(bizDate(time.Now()).AddDate(0, 0, -i).Format(time.DateOnly), u))
	}
	for k := range g.routes.watch {
		if strings.HasPrefix(k, u+"/") {
			delete(g.routes.watch, k)
		}
	}
	g.routes.Unlock()
	subID := encode.EncodeToString(g.mailMAC("subscriber", u))
	g.mu.Lock()
	for k, i := range g.grants {
		if i.Owner == u {
			delete(g.grants, k)
		}
	}
	g.mu.Unlock()
	for _, b := range []*business{g.sandboxBiz, g.biz} {
		if b == nil {
			continue
		}
		if e := b.db.Update(func(tx *bolt.Tx) error {
			if e := detachAppleToken(tx, u); e != nil {
				return e
			}
			for _, name := range []string{voiceTable, "tokens", "devices", "counts", "meters", "transactions", "audit", "email-proofs", "mail-outbox", "support", "task-watch", androidWatches, "notice-subs"} {
				bkt := bucket(tx, name)
				keys := [][]byte{}
				err := bkt.ForEach(func(k, v []byte) error {
					key := string(k)
					del := false
					switch name {
					case "notice-subs":
						var sub noticeSub
						if e := json.Unmarshal(v, &sub); e != nil {
							return e
						}
						del = sub.Owner == u
					case "support":
						var x supportTicket
						if e := json.Unmarshal(v, &x); e != nil {
							return e
						}
						del = x.Owner == u
						if del {
							clearImages(tx, x)
						}
					case "tokens":
						var owner string
						if e := json.Unmarshal(v, &owner); e != nil {
							return e
						}
						del = owner == u
					case "transactions":
						var x sale
						if e := json.Unmarshal(v, &x); e != nil {
							return e
						}
						del = x.Owner == u
					case "audit":
						var x auditLine
						if e := json.Unmarshal(v, &x); e != nil {
							return e
						}
						del = x.User == u
					case "email-proofs":
						del = key == "login/"+u || key == "reset/"+u || key == "register/"+u
					case "mail-outbox":
						var x queuedLetter
						if e := json.Unmarshal(v, &x); e != nil {
							return e
						}
						del = x.Subscriber == subID
					default:
						del = bytes.HasPrefix(k, []byte(u+"/"))
					}
					if del {
						keys = append(keys, bytes.Clone(k))
					}
					return nil
				})
				if err != nil {
					return err
				}
				for _, k := range keys {
					if err := bkt.Delete(k); err != nil {
						return err
					}
				}
			}
			if err := bucket(tx, "subscribers").Delete([]byte(subID)); err != nil {
				return err
			}
			if err := bucket(tx, "lifetime-orders").Delete([]byte(u)); err != nil {
				return err
			}
			if e := removeFriends(tx, u); e != nil {
				return e
			}
			today := bizDate(time.Now())
			for i := 0; i < 7; i++ {
				if err := bucket(tx, "counts").Delete([]byte(g.watchKey(today.AddDate(0, 0, -i).Format(time.DateOnly), u))); err != nil {
					return err
				}
			}
			if err := bucket(tx, "settings").Delete([]byte("private-turn/" + u)); err != nil {
				return err
			}
			return bucket(tx, "accounts").Delete([]byte(u))
		}); e != nil {
			return e
		}
	}
	if e := os.Remove(filepath.Join(g.dir, "user-"+u)); e != nil && !errors.Is(e, os.ErrNotExist) {
		return e
	}
	return os.Remove(deletionMark(g.dir, u))
}
