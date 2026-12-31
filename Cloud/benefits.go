package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

type permanentCampaign struct {
	Revision                      uint64
	Enabled, Regular, AutoRegular bool
	Start, End                    int64 // Unix seconds, half-open interval
	Text                          string
	ContactTitle, ContactValue    string
	Image                         []byte `json:",omitempty"`
}

func getCampaign(t *bolt.Tx) (a permanentCampaign, err error) {
	err = load(t, "settings", "permanent.v2", &a)
	return
}
func (a permanentCampaign) afterLaunch(now int64) bool {
	return a.AutoRegular && !a.Regular && a.End > 0 && now >= a.End
}
func (a permanentCampaign) live(now int64) bool {
	return a.Enabled && a.Start <= now && (a.End == 0 || now < a.End || a.afterLaunch(now))
}

// A manual listing replaces any legacy schedule, keeping the effective SKU
// and the original eligibility cutoff. Contact data is never sent by this action.
func setAppleSale(t *bolt.Tx, hidden bool, revision uint64, operator string) error {
	a, err := getCampaign(t)
	if err != nil {
		return err
	}
	if a.Revision != revision {
		return errConflict
	}
	now := time.Now()
	var cut int64
	if err = load(t, "settings", "lifetime.start.v1", &cut); err != nil {
		return err
	}
	if cut == 0 {
		if a.Enabled && a.Start > 0 && a.Start <= now.Unix() {
			cut = a.Start * 1000
		} else if !hidden {
			cut = now.UnixMilli()
		}
		if cut > 0 {
			if err = save(t, "settings", "lifetime.start.v1", cut); err != nil {
				return err
			}
		}
	}
	a.Regular = a.Regular || a.afterLaunch(now.Unix())
	a.Enabled, a.Start, a.End, a.AutoRegular = !hidden, cut/1000, 0, false
	a.Revision++
	if err = save(t, "settings", "permanent.v2", a); err != nil {
		return err
	}
	action := "上架苹果永久 Pro"
	if hidden {
		action = "下架苹果永久 Pro"
	}
	return writeAudit(t, operator, action, "")
}

func (g *gateway) contactAdmin(w http.ResponseWriter, r *http.Request) {
	group := r.URL.Path == "/api/member-group"
	var a permanentCampaign
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 950000)).Decode(&a) != nil || len(a.Text) > 2000 || len(a.Image) > 650000 {
		w.WriteHeader(400)
		return
	}
	a.ContactTitle = strings.TrimSpace(a.ContactTitle)
	a.ContactValue = strings.TrimSpace(a.ContactValue)
	a.Text = strings.TrimSpace(a.Text)
	if (a.ContactTitle == "") != (a.ContactValue == "") || strings.ContainsAny(a.ContactTitle, "\r\n") || utf8.RuneCountInString(a.ContactTitle) > 32 || utf8.RuneCountInString(a.ContactValue) > 256 {
		w.WriteHeader(400)
		return
	}
	if len(a.Image) > 0 {
		cfg, typ, err := image.DecodeConfig(bytes.NewReader(a.Image))
		if err != nil || (typ != "jpeg" && typ != "png") || cfg.Width > 2048 || cfg.Height > 2048 {
			w.WriteHeader(400)
			return
		}
		if _, _, err = image.Decode(bytes.NewReader(a.Image)); err != nil {
			w.WriteHeader(400)
			return
		}
	}
	err := g.biz.db.Update(func(t *bolt.Tx) error {
		key, imageKey, action := "member.group", "member.group.image", "更新普通 Pro 会员群"
		if !group {
			key, imageKey, action = "permanent.v2", "permanent.image", "更新永久 Pro 专属客服"
		}
		var current permanentCampaign
		if err := load(t, "settings", key, &current); err != nil {
			return err
		}
		if current.Revision != a.Revision {
			return errConflict
		}
		current.Revision++
		current.ContactTitle, current.ContactValue, current.Text = a.ContactTitle, a.ContactValue, a.Text
		if err := save(t, "settings", key, current); err != nil {
			return err
		}
		if err := save(t, "settings", imageKey, a.Image); err != nil {
			return err
		}
		return writeAudit(t, who(r).Name, action, "")
	})
	if errors.Is(err, errConflict) {
		http.Error(w, "配置已变更，请刷新后重试", 409)
		return
	}
	if err != nil {
		w.WriteHeader(500)
		return
	}
	w.WriteHeader(204)
}

// Parse only a standalone legacy WeChat entry. Never rewrite the saved campaign.
var legacyWechat = regexp.MustCompile(`^微信号?\s*[:：•·]\s*([a-zA-Z0-9_-]+)$`)

func (a permanentCampaign) contactFields() (title, value, note string) {
	if a.ContactTitle == "" && a.ContactValue == "" {
		if m := legacyWechat.FindStringSubmatch(strings.TrimSpace(a.Text)); m != nil {
			return "微信号", m[1], ""
		}
	}
	return a.ContactTitle, a.ContactValue, a.Text
}

func contactConfigured(t *bolt.Tx, key, imageKey string) bool {
	var a permanentCampaign
	if load(t, "settings", key, &a) != nil {
		return false
	}
	raw := bucket(t, "settings").Get([]byte(imageKey))
	return a.ContactValue != "" || a.Text != "" || (len(raw) > 2 && raw[0] == '"')
}

func (g *gateway) memberContact(w http.ResponseWriter, u string, permanent bool) {
	var a permanentCampaign
	err := g.biz.db.View(func(t *bolt.Tx) error {
		c, e := person(t, u)
		if e != nil {
			return e
		}
		if c.permanent() != permanent || c.expiry() <= time.Now().Unix() || c.BenefitsPaused || c.Disabled {
			return errDenied
		}
		if !permanent {
			if e = load(t, "settings", "member.group", &a); e != nil {
				return e
			}
			return load(t, "settings", "member.group.image", &a.Image)
		}
		a, e = getCampaign(t)
		if e != nil {
			return e
		}
		return load(t, "settings", "permanent.image", &a.Image)
	})
	if errors.Is(err, errDenied) {
		w.WriteHeader(403)
		return
	}
	if err != nil {
		w.WriteHeader(500)
		return
	}
	w.Header().Set("Cache-Control", "private, no-store")
	// Older clients only render Text.
	text := a.Text
	if a.ContactValue != "" {
		text = strings.TrimSpace(a.ContactTitle + "：" + a.ContactValue + "\n" + a.Text)
	}
	title, value, note := a.ContactTitle, a.ContactValue, a.Text
	if permanent {
		title, value, note = a.contactFields()
	}
	respond(w, map[string]any{"Text": text, "Image": a.Image, "ContactTitle": title, "ContactValue": value, "Note": note})
}
func (c customer) permanent() bool {
	return c.NowLifetime || c.AndroidOrder != "" || c.Lifetime || c.GiftPermanent
}
func (c customer) expiry() int64 {
	if c.permanent() {
		return lifetimeUntil
	}
	return max(c.GrantUntil, c.SubscriptionUntil, c.FriendUntil, c.NowUntil)
}
func (c *customer) number(t *bolt.Tx) error {
	if c.LifetimeNumber > 0 {
		return nil
	}
	for {
		n, e := bucket(t, "lifetime-orders").NextSequence()
		if e != nil {
			return e
		}
		if bucket(t, "settings").Get(numberKey(n)) == nil {
			c.LifetimeNumber = n
			return nil
		}
	}
}

var errNumberTaken = errors.New("该编号已使用或预留，请换一个编号。")

func numberKey(n uint64) []byte { return []byte(fmt.Sprintf("lifetime-number/%06d", n)) }

// The sequence reserves every older automatic number, even after account deletion.
// Record ownership only for custom numbers and displaced automatic numbers.
func (c *customer) selectNumber(t *bolt.Tx, n uint64) error {
	if n == 0 || n > 999999 || c.Token == "" {
		return errLimit
	}
	if c.LifetimeNumber == n {
		return nil
	}
	b := bucket(t, "settings")
	owner := sha256.Sum256([]byte("lifetime-number/" + c.Token))
	prior := b.Get(numberKey(n))
	if (prior != nil || n <= bucket(t, "lifetime-orders").Sequence()) && !bytes.Equal(prior, owner[:]) {
		return errNumberTaken
	}
	if c.LifetimeNumber != 0 {
		if e := b.Put(numberKey(c.LifetimeNumber), owner[:]); e != nil {
			return e
		}
	}
	if e := b.Put(numberKey(n), owner[:]); e != nil {
		return e
	}
	c.LifetimeNumber = n
	return nil
}

// -1 unlimited, 0 Pro only, >0 per account per Beijing day.
type taskCaps struct{ Input, Approval, Completed, Failure int }

func (p policy) caps() taskCaps {
	if p.CustomTasks {
		return p.Tasks
	}
	if p.TaskRemindersProOnly {
		return taskCaps{}
	}
	return taskCaps{-1, -1, -1, -1}
}
func (q taskCaps) valid() bool {
	return min(q.Input, q.Approval, q.Completed, q.Failure) >= -1 && max(q.Input, q.Approval, q.Completed, q.Failure) <= 1000000
}
func (q taskCaps) values() map[string]int {
	return map[string]int{"input": q.Input, "approval": q.Approval, "completed": q.Completed, "failure": q.Failure}
}
func taskClass(kind string) string {
	switch kind {
	case "input_required":
		return "input"
	case "approval":
		return "approval"
	case "failed", "turn_failed":
		return "failure"
	case "finished", "turn_finished", "running":
		return "completed"
	}
	return ""
}

type watchDaily struct {
	Day  string
	Used int
	Seen map[string]bool
}

func watchDay() string { return time.Now().UTC().Add(8 * time.Hour).Format("2006-01-02") }
func watchCount(t *bolt.Tx, u, k string) (d watchDaily, err error) {
	err = load(t, "counts", u+"/watch/"+k, &d)
	if d.Day != watchDay() {
		d = watchDaily{Day: watchDay(), Seen: map[string]bool{}}
	}
	return
}
func (b *business) allowWatch(u, key, id, kind string, s watchRecord) (bool, error) {
	allowed := false
	err := b.db.Update(func(t *bolt.Tx) error {
		p, e := settings(t)
		if e != nil {
			return e
		}
		c, e := person(t, u)
		if e != nil || c.Disabled {
			return e
		}
		_, until := effective(c, p)
		k := taskClass(kind)
		limit := p.caps().values()[k]
		if until > 0 || limit < 0 {
			allowed = true
			return nil
		}
		if limit == 0 {
			return nil
		}
		d, e := watchCount(t, u, k)
		if e != nil {
			return e
		}
		event := key + "/" + id
		if d.Seen[event] {
			allowed = true
			return nil
		}
		if kind == "running" {
			allowed = true
			return nil
		}
		if d.Used >= limit {
			return nil
		}
		now := time.Now().Unix()
		recipient := s.Expires > now && s.enabled(kind) && s.Last != id
		if !recipient {
			if e = androidEach(t, key+"/", func(_ string, a *androidSubscription) error {
				if a.Expires > now && a.enabled(kind) && a.Last != id {
					recipient = true
				}
				return nil
			}); e != nil {
				return e
			}
		}
		if !recipient {
			return nil
		}
		allowed = true
		d.Used++
		d.Seen[event] = true
		return save(t, "counts", u+"/watch/"+k, d)
	})
	return allowed, err
}
