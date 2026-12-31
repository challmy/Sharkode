package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	bolt "go.etcd.io/bbolt"
)

// Credentials may also be created by the offline CLI. Directory modification time
// invalidates the catalog without requiring either writer to maintain a second database.
type accountDirectory struct {
	mu       sync.Mutex
	modified time.Time
	names    []string
}

func (g *gateway) accountNames() ([]string, error) {
	d := &g.directory
	d.mu.Lock()
	defer d.mu.Unlock()
	stat, err := os.Stat(g.dir)
	if err != nil {
		return nil, err
	}
	if d.names != nil && stat.ModTime().Equal(d.modified) {
		return d.names, nil
	}
	entries, err := os.ReadDir(g.dir)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, f := range entries {
		if u, ok := strings.CutPrefix(f.Name(), "user-"); ok && !f.IsDir() && nameOK.MatchString(u) {
			names = append(names, u)
		}
	}
	sort.SliceStable(names, func(i, j int) bool { return strings.ToLower(names[i]) < strings.ToLower(names[j]) })
	d.names, d.modified = names, stat.ModTime()
	return names, nil
}

func accountState(c customer) string {
	if c.Disabled {
		return "disabled"
	}
	if c.BenefitsPaused {
		return "paused"
	}
	return "active"
}

func rowFor(t *bolt.Tx, u string, c customer) (adminRow, error) {
	row := adminRow{User: u, Credits: c.Credits, Confirmed: c.Confirmed, Until: c.expiry(), Disabled: c.Disabled, BenefitsPaused: c.BenefitsPaused}
	prefix := []byte(u + "/")
	cur := bucket(t, "devices").Cursor()
	for k, v := cur.Seek(prefix); bytes.HasPrefix(k, prefix); k, v = cur.Next() {
		var d deviceBinding
		if err := json.Unmarshal(v, &d); err != nil {
			return row, err
		}
		if !d.Revoked {
			row.Devices++
		}
	}
	return row, nil
}

const pageSize = 25

func requestedSize(q url.Values) (int, bool) {
	if q.Get("pageSize") == "" {
		return pageSize, true
	}
	n, e := strconv.Atoi(q.Get("pageSize"))
	return n, e == nil && slices.Contains([]int{10, 25, 50, 100}, n)
}
func registration(dir, u string) (int64, bool) {
	path := filepath.Join(dir, "user-"+u)
	raw, e := os.ReadFile(path)
	if e != nil {
		return 0, false
	}
	var metadata struct{ RegisteredAt int64 }
	if json.Unmarshal(raw, &metadata) == nil && metadata.RegisteredAt > 0 {
		return metadata.RegisteredAt, false
	}
	// Only Apple-created credential files are never replaced by password reset.
	if strings.HasPrefix(u, "apple-") {
		if t := credentialBirth(path); t > 0 {
			return t, true
		}
	}
	return 0, false
}
func activeStoreSources(tx *bolt.Tx, now int64) (map[string][]string, error) {
	out := map[string][]string{}
	err := bucket(tx, "transactions").ForEach(func(_, raw []byte) error {
		var s sale
		if e := json.Unmarshal(raw, &s); e != nil {
			return e
		}
		if s.Revoked || s.Until <= now || !storeProduct(s.SKU) {
			return nil
		}
		source := "store"
		if lifetimeProduct(s.SKU) {
			source = "lifetime"
		}
		if s.Offer == 3 {
			source = "gift"
		}
		if !slices.Contains(out[s.Owner], source) {
			out[s.Owner] = append(out[s.Owner], source)
		}
		return nil
	})
	return out, err
}
func sourcesFor(s []string, c customer, now int64) []string {
	out := slices.Clone(s)
	if c.SubscriptionUntil <= now {
		out = nil
	} else if len(out) == 0 {
		out = []string{"unknown"}
	}
	if c.AndroidOrder != "" || c.NowLifetime || c.NowUntil > now {
		out = append(out, "alipay")
	}
	if c.FriendUntil > now {
		out = append(out, "friend")
	}
	if c.GiftPermanent || c.GrantUntil > now {
		out = append(out, "admin")
	}
	return out
}
func registrationDay(s string) (int64, bool) {
	if s == "" {
		return 0, true
	}
	t, e := time.ParseInLocation("2006-01-02", s, time.FixedZone("CST", 8*3600))
	return t.Unix(), e == nil
}

type accountPage struct {
	Rows                  []adminRow
	Total, Page, PageSize int
}

func (g *gateway) listAccounts(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	search := strings.ToLower(strings.TrimSpace(query.Get("q")))
	status := query.Get("status")
	size, validSize := requestedSize(query)
	order := query.Get("sort")
	if !slices.Contains([]string{"", "name", "registered_desc", "registered_asc", "until_desc", "until_asc"}, order) {
		http.Error(w, "无效的排序条件", http.StatusBadRequest)
		return
	}
	source := query.Get("source")
	from, okFrom := registrationDay(query.Get("from"))
	to, okTo := registrationDay(query.Get("to"))
	page, err := strconv.Atoi(query.Get("page"))
	if query.Get("page") == "" {
		page, err = 1, nil
	}
	if !validSize || !okFrom || !okTo || (from != 0 && to != 0 && from > to) || !slices.Contains([]string{"", "store", "lifetime", "gift", "admin", "friend", "none", "unknown"}, source) || err != nil || page < 1 || page > 10000000 || len(search) > 96 || (status != "" && status != "active" && status != "paused" && status != "disabled") {
		http.Error(w, "无效的查询条件", 400)
		return
	}
	names, err := g.accountNames()
	if err != nil {
		w.WriteHeader(500)
		return
	}
	result := accountPage{Rows: []adminRow{}, Page: page, PageSize: size}
	start := (page - 1) * size
	err = g.biz.db.View(func(t *bolt.Tx) error {
		now := time.Now().Unix()
		store, e := activeStoreSources(t, now)
		if e != nil {
			return e
		}
		type match struct {
			user       string
			account    customer
			registered int64
			estimated  bool
			sources    []string
			key        int64
		}
		var matches []match
		for _, u := range names {
			if !strings.Contains(strings.ToLower(u), search) {
				continue
			}
			c, err := person(t, u)
			if err != nil {
				return err
			}
			if status != "" && accountState(c) != status {
				continue
			}
			sources := sourcesFor(store[u], c, now)
			if source == "none" && len(sources) > 0 || source != "" && source != "none" && !slices.Contains(sources, source) {
				continue
			}
			var registered int64
			var estimated bool
			if from != 0 || to != 0 || strings.HasPrefix(order, "registered") {
				registered, estimated = registration(g.dir, u)
				if (from != 0 || to != 0) && (registered == 0 || registered < from || to != 0 && registered >= to+86400) {
					continue
				}
			}
			key := registered
			if strings.HasPrefix(order, "until") {
				key = c.expiry()
			}
			matches = append(matches, match{u, c, registered, estimated, sources, key})
		}
		if order != "" && order != "name" {
			sort.SliceStable(matches, func(i, j int) bool {
				a, b := matches[i].key, matches[j].key
				if a == 0 || b == 0 {
					return a != 0 && b == 0
				}
				if strings.HasSuffix(order, "_desc") {
					return a > b
				}
				return a < b
			})
		}
		result.Total = len(matches)
		for _, m := range matches[min(start, result.Total):min(start+size, result.Total)] {
			if from == 0 && to == 0 && !strings.HasPrefix(order, "registered") {
				m.registered, m.estimated = registration(g.dir, m.user)
			}
			row, err := rowFor(t, m.user, m.account)
			if err != nil {
				return err
			}
			row.RegisteredAt, row.RegistrationEstimated, row.Sources = m.registered, m.estimated, m.sources
			result.Rows = append(result.Rows, row)
		}
		return nil
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	respond(w, result)
}

func (g *gateway) accountDetail(w http.ResponseWriter, r *http.Request) {
	u := r.PathValue("user")
	if _, err := g.user(u); err != nil {
		w.WriteHeader(404)
		return
	}
	var out struct {
		adminRow
		RelayToday, RouteWeek         *relayTotals `json:",omitempty"`
		GiftPermanent, PaidPermanent  bool
		LifetimeNumber                uint64
		GrantUntil, SubscriptionUntil int64
		Limits                        limits
		Enforced                      bool
		Log                           []auditLine
	}
	err := g.biz.db.View(func(t *bolt.Tx) error {
		c, e := person(t, u)
		if e != nil {
			return e
		}
		if who(r).Role == "owner" {
			week, err := g.weekWatch(t, u)
			if err != nil {
				return err
			}
			out.RouteWeek = &week
			out.RelayToday, e = g.relayTotals(t, u)
			if e != nil {
				return e
			}
		}
		out.adminRow, e = rowFor(t, u, c)
		if e != nil {
			return e
		}
		now := time.Now().Unix()
		store, e := activeStoreSources(t, now)
		if e != nil {
			return e
		}
		out.Sources = sourcesFor(store[u], c, now)
		out.RegisteredAt, out.RegistrationEstimated = registration(g.dir, u)
		p, e := settings(t)
		if e != nil {
			return e
		}
		out.LifetimeNumber = c.LifetimeNumber
		out.GiftPermanent, out.PaidPermanent = c.GiftPermanent, c.Lifetime || c.NowLifetime || c.AndroidOrder != ""
		out.GrantUntil, out.SubscriptionUntil, out.Enforced = c.GrantUntil, c.SubscriptionUntil, p.Enforced
		out.Limits, _ = effective(c, p)
		out.Log = []auditLine{}
		cur := bucket(t, "audit").Cursor()
		for k, v := cur.Last(); k != nil && len(out.Log) < 12; k, v = cur.Prev() {
			var l auditLine
			if e := json.Unmarshal(v, &l); e != nil {
				return e
			}
			if l.User == u {
				out.Log = append(out.Log, l)
			}
		}
		return nil
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	respond(w, out)
}

var errConflict = errors.New("配置已更新，请刷新后重试")
