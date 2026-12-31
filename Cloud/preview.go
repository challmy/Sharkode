package main

import (
	"context"
	"io"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

// A room joins exactly two outbound, authenticated connections. Neither device
// addresses nor the encrypted contents of a session are persisted.
type liveRoom struct {
	peers     [2]*websocket.Conn
	ready     chan struct{}
	done      chan struct{}
	once      sync.Once
	delivered atomic.Bool
	receipt   atomic.Pointer[previewReceipt]
}

func (g *gateway) livePreview(w http.ResponseWriter, r *http.Request) {
	role := r.PathValue("role")
	if (role != "host" && role != "viewer") || !deviceOK.MatchString(r.PathValue("session")) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	host := role == "host"
	user, status := g.authorizeDevice(r, host)
	if status == 200 && directOnly(user) {
		g.routes.live.relayIssue(user, r.PathValue("device"), "direct_required")
		http.Error(w, "direct_required", http.StatusForbidden)
		return
	}
	if status == 200 && g.requiresUpgrade(r, host) {
		status = http.StatusPreconditionFailed
	}
	if status != http.StatusOK {
		w.WriteHeader(status)
		return
	}
	access, ok := g.checkRelay(w, user, true)
	if !ok {
		g.routes.live.client(user, r.PathValue("device"), r, host)
		g.routes.live.relayIssue(user, r.PathValue("device"), access.denied)
		return
	}
	var tier atomic.Value
	tier.Store(access.tier)
	select {
	case g.requests <- struct{}{}:
		defer func() { <-g.requests }()
	default:
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	var hints http.Header
	if host && g.media != nil && access.tier == "free" {
		hints = http.Header{"X-Sharkode-Relay-Profile": {"economy"}}
	}
	socket, err := (&websocket.Upgrader{HandshakeTimeout: 5 * time.Second}).Upgrade(w, r, hints)
	if err != nil {
		return
	}
	defer socket.Close()
	g.routes.live.client(user, r.PathValue("device"), r, host)
	index := 0
	if host {
		index = 1
	}
	key := user + "/" + r.PathValue("device") + "/" + r.PathValue("session")
	g.mu.Lock()
	if g.streams == nil {
		g.streams = make(map[string]*liveRoom)
	}
	room := g.streams[key]
	if room == nil {
		room = &liveRoom{ready: make(chan struct{}), done: make(chan struct{})}
		g.streams[key] = room
	}
	if room.peers[index] != nil {
		g.mu.Unlock()
		return
	}
	room.peers[index] = socket
	if room.peers[1-index] != nil {
		close(room.ready)
	}
	g.mu.Unlock()

	stop := func() {
		room.once.Do(func() {
			g.mu.Lock()
			delete(g.streams, key)
			close(room.done)
			peers := room.peers
			g.mu.Unlock()
			for _, peer := range peers {
				if peer != nil {
					peer.Close()
				}
			}
		})
	}
	defer stop()
	select {
	case <-room.ready:
	case <-time.After(6 * time.Second):
		if r.Context().Err() == nil {
			g.routes.live.relayIssue(user, r.PathValue("device"), "roomTimeout")
		}
		return
	case <-room.done:
		return
	}
	peer := room.peers[1-index]
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	go func() {
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		defer cancel()
		for {
			select {
			case <-room.done:
				return
			case <-ticker.C:
				g.routes.live.client(user, r.PathValue("device"), r, host)
				current, err := g.relayAccess(user)
				if err != nil || current.denied != "" {
					g.routes.live.relayIssue(user, r.PathValue("device"), current.denied)
					stop()
					return
				}
				tier.Store(current.tier)
				if _, status := g.authorizeDevice(r, host); status != http.StatusOK || g.requiresUpgrade(r, host) {
					stop()
					return
				}
			}
		}
	}()
	limit := int64(32768)
	if host {
		limit = 3_500_000
	}
	socket.SetReadLimit(limit)
	var usage relayUsage
	for {
		socket.SetReadDeadline(time.Now().Add(25 * time.Second))
		kind, reader, err := socket.NextReader()
		if err != nil || kind != websocket.BinaryMessage {
			return
		}
		peer.SetWriteDeadline(time.Now().Add(4 * time.Second))
		// Stream ciphertext with TCP backpressure in both directions. On
		// truncation abort the room without finalizing a partial message.
		writer, err := peer.NextWriter(kind)
		if err != nil {
			return
		}
		var dst io.Writer = writer
		if host && g.media != nil {
			dst = mediaWriter{ctx: ctx, dst: writer, budget: g.media, tier: tier.Load().(string), renew: func() { peer.SetWriteDeadline(time.Now().Add(4 * time.Second)) }}
		}
		n, err := io.Copy(dst, reader)
		if err != nil || writer.Close() != nil {
			return
		}
		if host {
			if n > 0 && !room.delivered.Load() {
				room.delivered.Store(true)
			}
			now := time.Now()
			g.watchSample(user, r.PathValue("device"), false, false, now)
			g.tallyRelay(user, r.PathValue("device"), n, false, now)
			g.recordDelivery(&usage, user, bizDate(now).Format(time.DateOnly), n, now, room.receipt.Load())
			g.routes.live.observe(user, r.PathValue("device"), "relay", n)
		}
		g.recordTraffic("ws", tier.Load().(string), int(n))
	}
}
