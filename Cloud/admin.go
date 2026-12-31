package main

import (
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"

	"strings"
	"time"
)

//go:embed admin.html
var consoleHTML []byte

//go:embed admin_console.js
var consoleJS []byte

//go:embed workbench.js
var workbenchJS []byte

//go:embed admin_film.html
var filmHTML []byte

type auditLine struct {
	At                  time.Time
	Action, User, Actor string
}

func recordAdmin(t *bolt.Tx, action, user string) error {
	return writeAudit(t, "", action, user)
}
func writeAudit(t *bolt.Tx, actor, action, user string) error {
	k, e := bucket(t, "audit").NextSequence()
	if e != nil {
		return e
	}
	return save(t, "audit", fmt.Sprintf("%020d", k), auditLine{time.Now(), action, user, actor})
}

type adminRow struct {
	RegisteredAt                int64
	RegistrationEstimated       bool     `json:",omitempty"`
	Sources                     []string `json:",omitempty"`
	User                        string
	Credits, Confirmed, Devices int
	Until                       int64
	Disabled, BenefitsPaused    bool
}

func countedMember(c customer, now int64) bool {
	return !c.Disabled && !c.BenefitsPaused && c.expiry() > now
}

// Read the current population independently of the reporting window. In
// particular, avoid reading every registration file or enumerating devices.
func (g *gateway) overviewCounts(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	names, err := g.accountNames()
	if err != nil {
		w.WriteHeader(500)
		return
	}
	now, members := time.Now().Unix(), 0
	err = g.biz.db.View(func(t *bolt.Tx) error {
		for _, u := range names {
			if err := r.Context().Err(); err != nil {
				return err
			}
			c, err := person(t, u)
			if err != nil {
				return err
			}
			if countedMember(c, now) {
				members++
			}
		}
		return nil
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	respond(w, map[string]int{"accounts": len(names), "members": members})
}

func (g *gateway) overview(span int, end time.Time) (any, error) {
	names, e := g.accountNames()
	if e != nil {
		return nil, e
	}
	now := time.Now().Unix()
	members, confirmed := 0, 0
	boundDevices, boundAccounts, sendingAccounts := 0, 0, 0
	logs := []auditLine{}
	sales, gifts := 0, 0
	days := []map[string]any{}
	g.flushRoute()
	routes := map[string]int{}
	previous := map[string]int{}
	active, priorActive, pending, late := 0, 0, 0, 0
	first := end.AddDate(0, 0, 1-span).Format("2006-01-02")
	priorFirst := end.AddDate(0, 0, 1-2*span).Format("2006-01-02")
	last := end.Format(time.DateOnly)
	priorLast := end.AddDate(0, 0, -span).Format(time.DateOnly)
	registrations := map[string]int{}
	before := 0
	for _, u := range names {
		stamp, _ := registration(g.dir, u)
		if stamp == 0 {
			continue
		}
		day := time.Unix(stamp, 0).UTC().Add(8 * time.Hour).Format("2006-01-02")
		if day < first {
			before++
		} else {
			registrations[day]++
		}
	}
	e = g.biz.db.View(func(t *bolt.Tx) error {
		for i := span - 1; i >= 0; i-- {
			d := end.AddDate(0, 0, -i).Format("2006-01-02")
			prior := end.AddDate(0, 0, -i-span).Format("2006-01-02")
			before += registrations[d]
			row := map[string]any{"date": d, "accounts": before, "active": 0}
			var snapshot map[string]int
			if err := load(t, "settings", "ledger.snapshot/"+d, &snapshot); err != nil {
				return err
			}
			for key, value := range snapshot {
				row[key] = value
			}
			fields := []string{"attempt", "direct", "ws", "rpc", "picked", "pickupUs", "replied", "replyUs", "pickupTimeout", "replyTimeout"}
			for _, group := range []string{"httpPoll", "httpPicture", "httpCall", "httpUpdates", "httpRoute", "httpOther"} {
				fields = append(fields, group+"Count", group+"Bytes")
			}
			for _, k := range append(fields, probeFields...) {
				n, e := counter(t, "/transport/"+d+"/"+k)
				if e != nil {
					return e
				}
				routes[k] += n
				row[k] = n
				n, err := counter(t, "/transport/"+prior+"/"+k)
				if err != nil {
					return err
				}
				previous[k] += n
			}
			n, e := counter(t, "/all/confirmed/"+d)
			if e != nil {
				return e
			}
			row["count"] = n
			opened, err := readOpenings(t, d)
			if err != nil {
				return err
			}
			if len(opened) > 0 {
				row["experience"] = opened
			}
			slots, err := readTransportGroups(t, d, "open15")
			if err != nil {
				return err
			}
			if len(slots) > 0 {
				row["openSlots"] = slots
			}
			days = append(days, row)
		}
		for _, u := range names {
			c, err := person(t, u)
			if err != nil {
				return err
			}
			row, err := rowFor(t, u, c)
			if err != nil {
				return err
			}
			boundDevices += row.Devices
			if row.Devices > 0 {
				boundAccounts++
			}
			if c.Confirmed > 0 {
				sendingAccounts++
			}
			confirmed += c.Confirmed
			prefix := u + "/active/"
			cur := bucket(t, "counts").Cursor()
			for k, _ := cur.Seek([]byte(prefix + first)); k != nil && strings.HasPrefix(string(k), prefix); k, _ = cur.Next() {
				day := string(k[len(prefix):])
				if day > last {
					break
				}
				date, err := time.Parse("2006-01-02", day)
				if err != nil {
					continue
				}
				index := span - 1 - int(end.Sub(date).Hours()/24)
				if index >= 0 && index < len(days) {
					days[index]["active"] = days[index]["active"].(int) + 1
				}
			}
			if activeBetween(t, u, first, last) {
				active++
			}
			if activeBetween(t, u, priorFirst, priorLast) {
				priorActive++
			}
			if countedMember(c, now) {
				members++
			}
		}
		if e := bucket(t, "transactions").ForEach(func(_, v []byte) error {
			var s sale
			if e := json.Unmarshal(v, &s); e != nil {
				return e
			}
			if !s.Revoked {
				sales++
				if s.Offer == 3 {
					gifts++
				}
			}
			return nil
		}); e != nil {
			return e
		}
		if err := bucket(t, "support").ForEach(func(_, v []byte) error {
			var item supportTicket
			if err := json.Unmarshal(v, &item); err != nil {
				return err
			}
			if item.Closed {
				return nil
			}
			pending++
			if time.Since(time.Unix(item.At, 0)) > 4*time.Hour {
				late++
			}
			return nil
		}); err != nil {
			return err
		}
		cur := bucket(t, "audit").Cursor()
		for k, v := cur.Last(); k != nil && len(logs) < 30; k, v = cur.Prev() {
			var l auditLine
			if e := json.Unmarshal(v, &l); e != nil {
				return e
			}
			day := l.At.UTC().Add(8 * time.Hour).Format("2006-01-02")
			if day < first {
				break
			}
			if day <= end.Format("2006-01-02") {
				logs = append(logs, l)
			}
		}
		return nil
	})
	if e == nil && len(days) > 0 && days[len(days)-1]["date"] == routeDay() {
		for k, v := range map[string]int{"accounts": len(names), "boundDevices": boundDevices, "boundAccounts": boundAccounts, "sendingAccounts": sendingAccounts, "members": members} {
			days[len(days)-1][k] = v
		}
	}
	return map[string]any{"active": active, "priorActive": priorActive, "priorRoutes": previous, "pending": pending, "overdue": late, "routes": routes, "accounts": len(names), "boundDevices": boundDevices, "boundAccounts": boundAccounts, "sendingAccounts": sendingAccounts, "members": members, "confirmed": confirmed, "days": days, "transactions": sales, "redeemed": gifts, "log": logs}, e
}
func (g *gateway) snapshotOverview(now time.Time) error {
	day := now.UTC().Add(8 * time.Hour).Format("2006-01-02")
	end, _ := time.Parse("2006-01-02", day)
	report, err := g.overview(1, end)
	if err != nil {
		return err
	}
	if err := g.archiveGrowth(now); err != nil {
		return err
	}
	fields := report.(map[string]any)
	counts := map[string]int{}
	for _, k := range []string{"accounts", "boundDevices", "boundAccounts", "sendingAccounts", "members"} {
		counts[k] = fields[k].(int)
	}
	return g.biz.db.Update(func(t *bolt.Tx) error {
		if err := pruneProbes(t, now); err != nil {
			return err
		}
		return save(t, "settings", "ledger.snapshot/"+day, counts)
	})
}
func validLimits(l limits) bool {
	return l.Daily >= -1 && l.Daily <= 1000000 && l.Period >= -1 && l.Period <= 100000000 && l.Devices >= -1 && l.Devices <= 10000
}
func reportWindow(w http.ResponseWriter, r *http.Request) (int, time.Time, bool) {
	span := 7
	switch r.URL.Query().Get("days") {
	case "", "7":
	case "30":
		span = 30
	default:
		http.Error(w, "无效统计周期", 400)
		return 0, time.Time{}, false
	}
	today := time.Now().UTC().Add(8 * time.Hour).Format("2006-01-02")
	end, _ := time.Parse("2006-01-02", today)
	if r.URL.Query().Has("start") || r.URL.Query().Has("end") {
		a, ea := time.Parse("2006-01-02", r.URL.Query().Get("start"))
		b, eb := time.Parse("2006-01-02", r.URL.Query().Get("end"))
		n := int(b.Sub(a).Hours()/24) + 1
		if ea != nil || eb != nil || b.After(end) || n < 1 || n > 90 {
			http.Error(w, "日期范围须在今天或之前，最多 90 天", 400)
			return 0, time.Time{}, false
		}
		span = n
		end = b
	}
	return span, end, true
}

func (g *gateway) adminHandler() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /assets/{name}", g.socialAsset)
	m.HandleFunc("GET /workbench.js", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		w.Write(workbenchJS)
	})
	m.HandleFunc("POST /api/android-order", g.manageAndroidOrder)
	m.HandleFunc("GET /api/me", func(w http.ResponseWriter, r *http.Request) { respond(w, who(r)) })
	m.HandleFunc("GET /api/support/image", g.feedbackImage)
	m.HandleFunc("GET /api/support", g.supportInbox)
	m.HandleFunc("POST /api/support", g.supportInbox)
	m.HandleFunc("GET /api/system-push", g.noticeCampaign)
	m.HandleFunc("POST /api/system-push", g.noticeCampaign)
	m.HandleFunc("GET /api/phone-announcement", g.phoneAnnouncement)
	m.HandleFunc("POST /api/phone-announcement", g.phoneAnnouncement)
	m.HandleFunc("GET /api/updates/{platform}", g.updateNotice)
	m.HandleFunc("POST /api/updates/{platform}", g.updateNotice)
	m.HandleFunc("GET /api/email-access", g.adminEmailAccess)
	m.HandleFunc("POST /api/email-access", g.adminEmailAccess)
	m.HandleFunc("GET /api/team", g.team)
	m.HandleFunc("POST /api/team", g.team)
	m.HandleFunc("POST /api/sponsors/access", g.sponsorAccess)
	m.HandleFunc("GET /api/sponsors", g.sponsorReport)
	m.HandleFunc("POST /api/sponsors", g.changeSponsor)
	m.HandleFunc("GET /api/editorial", g.editorial)
	m.HandleFunc("POST /api/editorial", g.editorial)
	m.HandleFunc("GET /console.js", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		w.Write(consoleJS)
	})
	m.HandleFunc("GET /api/records/{kind}", g.records)
	m.HandleFunc("POST /api/mail/preview", previewNewsletter)
	m.HandleFunc("GET /api/mail", g.mailAdmin)
	m.HandleFunc("POST /api/mail", g.mailAdmin)
	m.HandleFunc("GET /api/transactions/{id}/amount", g.transactionAmount)
	m.HandleFunc("GET /api/accounts", g.listAccounts)
	m.HandleFunc("GET /api/accounts/{user}", g.accountDetail)
	m.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		if r.URL.Query().Get("view") == "film" {
			w.Write(filmHTML)
			return
		}
		w.Write(consoleHTML)
	})
	m.HandleFunc("GET /internal-film.mp4", func(w http.ResponseWriter, r *http.Request) {
		// The media lives outside the public web root. ServeFile also handles video seek requests.
		w.Header().Set("Content-Type", "video/mp4")
		w.Header().Set("Cache-Control", "private, no-store")
		http.ServeFile(w, r, filepath.Join(g.dir, "internal-film.mp4"))
	})
	m.HandleFunc("GET /api/friends", g.friendAdmin)
	m.HandleFunc("POST /api/friends", g.friendAdmin)
	m.HandleFunc("POST /api/android-lifetime", g.lifetimeSaleAdmin)
	m.HandleFunc("POST /api/apple-lifetime", g.lifetimeSaleAdmin)
	m.HandleFunc("POST /api/permanent-contact", g.contactAdmin)
	m.HandleFunc("POST /api/member-group", g.contactAdmin)
	m.HandleFunc("GET /api/configuration", func(w http.ResponseWriter, r *http.Request) {
		var cfg policy
		var a, group permanentCampaign
		var sale androidSale
		if err := g.biz.db.View(func(t *bolt.Tx) error {
			var err error
			cfg, err = settings(t)
			if err != nil {
				return err
			}
			if err = load(t, "settings", androidSaleKey, &sale); err != nil {
				return err
			}
			a, err = getCampaign(t)
			if err != nil {
				return err
			}
			if err = load(t, "settings", "member.group", &group); err != nil {
				return err
			}
			if err = load(t, "settings", "member.group.image", &group.Image); err != nil {
				return err
			}
			return load(t, "settings", "permanent.image", &a.Image)
		}); err != nil {
			w.WriteHeader(500)
			return
		}
		now := time.Now().Unix()
		appleSale := map[string]any{"Hidden": !a.live(now), "Regular": a.Regular || a.afterLaunch(now), "Revision": a.Revision}
		contact := map[string]any{"Revision": a.Revision, "Text": a.Text, "ContactTitle": a.ContactTitle, "ContactValue": a.ContactValue, "Image": a.Image}
		respond(w, map[string]any{"androidSale": sale, "appleSale": appleSale, "memberGroup": group, "permanentContact": contact, "policy": cfg, "storeReady": storeSalesOpen(), "storeVerificationConfigured": storeConfigured(), "offersReady": os.Getenv("SHARKODE_CONNECT_KEY") != "" && os.Getenv("SHARKODE_CONNECT_KID") != "" && os.Getenv("SHARKODE_CONNECT_ISSUER") != "", "storeEnvironment": environment()})
	})
	m.HandleFunc("GET /api/voice-usage", g.voiceReport)
	m.HandleFunc("GET /api/overview/counts", g.overviewCounts)
	m.HandleFunc("GET /api/overview/live", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		details := r.URL.Query().Get("details") == "1"
		if details && who(r).Role != "owner" {
			w.WriteHeader(403)
			return
		}
		live := g.routes.dashboard(details)
		day := routeDay()
		if details && g.biz != nil {
			relays := live["relays"].([]relayRow)
			rows := append(relays, live["directs"].([]relayRow)...)
			if err := g.biz.db.View(func(tx *bolt.Tx) error {
				for i := range rows {
					t, e := g.relayTotals(tx, rows[i].user)
					if e != nil {
						return e
					}
					rows[i].Today = t
					week, err := g.weekWatch(tx, rows[i].user)
					if err != nil {
						return err
					}
					rows[i].Week = &week
				}
				return enrichRelays(tx, rows)
			}); err != nil {
				w.WriteHeader(500)
				return
			}
			live["relays"], live["directs"] = rows[:len(relays)], rows[len(relays):]
		}
		// The overview only reads counters.
		if g.biz != nil {
			var ws, rpc, direct, attempt, freeBytes, proBytes int
			err := g.biz.db.View(func(tx *bolt.Tx) error {
				var e error
				if ws, e = counter(tx, "/transport/"+day+"/ws"); e != nil {
					return e
				}
				if direct, e = counter(tx, "/transport/"+day+"/direct"); e != nil {
					return e
				}
				if attempt, e = counter(tx, "/transport/"+day+"/attempt"); e != nil {
					return e
				}
				if freeBytes, e = counter(tx, "/transport/"+day+"/tier-free"); e != nil {
					return e
				}
				if proBytes, e = counter(tx, "/transport/"+day+"/tier-pro"); e != nil {
					return e
				}
				rpc, e = counter(tx, "/transport/"+day+"/rpc")
				return e
			})
			if err == nil {
				live["today"] = map[string]any{"date": day, "ws": ws, "rpc": rpc, "freeBytes": freeBytes, "proBytes": proBytes, "pricePerGB": 0.8, "attempt": attempt, "direct": direct}
			}
		}
		respond(w, live)
	})
	m.HandleFunc("GET /api/overview", func(w http.ResponseWriter, r *http.Request) {
		span, end, ok := reportWindow(w, r)
		if !ok {
			return
		}
		if r.URL.Query().Get("growth") == "1" {
			if who(r).Role != "owner" {
				w.WriteHeader(403)
				return
			}
			if r.URL.Query().Get("archive") == "1" {
				var frozen growthReport
				e := g.biz.db.View(func(t *bolt.Tx) error { return load(t, "settings", "growth.v1/"+end.Format(time.DateOnly), &frozen) })
				if e != nil {
					w.WriteHeader(500)
					return
				}
				if frozen.Schema == 0 {
					w.WriteHeader(404)
					return
				}
				respond(w, frozen)
				return
			}
			report, e := g.growth(span, end, time.Now())
			if e != nil {
				w.WriteHeader(500)
				return
			}
			respond(w, report)
			return
		}
		v, e := g.overview(span, end)
		if e != nil {
			w.WriteHeader(500)
			return
		}
		respond(w, v)
	})
	m.HandleFunc("POST /api/policy", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			policy
			Previous *policy
		}
		p := &input.policy
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 4000)).Decode(&input) != nil || !p.validPrivateLimits() || (p.RelayMode != "" && p.RelayMode != "pro" && p.RelayMode != "off") || p.FileUploadDaily < 0 || p.FileUploadDaily > 1000000 || (p.FileUploadProOnly && p.FileUploadDaily != 0) || !p.Tasks.valid() || !validLimits(p.Free) || p.Member != unlimitedPro() {
			w.WriteHeader(400)
			return
		}
		e := g.biz.db.Update(func(t *bolt.Tx) error {
			current, err := settings(t)
			if err != nil {
				return err
			}
			if (input.Previous != nil && current != *input.Previous) || (input.Previous == nil && (current.RelayMode != p.RelayMode || current.PrivateRelayMode != p.PrivateRelayMode || current.PrivateRelayFree != p.PrivateRelayFree || current.PrivateRelayPro != p.PrivateRelayPro)) {
				return errConflict
			}
			if p.CustomTasks {
				p.TaskRemindersProOnly = p.Tasks == (taskCaps{})
			}
			if e := save(t, "settings", "policy", p); e != nil {
				return e
			}
			return writeAudit(t, who(r).Name, "更新权益规则", fmt.Sprintf("官方中转 %s，私有节点上限 免费 %d 台 / Pro %d 台", map[string]string{"": "所有账号", "pro": "仅 Pro", "off": "停用"}[p.RelayMode], p.privateLimit(false), p.privateLimit(true)))
		})
		if errors.Is(e, errConflict) {
			http.Error(w, errConflict.Error(), 409)
			return
		}
		if e != nil {
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(204)
	})
	m.HandleFunc("POST /api/customer", func(w http.ResponseWriter, r *http.Request) {
		var a struct {
			User, Action, Reason, RequestID string
			Previous                        *struct {
				Credits                  int
				GrantUntil               int64
				Disabled, BenefitsPaused bool
				LifetimeNumber           *uint64 `json:",omitempty"`
			}
			Value          int
			LifetimeNumber *uint64 `json:",omitempty"`
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&a) != nil || len(a.Reason) > 480 || (a.RequestID != "" && !deviceOK.MatchString(a.RequestID)) || a.Value < -1000000 || a.Value > 1000000 {
			w.WriteHeader(400)
			return
		}
		if (a.Action == "setLifetimeNumber" && a.LifetimeNumber == nil) ||
			(a.LifetimeNumber != nil && ((a.Action != "giftPermanent" && a.Action != "setLifetimeNumber") || a.Previous == nil || a.Previous.LifetimeNumber == nil || *a.LifetimeNumber == 0 || *a.LifetimeNumber > 999999)) {
			http.Error(w, "请输入 000001 至 999999 之间的编号。", 400)
			return
		}
		if _, e := g.user(a.User); e != nil {
			w.WriteHeader(404)
			return
		}
		e := g.biz.db.Update(func(t *bolt.Tx) error {
			requestKey := "admin-action/" + a.RequestID
			if a.RequestID != "" {
				prior := bucket(t, "settings").Get([]byte(requestKey))
				if prior != nil {
					payload, _ := json.Marshal(a)
					if string(prior) != string(payload) {
						return errConflict
					}
					return nil
				}
			}
			c, e := person(t, a.User)
			if e != nil {
				return e
			}
			if old := a.Previous; old != nil {
				stale := (old.LifetimeNumber != nil && *old.LifetimeNumber != c.LifetimeNumber) || (a.Action == "credits" && old.Credits != c.Credits) ||
					(a.Action == "memberDays" && old.GrantUntil != c.GrantUntil) ||
					((a.Action == "enable" || a.Action == "disable") && old.Disabled != c.Disabled) ||
					((a.Action == "pauseBenefits" || a.Action == "resumeBenefits") && old.BenefitsPaused != c.BenefitsPaused)
				if stale {
					return errConflict
				}
			}
			oldNumber := c.LifetimeNumber
			switch a.Action {
			case "setLifetimeNumber":
				if !c.permanent() {
					return errConflict
				}
				if e = c.selectNumber(t, *a.LifetimeNumber); e != nil {
					return e
				}
			case "giftPermanent":
				if c.permanent() || c.Disabled || c.BenefitsPaused {
					return errConflict
				}
				if a.LifetimeNumber != nil {
					e = c.selectNumber(t, *a.LifetimeNumber)
				} else {
					e = c.number(t)
				}
				if e != nil {
					return e
				}
				c.GiftPermanent = true
			case "removePermanentGift":
				if !c.GiftPermanent {
					return errConflict
				}
				c.GiftPermanent = false
			case "pauseBenefits":
				c.BenefitsPaused = true
			case "resumeBenefits":
				c.BenefitsPaused = false
			case "disable":
				c.Disabled = true
			case "enable":
				c.Disabled = false
			case "credits":
				if a.Value < 0 && c.Credits < -a.Value {
					return errLimit
				}
				c.Credits += a.Value
			case "memberDays":
				if a.Value < 0 || a.Value > 3650 {
					return errLimit
				}
				base := max(c.GrantUntil, c.SubscriptionUntil, c.NowUntil)
				c.GrantUntil = time.Now().AddDate(0, 0, a.Value).Unix()
				c.shiftBonus(base, time.Now().Unix())
			default:
				return errLimit
			}
			if e := save(t, "accounts", a.User, c); e != nil {
				return e
			}
			if a.RequestID != "" {
				if err := save(t, "settings", requestKey, a); err != nil {
					return err
				}
			}
			label := map[string]string{"giftPermanent": "赠送永久 Pro", "removePermanentGift": "撤回永久 Pro 赠送", "pauseBenefits": "暂停权益", "resumeBenefits": "恢复权益", "disable": "停用账号", "enable": "启用账号", "credits": "调整发送次数", "memberDays": "设置赠送会员天数"}[a.Action]
			if a.Action == "setLifetimeNumber" {
				label = fmt.Sprintf("修改永久会员编号 · %06d → %06d", oldNumber, c.LifetimeNumber)
			} else if a.Action == "giftPermanent" {
				label += fmt.Sprintf(" · %06d", c.LifetimeNumber)
			} else if a.Action == "credits" || a.Action == "memberDays" {
				label = fmt.Sprintf("%s %+d", label, a.Value)
			}
			if reason := strings.TrimSpace(a.Reason); reason != "" {
				label += " · " + reason
			}
			return writeAudit(t, who(r).Name, label, a.User)
		})
		if errors.Is(e, errNumberTaken) {
			http.Error(w, e.Error(), 409)
			return
		}
		if errors.Is(e, errConflict) {
			http.Error(w, "该账号资料已改变，请关闭详情后重新打开。", 409)
			return
		}
		if e != nil {
			w.WriteHeader(400)
			return
		}
		w.WriteHeader(204)
	})
	m.HandleFunc("POST /api/offers", func(w http.ResponseWriter, r *http.Request) {
		var a struct {
			Type, Offer, Expiry string
			Count               int
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&a) != nil || a.Count < 500 || a.Count > 25000 || !resourceID.MatchString(a.Offer) {
			w.WriteHeader(400)
			return
		}
		expires, e := time.Parse("2006-01-02", a.Expiry)
		today := time.Now().UTC().Truncate(24 * time.Hour)
		if e != nil || !expires.After(today) || expires.After(today.AddDate(0, 6, 0)) {
			w.WriteHeader(400)
			return
		}
		a.Offer = os.Getenv("SHARKODE_GIFT_" + strings.ToUpper(a.Offer))
		if !resourceID.MatchString(a.Offer) {
			http.Error(w, "此礼品期限未配置", 400)
			return
		}
		kind, ok := offerCollection(a.Type)
		if !ok {
			w.WriteHeader(400)
			return
		}
		attrs := map[string]any{"numberOfCodes": a.Count, "expirationDate": a.Expiry, "environment": strings.ToUpper(environment())}
		body, _ := json.Marshal(map[string]any{"data": map[string]any{"type": kind + "OneTimeUseCodes", "attributes": attrs, "relationships": map[string]any{"offerCode": map[string]any{"data": map[string]string{"type": kind + "s", "id": a.Offer}}}}})
		v, e := appleRequest(r.Context(), "SHARKODE_CONNECT", "POST", "https://api.appstoreconnect.apple.com/v1/"+kind+"OneTimeUseCodes", string(body), false)
		if e != nil {
			http.Error(w, e.Error(), 502)
			return
		}
		var created struct{ Data struct{ ID string } }
		if json.Unmarshal(v, &created) != nil || !resourceID.MatchString(created.Data.ID) {
			w.WriteHeader(502)
			return
		}
		g.biz.db.Update(func(t *bolt.Tx) error {
			return writeAudit(t, who(r).Name, "生成 Apple 兑换码 "+created.Data.ID, "")
		})
		respond(w, map[string]string{"id": created.Data.ID})
	})
	m.HandleFunc("GET /api/offers/{type}/{id}", func(w http.ResponseWriter, r *http.Request) {
		kind, ok := offerCollection(r.PathValue("type"))
		id := r.PathValue("id")
		if !ok || !resourceID.MatchString(id) {
			w.WriteHeader(400)
			return
		}
		v, e := appleRequest(r.Context(), "SHARKODE_CONNECT", "GET", "https://api.appstoreconnect.apple.com/v1/"+kind+"OneTimeUseCodes/"+url.PathEscape(id)+"/values", "", false)
		if e != nil {
			http.Error(w, e.Error(), 502)
			return
		}
		w.Header().Set("Content-Type", "text/csv")
		w.Header().Set("Content-Disposition", "attachment; filename=sharkode-offers.csv")
		w.Write(v)
	})
	return m
}

var resourceID = regexp.MustCompile("^[A-Za-z0-9_-]{1,120}$")

func offerCollection(kind string) (string, bool) {
	switch kind {
	case "member":
		return "subscriptionOfferCode", true
	}
	return "", false
}
func (g *gateway) startAdmin() error {
	var auth adminCredential
	raw, e := os.ReadFile(filepath.Join(g.dir, "console-auth.json"))
	if e != nil && !errors.Is(e, os.ErrNotExist) {
		return e
	}
	if e == nil {
		if e = json.Unmarshal(raw, &auth); e != nil {
			return e
		}
		if auth.Username == "" || len(auth.Hash) != 32 || len(auth.Salt) < 16 {
			return errors.New("无效的后台凭据")
		}
	}
	ln, e := net.Listen("tcp", "127.0.0.1:48701")
	if e != nil {
		return e
	}
	server := &http.Server{ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 25 * time.Second, IdleTimeout: 30 * time.Second, Handler: g.adminSession(auth)}
	go server.Serve(ln)
	return nil
}
