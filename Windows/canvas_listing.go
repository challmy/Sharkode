package main

import (
	"context"
	"maps"
	"slices"
)

type acpListing struct {
	partial       bool
	local         chan *localCatalog
	remaining     int
	localDeadline <-chan struct{}
	acpFinished   bool
	token, next   string
	codex         bool
	cancel        context.CancelFunc
	done          chan struct{}
	updates       chan *acpListing
	reading       bool
	published     map[string]bool
	hintCount     int
	scan          canvasClient
	rows          []object
	page          object
}

func (c *canvasClient) stopListing() {
	if c.pendingACP != nil {
		c.pendingACP.cancel()
		c.pendingACP = nil
	}
}
func (c *canvasClient) applyListing(batch *acpListing, page object) []object {
	rows := c.retainPending(batch, batch.rows)
	// A list-less tool cannot rediscover a native ID after session/new.
	// Reuse only IDs issued to this connection by the same provider command.
	for id, r := range c.acpCreated {
		p, found := batch.scan.acpProviders[r.program.name]
		if !found || !batch.scan.acpNoList[p.name] || p.path != r.program.path || !slices.Equal(p.args, r.program.args) {
			continue
		}
		if _, ok := batch.scan.acpRooms[id]; !ok {
			batch.scan.acpRooms[id] = r
			rows = append(rows, r.view(sharingPreference(canvasACPWrite)))
		}
	}
	for id, j := range c.acpJobs {
		if _, ok := batch.scan.acpRooms[id]; !ok && j.active() {
			batch.scan.acpRooms[id] = j.room
			rows = append(rows, j.room.view(sharingPreference(canvasACPWrite)))
		}
	}
	for _, row := range rows {
		if j := c.acpJobs[cs(row["id"])]; j != nil {
			j.mu.Lock()
			j.statusLocked(row, object{})
			j.mu.Unlock()
		}
	}
	c.acpRooms = batch.scan.acpRooms
	for i, row := range rows {
		if key, _ := c.gravityMatch(cs(row["id"])); key != "" {
			rows[i] = maps.Clone(row)
			rows[i]["replacesLocalID"] = key
		}
	}
	c.acpProviders = batch.scan.acpProviders
	c.acpNoList = batch.scan.acpNoList
	for id := range c.acpHistory {
		old, ok := c.acpRooms[id]
		if !batch.published[id] && (!ok || (!old.resume || old.load) && c.acpHistory[id].fetch == nil) {
			delete(c.acpHistory, id)
		}
	}
	hints, _ := page["detected"].([]string)
	page["detected"] = append(hints, batch.page["detected"].([]string)...)

	return rows
}
func (c *canvasClient) beginListing(ctx context.Context, progressive bool) *acpListing {
	return startACPListing(ctx, progressive, acpPrograms)
}
func startACPListing(ctx context.Context, progressive bool, catalog func() []acpProgram) *acpListing {
	if progressive {
		ctx = context.WithoutCancel(ctx)
	}
	ctx, cancel := context.WithTimeout(ctx, acpDiscoveryLimit)
	b := &acpListing{token: "acp-page/" + uuid(), cancel: cancel, done: make(chan struct{}), page: object{}}
	var publish func([]string)
	if progressive {
		b.updates = make(chan *acpListing, 1)
		// One producer. Replace any unread snapshot without blocking discovery.
		publish = func(hints []string) {
			part := &acpListing{partial: true, page: object{"detected": slices.Clone(hints)}}
			part.scan.acpRooms = maps.Clone(b.scan.acpRooms)
			part.scan.acpProviders = maps.Clone(b.scan.acpProviders)
			part.scan.acpNoList = maps.Clone(b.scan.acpNoList)
			select {
			case <-b.updates:
			default:
			}
			b.updates <- part
		}
	}
	go func() {
		defer close(b.done)
		defer cancel()
		b.rows = b.scan.scanACPUpdates(ctx, b.page, catalog(), publish)
	}()
	return b
}

// Under c.mu, consume cumulative snapshots as disjoint mobile pages.
func (c *canvasClient) takeListing(b, part *acpListing, page object) []object {
	if b.published != nil {
		// Retain rooms created or updated while another tool was starting.
		maps.Copy(part.scan.acpRooms, c.acpRooms)
	} else {
		b.published = map[string]bool{}
	}
	part.published = b.published
	hints := part.page["detected"].([]string)
	part.page["detected"] = hints[b.hintCount:]
	b.hintCount = len(hints)
	part.rows = []object{}
	write := sharingPreference(canvasACPWrite)
	for id, r := range part.scan.acpRooms {
		if !b.published[id] {
			part.rows = append(part.rows, r.view(write))
		}
	}
	sortACPRows(part.rows)
	rows := c.applyListing(part, page)
	for _, r := range rows {
		b.published[cs(r["id"])] = true
	}
	return rows
}
