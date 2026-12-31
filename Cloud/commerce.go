package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	bolt "go.etcd.io/bbolt"
)

const memberSKU = "org.example.communityapp.pro.monthly"
const quarterlySKU = "org.example.communityapp.pro.quarterly"
const yearlySKU = "org.example.communityapp.pro.yearly"

func subscriptionSKU(id string) bool { return id == memberSKU || id == quarterlySKU || id == yearlySKU }
func unlimitedPro() limits           { return limits{-1, -1, -1} }

type limits struct{ Daily, Period, Devices int }
type policy struct {
	PrivateRelayFree, PrivateRelayPro       int
	RelayMode, PrivateRelayMode             string
	FullscreenProOnly, SkydiveProOnly       bool
	FileUploadDaily                         int
	CustomTasks, PrivacyProOnly             bool
	Tasks                                   taskCaps
	Enforced                                bool
	TaskRemindersProOnly, FileUploadProOnly bool
	Free, Member                            limits
}
type customer struct {
	NowLifetime                                bool
	NowUntil, NowHold, NowChecked              int64
	NowPending, NowResume, NowProduct          string
	AndroidOrder                               string
	GiftPermanent                              bool
	LifetimeNumber                             uint64
	Lifetime                                   bool
	Token                                      string
	Disabled, BenefitsPaused                   bool
	Credits, Confirmed                         int
	GrantUntil, SubscriptionUntil, FriendUntil int64
}
type meter struct {
	Status, Day, Period string
	Credit              bool
}
type accountView struct {
	NowPay                                                 bool           `json:",omitempty"`
	PendingAndroidOrder                                    string         `json:",omitempty"`
	CNYFen                                                 map[string]int `json:",omitempty"`
	AndroidPayReady                                        bool           `json:",omitempty"`
	FullscreenProOnly, SkydiveProOnly                      bool
	FileUploadDaily, FileUploadRemaining                   int
	PrivacyProOnly                                         bool
	TaskDaily, TaskRemaining                               map[string]int
	LifetimeEnd                                            int64
	LifetimeNumber                                         uint64
	Lifetime                                               bool
	GroupAvailable, SupportAvailable                       bool
	LifetimeProduct                                        string
	Username, AppAccountToken                              string
	Credits, Confirmed                                     int
	Until                                                  int64
	Disabled, Enforced, StoreReady                         bool
	QuotaEnforced, TaskRemindersProOnly, FileUploadProOnly bool
	Limits                                                 limits
	Products                                               []string
}
type business struct{ db *bolt.DB }

var tables = []string{voiceTable, audienceTable, "sponsors", "sponsor-images", "sponsor-pages", payTable, friends, "lifetime-orders", "accounts", "settings", "apple-refresh", "apple-revoke", "devices", "meters", "counts", "transactions", "tokens", "audit", "email-proofs", "subscribers", "mail-outbox", "mail-campaigns", "staff", "editorial", "support", "feedback-images", "task-watch", androidWatches, "notice-subs", "notice-queue", "notice-jobs"}
var errLimit = errors.New("当前权益额度已用完")
var errDenied = errors.New("当前账号或设备已停用")

func openBusiness(dir string) (*business, error) {
	db, e := bolt.Open(filepath.Join(dir, "commerce.db"), 0600, &bolt.Options{Timeout: time.Second})
	if e != nil {
		return nil, e
	}
	e = db.Update(func(t *bolt.Tx) error {
		for _, n := range tables {
			if _, e := t.CreateBucketIfNotExists([]byte(n)); e != nil {
				return e
			}
		}
		if err := seedSponsors(t); err != nil {
			return err
		}
		if err := initAndroidHistory(t); err != nil {
			return err
		}
		// Build the daily unique-operator index for historical confirmed reservations once.
		if bucket(t, "settings").Get([]byte("ledger.active.v1")) == nil {
			if err := bucket(t, "meters").ForEach(func(_, raw []byte) error {
				var m meter
				if err := json.Unmarshal(raw, &m); err != nil {
					return err
				}
				if m.Status == "confirmed" {
					return indexActive(t, m.Day)
				}
				return nil
			}); err != nil {
				return err
			}
			return save(t, "settings", "ledger.active.v1", true)
		}
		return nil
	})
	if e != nil {
		db.Close()
		return nil, e
	}
	return &business{db}, nil
}
func bucket(t *bolt.Tx, n string) *bolt.Bucket { return t.Bucket([]byte(n)) }
func load[T any](t *bolt.Tx, n, k string, v *T) error {
	b := bucket(t, n).Get([]byte(k))
	if b == nil {
		return nil
	}
	return json.Unmarshal(b, v)
}
func save(t *bolt.Tx, n, k string, v any) error {
	d, e := json.Marshal(v)
	if e != nil {
		return e
	}
	return bucket(t, n).Put([]byte(k), d)
}
func settings(t *bolt.Tx) (policy, error) {
	p := policy{Free: limits{Daily: 5, Period: -1, Devices: 1}, Member: limits{-1, -1, -1}}
	e := load(t, "settings", "policy", &p)
	p.Member = unlimitedPro()
	if p.CustomTasks {
		p.TaskRemindersProOnly = p.Tasks == (taskCaps{})
	}
	return p, e
}
func person(t *bolt.Tx, u string) (customer, error) {
	var c customer
	if e := load(t, "accounts", u, &c); e != nil {
		return c, e
	}
	if c.Token == "" && t.Writable() {
		bits := random(16)
		bits[6] = bits[6]&15 | 64
		bits[8] = bits[8]&63 | 128
		c.Token = fmt.Sprintf("%x-%x-%x-%x-%x", bits[:4], bits[4:6], bits[6:8], bits[8:10], bits[10:])
		if e := save(t, "tokens", c.Token, u); e != nil {
			return c, e
		}
		if e := save(t, "accounts", u, c); e != nil {
			return c, e
		}
	}
	return c, nil
}
func effective(c customer, p policy) (limits, int64) {
	until := c.expiry()
	if !c.BenefitsPaused && until > time.Now().Unix() {
		return unlimitedPro(), until
	}
	return p.Free, 0
}
func (b *business) view(u string) (a accountView, e error) {
	e = b.db.Update(func(t *bolt.Tx) error {
		c, e := person(t, u)
		if e != nil {
			return e
		}
		p, e := settings(t)
		if e != nil {
			return e
		}
		l, until := effective(c, p)
		// Older phones share one paywall switch. Leave the entry points open in mixed mode;
		// the server still checks each feature independently.
		a = accountView{Username: u, AppAccountToken: c.Token, Credits: c.Credits, Confirmed: c.Confirmed, Until: until, Disabled: c.Disabled,
			Enforced: p.TaskRemindersProOnly && p.FileUploadProOnly, QuotaEnforced: p.Enforced, TaskRemindersProOnly: p.TaskRemindersProOnly, FileUploadProOnly: p.FileUploadProOnly,
			StoreReady: storeSalesOpen(), Limits: l, Products: []string{memberSKU, quarterlySKU, yearlySKU}}
		if order, err := pendingAndroid(t, c.Token); err == nil && order.Token == c.Token && order.State == "pending" && order.Expires+300 > time.Now().Unix() && !c.permanent() {
			a.PendingAndroidOrder = order.ID
		}
		a.GroupAvailable = contactConfigured(t, "member.group", "member.group.image")
		a.SupportAvailable = contactConfigured(t, "permanent.v2", "permanent.image")
		a.PrivacyProOnly = p.PrivacyProOnly
		a.FullscreenProOnly = p.FullscreenProOnly
		a.SkydiveProOnly = p.SkydiveProOnly
		a.FileUploadDaily = -1
		if until == 0 {
			a.FileUploadDaily = p.uploadLimit()
		}
		a.FileUploadRemaining = a.FileUploadDaily
		if a.FileUploadDaily > 0 {
			d, err := watchCount(t, u, "upload")
			if err != nil {
				return err
			}
			a.FileUploadRemaining = max(0, a.FileUploadDaily-d.Used)
		}
		if until == 0 {
			a.TaskDaily = p.caps().values()
			a.TaskRemaining = p.caps().values()
			for k, n := range a.TaskDaily {
				if n > 0 {
					d, e := watchCount(t, u, k)
					if e != nil {
						return e
					}
					a.TaskRemaining[k] = max(0, n-d.Used)
				}
			}
		}
		a.Lifetime = c.permanent()
		if a.Lifetime {
			a.LifetimeNumber = c.LifetimeNumber
			a.Products = []string{}
		} else {
			a.LifetimeProduct, e = lifetimeChoice(t, u, c)
			if e == nil && a.LifetimeProduct != "" {
				camp, err := getCampaign(t)
				if err != nil {
					return err
				}
				if !camp.afterLaunch(time.Now().Unix()) {
					a.LifetimeEnd = camp.End
				}
			}
			if e != nil {
				return e
			}
		}
		return nil
	})
	return
}

// A device-scoped request is authorized separately before reading account benefits.
type proFeature uint8

const (
	taskReminders proFeature = iota
	privacyScreen
	fileUpload
)

func (b *business) proFeatureAllowed(user string, feature proFeature) (bool, error) {
	var allowed bool
	err := b.db.View(func(tx *bolt.Tx) error {
		p, err := settings(tx)
		if err != nil {
			return err
		}
		c, err := person(tx, user)
		if err != nil {
			return err
		}
		_, until := effective(c, p)
		switch feature {
		case taskReminders:
			allowed = !c.Disabled && (!p.TaskRemindersProOnly || until > 0)
		case privacyScreen:
			allowed = !c.Disabled && (!p.PrivacyProOnly || until > 0)
		case fileUpload:
			allowed = !c.Disabled && (!p.FileUploadProOnly || until > 0)
		}
		return nil
	})
	return allowed, err
}

func (g *gateway) requireProFeature(w http.ResponseWriter, user string, feature proFeature) bool {
	allowed, err := g.biz.proFeatureAllowed(user, feature)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		return false
	}
	if !allowed {
		http.Error(w, "pro_feature_required", http.StatusPaymentRequired)
	}
	return allowed
}

func (b *business) blocked(u string) bool {
	if b == nil {
		return false
	}
	var v customer
	e := b.db.View(func(t *bolt.Tx) error { return load(t, "accounts", u, &v) })
	return e != nil || v.Disabled
}
func counter(t *bolt.Tx, k string) (int, error) {
	var v int
	e := load(t, "counts", k, &v)
	return v, e
}
func bump(t *bolt.Tx, k string, n int) error {
	v, e := counter(t, k)
	if e != nil {
		return e
	}
	return save(t, "counts", k, max(0, v+n))
}
func (b *business) measure(u, device, id, op string) error {
	return b.db.Update(func(t *bolt.Tx) error {
		c, e := person(t, u)
		if e != nil {
			return e
		}
		if c.Disabled {
			return errDenied
		}
		k := u + "/" + strings.ToLower(device) + "/" + strings.ToLower(id)
		var m meter
		if e := load(t, "meters", k, &m); e != nil {
			return e
		}
		switch op {
		case "reserve":
			if m.Status == "released" {
				return errDenied
			}
			if m.Status != "" {
				return nil
			}
			p, e := settings(t)
			if e != nil {
				return e
			}
			l, until := effective(c, p)
			date := time.Now().UTC().Add(8 * time.Hour).Format("2006-01-02")
			m = meter{Status: "pending", Day: u + "/day/" + date, Period: fmt.Sprintf("%s/period/%d", u, until)}
			d, e := counter(t, m.Day)
			if e != nil {
				return e
			}
			n, e := counter(t, m.Period)
			if e != nil {
				return e
			}
			if p.Enforced && ((l.Daily >= 0 && d >= l.Daily) || (l.Period >= 0 && n >= l.Period)) {
				if c.Credits <= 0 || c.BenefitsPaused {
					return errLimit
				}
				m.Credit = true
				c.Credits--
			}
			if !m.Credit {
				if e = bump(t, m.Day, 1); e != nil {
					return e
				}
				if e = bump(t, m.Period, 1); e != nil {
					return e
				}
			}
		case "commit", "release":
			if m.Status == "confirmed" || m.Status == "released" {
				return nil
			}
			if m.Status != "pending" {
				return errors.New("没有预留记录")
			}
			if op == "commit" {
				m.Status = "confirmed"
				c.Confirmed++
				if e := indexActive(t, m.Day); e != nil {
					return e
				}
				date := time.Now().UTC().Add(8 * time.Hour).Format("2006-01-02")
				if e := bump(t, "/all/confirmed/"+date, 1); e != nil {
					return e
				}
			} else {
				m.Status = "released"
				if m.Credit {
					c.Credits++
				} else {
					if e = bump(t, m.Day, -1); e != nil {
						return e
					}
					if e = bump(t, m.Period, -1); e != nil {
						return e
					}
				}
			}
		default:
			return errors.New("无效操作")
		}
		if e := save(t, "accounts", u, c); e != nil {
			return e
		}
		if op == "commit" {
			if e := inviteUsage(t, u, device, time.Now().Unix(), true); e != nil {
				return e
			}
		}
		return save(t, "meters", k, m)
	})
}

type deviceBinding struct {
	Fingerprint string
	Revoked     bool
}

func fingerprint(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }
func bindDevice(t *bolt.Tx, u, id, token string) error {
	c, e := person(t, u)
	if e != nil {
		return e
	}
	p, e := settings(t)
	if e != nil {
		return e
	}
	if c.Disabled {
		return errDenied
	}
	l, _ := effective(c, p)
	var d deviceBinding
	k := u + "/" + strings.ToLower(id)
	if e = load(t, "devices", k, &d); e != nil {
		return e
	}
	if p.Enforced && l.Devices >= 0 && (d.Fingerprint == "" || d.Revoked) {
		count := 0
		prefix := u + "/"
		cur := bucket(t, "devices").Cursor()
		for key, v := cur.Seek([]byte(prefix)); key != nil && strings.HasPrefix(string(key), prefix); key, v = cur.Next() {
			var x deviceBinding
			if e = json.Unmarshal(v, &x); e != nil {
				return e
			}
			if !x.Revoked {
				count++
			}
		}
		if count >= l.Devices {
			return errLimit
		}
	}
	return save(t, "devices", k, deviceBinding{fingerprint(token), false})
}
func (b *business) deviceAccess(u, id, token string, host bool, version string) error {
	var d deviceBinding
	var p policy
	k := u + "/" + strings.ToLower(id)
	e := b.db.View(func(t *bolt.Tx) error {
		var e error
		p, e = settings(t)
		if e != nil {
			return e
		}
		return load(t, "devices", k, &d)
	})
	if e != nil {
		return e
	}
	if d.Revoked || (host && d.Fingerprint != "" && d.Fingerprint != fingerprint(token)) {
		return errDenied
	}
	if host && p.Enforced && version != "1" {
		return errors.New("请更新电脑端")
	}
	if host && d.Fingerprint == "" {
		return b.db.Update(func(t *bolt.Tx) error {
			var existing deviceBinding
			if e := load(t, "devices", k, &existing); e != nil {
				return e
			}
			if existing.Revoked {
				return errDenied
			}
			if existing.Fingerprint != "" {
				if existing.Fingerprint != fingerprint(token) {
					return errDenied
				}
				return nil
			}
			return bindDevice(t, u, id, token)
		})
	}
	return nil
}

// Legacy hosts cannot forget an old credential until they see "revoked".
// Match the exact stored device fingerprint, never authorize the old session.
// No ownership, account data, or access is granted by this terminal receipt.
func (g *gateway) retiredHostReceipt(w http.ResponseWriter, r *http.Request) bool {
	op := r.PathValue("op")
	if g.biz == nil || (op != "binding-state" && op != "unlink") {
		return false
	}
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	id := deviceScope(r)
	if !ok || !deviceOK.MatchString(id) {
		return false
	}
	owner, _, _ := strings.Cut(token, ":")
	var in struct{ Device string }
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 512)).Decode(&in) != nil || !strings.EqualFold(id, in.Device) {
		return false
	}
	cred, err := g.user(owner)
	if err != nil || cred.VerifiedEmail != owner {
		return false
	}
	parts := strings.Split(token, ":")
	if g.sign(strings.Join(parts[:3], ":"), cred) == parts[3] {
		return false
	}
	key := owner + "/" + strings.ToLower(id)
	fp := fingerprint(token)
	err = g.biz.db.Update(func(tx *bolt.Tx) error {
		var d deviceBinding
		if e := load(tx, "devices", key, &d); e != nil {
			return e
		}
		if d.Fingerprint != fp {
			return errDenied
		}
		if d.Revoked {
			return nil
		}
		d.Revoked = true
		return save(tx, "devices", key, d)
	})
	if err != nil {
		return false
	}
	if op == "unlink" {
		w.WriteHeader(204)
	} else {
		respond(w, map[string]string{"state": "revoked"})
	}
	return true
}
func (g *gateway) commerceAPI(w http.ResponseWriter, r *http.Request) {
	u := g.principal(r)
	if u == "" || g.biz == nil {
		if g.retiredHostReceipt(w, r) {
			return
		}
		w.WriteHeader(401)
		return
	}
	scope := deviceScope(r)
	op := r.PathValue("op")
	if op == "privacy-access" {
		if scope != "" {
			if e := g.biz.deviceAccess(u, scope, strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "), true, "1"); e != nil {
				w.WriteHeader(403)
				return
			}
		}
		if g.requireProFeature(w, u, privacyScreen) {
			w.WriteHeader(204)
		}
		return
	}
	if op == "meter" || op == "upload-meter" {
		var a struct{ Device, Action, Phase string }
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&a) != nil || !deviceOK.MatchString(a.Device) || !deviceOK.MatchString(a.Action) {
			w.WriteHeader(400)
			return
		}
		if scope == "" || !strings.EqualFold(scope, a.Device) {
			w.WriteHeader(403)
			return
		}
		if e := g.biz.deviceAccess(u, a.Device, strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "), true, "1"); e != nil {
			w.WriteHeader(403)
			return
		}
		measure := g.biz.measure
		if op == "upload-meter" {
			measure = g.biz.uploadDebit
		}
		if e := measure(u, a.Device, a.Action, a.Phase); e != nil {
			if errors.Is(e, errLimit) {
				w.WriteHeader(402)
			} else if errors.Is(e, errDenied) {
				w.WriteHeader(403)
			} else {
				w.WriteHeader(409)
			}
			return
		}
		w.WriteHeader(204)
		return
	}
	if op == "binding-state" {
		var in struct{ Device string }
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 512)).Decode(&in) != nil || !deviceOK.MatchString(in.Device) {
			w.WriteHeader(400)
			return
		}
		id := strings.ToLower(in.Device)
		if scope != "" && !strings.EqualFold(scope, id) {
			w.WriteHeader(403)
			return
		}
		var binding deviceBinding
		if err := g.biz.db.View(func(tx *bolt.Tx) error { return load(tx, "devices", u+"/"+id, &binding) }); err != nil {
			w.WriteHeader(500)
			return
		}
		state := "active"
		if binding.Revoked || scope != "" && binding.Fingerprint != fingerprint(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")) {
			state = "revoked"
		}
		respond(w, map[string]string{"state": state})
		return
	}
	if op == "unlink" {
		var d struct{ Device string }
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 512)).Decode(&d) != nil || !deviceOK.MatchString(d.Device) {
			w.WriteHeader(400)
			return
		}
		if scope != "" && !strings.EqualFold(scope, d.Device) {
			w.WriteHeader(403)
			return
		}
		e := g.biz.db.Update(func(t *bolt.Tx) error {
			key := u + "/" + strings.ToLower(d.Device)
			var binding deviceBinding
			if err := load(t, "devices", key, &binding); err != nil {
				return err
			}
			if binding.Revoked {
				return nil
			}
			if scope != "" && binding.Fingerprint != "" && binding.Fingerprint != fingerprint(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")) {
				return errDenied
			}
			return save(t, "devices", key, deviceBinding{Revoked: true})
		})
		if errors.Is(e, errDenied) {
			w.WriteHeader(403)
			return
		}
		if e != nil {
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(204)
		return
	}
	if scope != "" {
		w.WriteHeader(403)
		return
	}
	if (op == "sandbox-status" || op == "sandbox-lifetime-checkout") && (g.sandboxBiz == nil || g.sandboxBiz == g.biz) {
		w.WriteHeader(500)
		return
	}
	switch op {
	case "friends":
		g.friendsAPI(w, r, u)
	case "permanent-contact", "member-group":
		g.memberContact(w, u, op == "permanent-contact")
	case "nowpay":
		g.nowPayAPI(w, r, u)
	case "android-order", "android-query":
		g.androidCheckout(w, r, u, op)
	case "status":
		a, e := g.biz.view(u)
		if e != nil {
			w.WriteHeader(500)
			return
		}
		a.NowPay = g.now != nil
		a.AndroidPayReady = !a.NowPay && g.androidPay != nil && a.LifetimeProduct != ""
		a.CNYFen = chinaPrices(time.Now())
		respond(w, a)
	case "revoked":
		var ids []string
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192)).Decode(&ids) != nil || len(ids) > 128 {
			w.WriteHeader(400)
			return
		}
		revoked := []string{}
		for _, id := range ids {
			if !deviceOK.MatchString(id) {
				w.WriteHeader(400)
				return
			}
		}
		if err := g.biz.db.View(func(t *bolt.Tx) error {
			for _, id := range ids {
				var d deviceBinding
				if err := load(t, "devices", u+"/"+strings.ToLower(id), &d); err != nil {
					return err
				}
				if d.Revoked {
					revoked = append(revoked, id)
				}
			}
			return nil
		}); err != nil {
			w.WriteHeader(500)
			return
		}
		respond(w, revoked)
	case "lifetime-checkout", "sandbox-lifetime-checkout":
		ledger := g.biz
		if op == "sandbox-lifetime-checkout" {
			ledger = g.sandboxBiz
		}
		var q struct {
			SKU, Token string
			Cancel     bool
		}
		if ledger == nil || !storeConfigured() || (!storeSalesOpen() && op == "lifetime-checkout") {
			w.WriteHeader(503)
			return
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&q) != nil {
			w.WriteHeader(400)
			return
		}
		if err := ledger.reserveLifetime(u, q.SKU, strings.ToLower(q.Token), q.Cancel, op == "sandbox-lifetime-checkout"); err != nil {
			w.WriteHeader(409)
			return
		}
		respond(w, map[string]bool{"ok": true})
	case "verify":
		verifyStorePurchase(w, r, u, g.biz, environment())
	case "sandbox-verify":
		verifyStorePurchase(w, r, u, g.sandboxBiz, "Sandbox")
	case "sandbox-status":
		if g.sandboxBiz == nil {
			w.WriteHeader(503)
			return
		}
		a, err := g.biz.view(u)
		if err != nil {
			w.WriteHeader(500)
			return
		}
		sb, err := g.sandboxBiz.view(u)
		if err != nil {
			w.WriteHeader(500)
			return
		}
		a.AppAccountToken = sb.AppAccountToken
		a.LifetimeProduct = ""
		a.LifetimeEnd = 0
		if !a.Disabled && !sb.Disabled && !a.Lifetime && !sb.Lifetime && storeConfigured() {
			a.Products = append(a.Products, launchSKU, loyaltySKU, annualSKU, lifetimeSKU)
		}
		if sb.Lifetime {
			a.LifetimeNumber = sb.LifetimeNumber
		}
		a.Lifetime = a.Lifetime || sb.Lifetime
		if a.Lifetime {
			a.Products = []string{}
			a.LifetimeProduct = ""
		}
		a.StoreReady = storeConfigured()
		if sb.Until > a.Until {
			a.Until = sb.Until
			a.Limits = sb.Limits
		}
		respond(w, a)
	default:
		w.WriteHeader(404)
	}
}
