package main

import (
	"context"
	"maps"
	"slices"
	"strings"
	"time"
)

// Each scanner owns its maps until delivery. Neither disk I/O nor an external
// application may hold the RPC mutex while a progressive page is waiting.
type localCatalog struct {
	permission string
	result     object
	claim      func() bool
	history    bool
	scan       canvasClient
	rows       []object
	hints      []string
}

func (c *canvasClient) startLocalCatalogs(ctx context.Context, b *acpListing, reader canvasReader) *acpListing {
	var jobs []*localCatalog
	for _, permission := range []string{canvasEditors, canvasCherry, canvasClaude, canvasExtra, canvasHistory} {
		if !sharingPreference(permission) || ((permission == canvasExtra || permission == canvasHistory) && reader == nil) {
			continue
		}
		job := &localCatalog{permission: permission}
		if permission == canvasExtra {
			job.history = sharingPreference(canvasHistory)
		}
		if permission == canvasHistory {
			job.scan.codexLocal = c.codexLocal
		}
		jobs = append(jobs, job)
	}
	var coldReady chan struct{}
	if c.call == nil && (len(jobs) > 0 || b != nil) {
		coldReady = make(chan struct{})
		jobs = append(jobs, &localCatalog{permission: "canvas-allowed"})
	}
	if len(jobs) == 0 {
		return b
	}
	if b == nil {
		b = &acpListing{token: "acp-page/" + uuid(), acpFinished: true}
	}
	local, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	stop := b.cancel
	b.cancel = func() {
		cancel()
		if stop != nil {
			stop()
		}
	}
	b.localDeadline = local.Done()
	b.remaining = len(jobs)
	out := make(chan *localCatalog, len(jobs))
	b.local = out
	for _, job := range jobs {
		go func() {
			page := object{}
			scan := &job.scan
			switch job.permission {
			case "canvas-allowed":
				// Keep process cleanup armed until a live page takes ownership.
				defer close(coldReady)
				scan.startupCtx = local
				scan.listDeadline = time.Now().Add(8 * time.Second)
				if scan.connect() == nil {
					result, err := scan.call("thread/list", canvasListParams(""))
					if err == nil {
						job.result = result
						job.claim = context.AfterFunc(local, scan.disconnect)
					} else {
						scan.disconnect()
					}
				}
			case canvasExtra:
				scan.sources = map[string]canvasSource{}
				job.rows = scan.discoverGravity(reader, page, job.history)
			case canvasHistory:
				scan.discoverCodexLocal(nil)
				// Read disk in parallel but publish after the online IDs, so
				// the phone never sees a duplicate read-only fallback.
				if coldReady != nil {
					select {
					case <-coldReady:
					case <-local.Done():
						return
					}
				}
			case canvasClaude:
				job.rows = scan.discoverClaude()
			case canvasEditors:
				job.rows = scan.discoverEditors(local, page)
			case canvasCherry:
				if root := editorRoot(); root != nil {
					job.rows = scan.databaseSessions(root, true)
					root.Close()
					if len(job.rows) == 0 {
						page["detected"] = []string{"Cherry Studio · 未发现兼容的本地 Agent 会话"}
					}
				}
			}
			job.hints, _ = page["detected"].([]string)
			out <- job
		}()
	}
	return b
}

func (c *canvasClient) applyLocalCatalog(b *acpListing, job *localCatalog, page object) []object {
	if !sharingPreference(job.permission) {
		return nil
	}
	switch job.permission {
	case "canvas-allowed":
		if job.claim != nil && job.claim() {
			scan := &job.scan
			if c.call == nil {
				scan.adopt(c)
				c.call, c.close, c.respond = scan.call, scan.close, scan.respond
				c.expire()
			} else {
				scan.disconnect()
			}
			b.codex = true
			job.rows = c.registerCodexRows(job.result)
			if next := cs(job.result["nextCursor"]); next != "" {
				c.cursors[next] = true
				b.next = next
			}
		} else {
			job.hints = []string{"Codex · 暂不可用，请检查桌面服务和 CLI"}
		}
	case canvasExtra:
		if job.history && !sharingPreference(canvasHistory) {
			return nil
		}
		maps.Copy(c.sources, job.scan.sources)
		// An ACP room may already have reached the phone before its local twin.
		hidden := map[string]bool{}
		for id := range b.published {
			if key, _ := c.gravityMatch(id); key != "" {
				hidden[key] = true
			}
		}
		job.rows = slices.DeleteFunc(job.rows, func(row object) bool { return hidden[cs(row["id"])] })
	case canvasHistory:
		if !sharingPreference(canvasExtra) {
			return nil
		}
		c.codexLocal = job.scan.codexLocal
		online := c.onlineCodexIDs()
		for _, r := range c.codexLocal.cached {
			if b.codex && online[r.native] {
				continue
			}
			job.rows = append(job.rows, r.thread)
		}
	case canvasClaude:
		c.claudeRooms = job.scan.claudeRooms
		for _, row := range job.rows {
			if job := c.claudeJobs[cs(row["id"])]; job != nil && job.running {
				row["phase"] = "running"
			}
		}
	case canvasEditors, canvasCherry:
		if c.editors == nil {
			c.editors = map[string]editorRecord{}
		}
		maps.Copy(c.editors, job.scan.editors)
	}
	hints, _ := page["detected"].([]string)
	page["detected"] = append(hints, job.hints...)
	return job.rows
}

// While an older Codex catalog may use upper-case UUIDs, the local reader
// normalizes native IDs before comparison.
func (c *canvasClient) onlineCodexIDs() map[string]bool {
	online := make(map[string]bool, len(c.catalog))
	for id := range c.catalog {
		online[strings.ToLower(id)] = true
	}
	return online
}

func (c *canvasClient) registerCodexRows(result object) []object {
	var rooms []object
	for _, v := range ca(result["data"]) {
		row := co(v)
		id := cs(row["id"])
		if id == "" || !canvasUserThread(row) {
			continue
		}
		room := canvasRoom(row)
		c.registerWorkspace(row, room)
		if c.drafts[id] != nil {
			room["owned"] = true
		}
		c.catalog[id] = room
		rooms = append(rooms, room)
	}

	return rooms
}
