package main

import (
	"crypto/hmac"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// A zero stored quota keeps the pre-quota defaults. Access is separate so
// disabling a tier and re-enabling it does not erase its chosen capacity.
func (p policy) privateLimit(pro bool) int {
	if p.PrivateRelayMode == "off" || pro && p.PrivateRelayMode == "free" || !pro && p.PrivateRelayMode == "pro" {
		return 0
	}
	n, fallback := p.PrivateRelayFree, 1
	if pro {
		n, fallback = p.PrivateRelayPro, 16
	}
	if n == 0 {
		return fallback
	}
	if n < 1 || n > 100 {
		return 0
	}
	return n
}
func (p policy) validPrivateLimits() bool {
	switch p.PrivateRelayMode {
	case "", "off", "pro", "free":
		return p.PrivateRelayFree >= 0 && p.PrivateRelayFree <= 100 && p.PrivateRelayPro >= 0 && p.PrivateRelayPro <= 100
	}
	return false
}

type privateNode struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Address string `json:"address"`
	Port    int    `json:"port"`
	TLS     int    `json:"tls"`
}
type privateSettings struct {
	Nodes    []privateNode `json:"nodes"`
	Selected string        `json:"selected"`
	Mode     string        `json:"mode"`
	Official bool          `json:"official"`
	Revision int           `json:"revision"`
}
type privateEnrollment struct {
	node    privateNode
	expires time.Time
}
type privateRegistry struct {
	sync.Mutex
	codes map[string]privateEnrollment
}

func publicRelayIP(raw string) bool {
	a, e := netip.ParseAddr(raw)
	if e != nil || !a.Is4() || !a.IsGlobalUnicast() || a.IsPrivate() {
		return false
	}
	for _, prefix := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(prefix).Contains(a) {
			return false
		}
	}
	return true
}

// A per-node TURN REST key, never the account key or a device pairing secret.
func (g *gateway) nodeSecret(id string) string {
	mac := hmac.New(sha256.New, g.signing)
	mac.Write([]byte("sharkode/private-turn/v1/" + id))
	return encode.EncodeToString(mac.Sum(nil))
}
func (g *gateway) enrollRelay(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	ip := requestAddress(r)
	var in struct{ Port, TLS int }
	if g.biz == nil || len(g.signing) < 16 || !publicRelayIP(ip) || json.NewDecoder(http.MaxBytesReader(w, r.Body, 256)).Decode(&in) != nil || in.Port < 1024 || in.Port > 65535 || in.TLS != 0 && (in.TLS != 443 && in.TLS != 5349 || in.TLS == in.Port) {
		w.WriteHeader(400)
		return
	}
	if !g.publicBudget(r, "turn-enroll", 10, time.Hour) {
		w.WriteHeader(429)
		return
	}
	node := privateNode{ID: encode.EncodeToString(random(16)), Address: ip, Port: in.Port, TLS: in.TLS}
	code := fmt.Sprintf("%x", random(12))
	reg := &g.private
	reg.Lock()
	if reg.codes == nil {
		reg.codes = make(map[string]privateEnrollment)
	}
	for k, v := range reg.codes {
		if !time.Now().Before(v.expires) {
			delete(reg.codes, k)
		}
	}
	if len(reg.codes) >= 1024 {
		reg.Unlock()
		w.WriteHeader(429)
		return
	}
	reg.codes[code] = privateEnrollment{node, time.Now().Add(5 * time.Minute)}
	reg.Unlock()
	respond(w, map[string]any{"code": code, "address": ip, "secret": g.nodeSecret(node.ID)})
}
func (g *gateway) privateRelay(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	op := r.PathValue("op")
	host := op == "host"
	u, status := g.authorizeDevice(r, host)
	if status != 200 {
		w.WriteHeader(status)
		return
	}
	if host && deviceScope(r) == "" {
		w.WriteHeader(403)
		return
	}
	if g.biz == nil || len(g.signing) < 16 || g.requiresUpgrade(r, host) || directOnly(u) {
		w.WriteHeader(403)
		return
	}
	var in struct {
		Code, Name, ID, Mode string
		Official             bool
		Revision             int
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&in) != nil {
		w.WriteHeader(400)
		return
	}
	key := "private-turn/" + u
	var pending privateEnrollment
	if op == "claim" {
		if !g.publicBudget(r, "turn-claim", 40, time.Minute) {
			w.WriteHeader(429)
			return
		}
		in.Code = strings.ToLower(strings.TrimSpace(in.Code))
		in.Name = strings.TrimSpace(in.Name)
		if len([]rune(in.Name)) > 32 || strings.ContainsAny(in.Name, "\r\n\t") {
			w.WriteHeader(400)
			return
		}
		g.private.Lock()
		defer g.private.Unlock()
		pending = g.private.codes[in.Code]
		if !time.Now().Before(pending.expires) {
			w.WriteHeader(410)
			return
		}
	}
	var reply any
	denied := errors.New("private relay denied")
	conflict := errors.New("private relay changed")
	txfn := g.biz.db.View
	if op == "claim" || op == "remove" || op == "select" {
		txfn = g.biz.db.Update
	}
	err := txfn(func(tx *bolt.Tx) error {
		var d deviceBinding
		if e := load(tx, "devices", u+"/"+strings.ToLower(r.PathValue("device")), &d); e != nil {
			return e
		}
		if d.Revoked || d.Fingerprint == "" {
			return denied
		}
		p, e := settings(tx)
		if e != nil {
			return e
		}
		c, e := person(tx, u)
		if e != nil {
			return e
		}
		_, until := effective(c, p)
		limit := p.privateLimit(until > 0)
		if c.Disabled {
			return denied
		}
		var s privateSettings
		if e := load(tx, "settings", key, &s); e != nil {
			return e
		}
		if s.Nodes == nil {
			s.Nodes = []privateNode{}
		}
		if s.Mode == "" {
			s.Mode = "auto"
		}
		if op != "list" && op != "ticket" && op != "host" && in.Revision != s.Revision {
			return conflict
		}
		index := func(id string) int {
			for i, n := range s.Nodes {
				if n.ID == id {
					return i
				}
			}
			return -1
		}
		switch op {
		case "claim":
			if len(s.Nodes) >= limit {
				return denied
			}
			n := pending.node
			n.Name = in.Name
			if n.Name == "" {
				n.Name = n.Address
			}
			s.Nodes = append(s.Nodes, n)
			if s.Selected == "" {
				s.Selected = n.ID
			}
		case "remove":
			i := index(in.ID)
			if i < 0 {
				return conflict
			}
			s.Nodes = append(s.Nodes[:i], s.Nodes[i+1:]...)
			if s.Selected == in.ID {
				s.Selected = ""
				s.Mode = "auto"
				s.Official = false
			}
		case "select":
			if in.Mode != "auto" && in.Mode != "first" && in.Mode != "only" {
				return denied
			}
			if in.ID != "" && (index(in.ID) < 0 || index(in.ID) >= limit) {
				return denied
			}
			s.Selected = in.ID
			s.Mode = in.Mode
			s.Official = in.Official && in.Mode != "only"
		case "list":
		case "ticket", "host":
			i := index(s.Selected)
			if i < 0 || i >= limit || host && in.ID != s.Selected {
				return denied
			}
			n := s.Nodes[i]
			expiry := time.Now().Unix() + 600
			username := fmt.Sprintf("%d:%s", expiry, encode.EncodeToString(random(12)))
			// coturn REST credentials as specified by its use-auth-secret mode.
			mac := hmac.New(sha1.New, []byte(g.nodeSecret(n.ID)))
			mac.Write([]byte(username))
			reply = map[string]any{"node": n, "username": username, "credential": base64.StdEncoding.EncodeToString(mac.Sum(nil)), "mode": s.Mode, "official": s.Official, "revision": s.Revision}
			return nil
		default:
			return denied
		}
		if op != "list" {
			s.Revision++
			if e := save(tx, "settings", key, s); e != nil {
				return e
			}
		}
		reply = map[string]any{"settings": s, "limit": limit}
		return nil
	})
	if err == denied {
		w.WriteHeader(403)
		return
	}
	if err == conflict {
		w.WriteHeader(409)
		return
	}
	if err != nil {
		w.WriteHeader(500)
		return
	}
	if op == "claim" {
		delete(g.private.codes, in.Code)
	}
	respond(w, reply)
}
