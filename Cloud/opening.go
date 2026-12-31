package main

import (
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Single user selection, with one or more ICE attempts. Out-of-order reports
// are idempotent. Daily first-opening hashes are pruned alongside the existing probe keys.
type openingReport struct {
	device                                  string
	OS, Host, Network, Quality, Kind, Event string
	Build, Desktop, Attempt, Ms             int
	Warm                                    bool
}
type openingPoint struct {
	Event       string
	Ms, Attempt int
}
type openingState struct {
	day, group, slot string
	expires          time.Time
	seen             map[string]bool
	shown            int
	freezes          int
}

var openingPhases = []string{"start", "outcome", "attempt", "signal", "pair", "channel", "packet", "frame", "decode", "visible", "privateVisible", "relayVisible", "cancel", "denied", "reconnect", "freeze", "timeout", "complete30", "renderUnknown", "thermal", "decodeError", "captureError", "noPacket", "frameIncomplete"}
var openingLimits = []int{100, 200, 300, 500, 750, 1000, 1500, 2000, 2500, 3000, 4000, 5000, 6000, 8000, 10000, 13000, 16000, 20000, 30000, 60000, 120000}

func (r openingReport) valid() bool {
	return slices.Contains(openingPhases, r.Event) && slices.Contains([]string{"ios", "ipad", "android"}, r.OS) && slices.Contains([]string{"macos", "windows", "unknown"}, r.Host) && slices.Contains([]string{"wifi", "cell", "wired", "other"}, r.Network) && slices.Contains([]string{"auto", "smooth", "hd", "original", "responsive", "other"}, r.Quality) && slices.Contains([]string{"open", "switch", "resume"}, r.Kind) && r.Attempt >= 0 && r.Attempt <= 32 && r.Build >= 0 && r.Build <= 99999 && r.Desktop >= 0 && r.Desktop <= 99999 && r.Ms >= 0 && r.Ms <= 120000
}
func (r openingReport) group() string {
	temp := "cold"
	if r.Warm {
		temp = "warm"
	}
	return strings.Join([]string{r.OS, strconv.Itoa(r.Build), r.Host, strconv.Itoa(r.Desktop), r.Network, r.Quality, temp, r.Kind}, ".")
}
func (g *gateway) openingEvent(w http.ResponseWriter, r *http.Request, u, id string) {
	var data struct {
		openingReport
		Points []openingPoint
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
	dec.DisallowUnknownFields()
	if !deviceOK.MatchString(id) || dec.Decode(&data) != nil || dec.Decode(new(any)) != io.EOF || len(data.Points) < 1 || len(data.Points) > 48 {
		w.WriteHeader(400)
		return
	}
	// Cumulative snapshots can arrive more than once. Use the client's
	// monotonic clock for the order within a snapshot. Preserve ties.
	slices.SortStableFunc(data.Points, func(a, b openingPoint) int {
		if a.Ms < b.Ms {
			return -1
		}
		if a.Ms > b.Ms {
			return 1
		}
		return 0
	})
	for _, point := range data.Points {
		data.Event, data.Ms, data.Attempt = point.Event, point.Ms, point.Attempt
		if !data.valid() {
			w.WriteHeader(400)
			return
		}
	}
	data.openingReport.device = r.PathValue("device")
	key := fingerprint(u + "/" + r.PathValue("device") + "/" + id)
	for _, point := range data.Points {
		data.Event, data.Ms, data.Attempt = point.Event, point.Ms, point.Attempt
		if !g.countOpening(key, u, data.openingReport, time.Now()) {
			w.WriteHeader(429)
			return
		}
	}
	if session := r.Header.Get("X-Sharkode-Visible-Preview"); deviceOK.MatchString(session) {
		g.confirmPreview(u, r.PathValue("device"), session, key, data.Points, data.Kind, time.Now())
	}
	w.WriteHeader(204)
}

// Optional display receipt on the existing authenticated experience report.
// Ignore late or mismatched reports without changing access or billing.
type previewReceipt struct{ newDay string }

func (g *gateway) confirmPreview(user, device, session, key string, points []openingPoint, kind string, now time.Time) {
	attempted := false
	found := false
	for _, p := range points {
		if p.Event == "attempt" && p.Attempt > 0 {
			attempted = true
		}
		if p.Event == "relayVisible" {
			found = true
			break
		}
	}
	if !found || g.biz == nil {
		return
	}
	g.mu.Lock()
	room := g.streams[user+"/"+device+"/"+session]
	g.mu.Unlock()
	if room == nil || !room.delivered.Load() || room.receipt.Load() != nil {
		return
	}
	g.routes.Lock()
	o, ok := g.routes.opens[key]
	if !ok || !o.seen["relayVisible"] || o.seen["receipt"] || !now.Before(o.expires) {
		g.routes.Unlock()
		return
	}
	o.seen["receipt"] = true
	newCandidate := o.seen["relayFirst"] && attempted && kind == "open" && !o.seen["visible"]
	g.routes.Unlock()

	receipt := &previewReceipt{}
	if newCandidate && bizDate(now).Format(time.DateOnly) == o.day {
		stamp, estimated := registration(g.dir, user)
		if stamp > 0 && !estimated && stamp <= now.Unix() && bizDate(time.Unix(stamp, 0)) == bizDate(now) {
			receipt.newDay = o.day
		}
	}
	room.receipt.CompareAndSwap(nil, receipt)
}
func (g *gateway) countOpening(key, user string, r openingReport, now time.Time) bool {
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	if m.opens == nil {
		m.opens = map[string]openingState{}
	}
	if now.After(m.pruneOpen) {
		for k, x := range m.opens {
			if !x.expires.After(now) {
				delete(m.opens, k)
			}
		}
		m.pruneOpen = now.Add(15 * time.Second)
	}
	o, ok := m.opens[key]
	if !ok {
		if len(m.opens) >= 8192 {
			return false
		}
		day := bizDate(now).Format(time.DateOnly)
		if m.openingDay != day {
			m.openingDay = day
			m.openingGroups = map[string]bool{}
		}
		group := r.group()
		if !m.openingGroups[group] && len(m.openingGroups) >= 1024 {
			return false
		}
		m.openingGroups[group] = true
		o = openingState{day: day, slot: now.UTC().Add(8 * time.Hour).Truncate(15 * time.Minute).Format("15:04"), expires: now.Add(3 * time.Minute), group: group, seen: map[string]bool{}}
		m.opens[key] = o
	}
	if o.group != r.group() {
		return false
	}
	count := func(metric string) {
		g.countLocked(o.day+"/exp/"+o.group+"/"+metric, 1)
		// Keep a single aggregate per quarter hour, no account or device identifiers.
		// Use the opening's first report, even for later callbacks across midnight.
		if r.Kind == "open" {
			switch metric {
			case "start", "first", "relayFirst", "promoted":
				g.watchOpeningLocked(user, o.day, r.Network, metric)
			case "attempt":
				if o.seen["relayFirst"] && !o.seen["visible"] && r.Ms >= o.shown && r.Attempt > 1 {
					g.watchOpeningLocked(user, o.day, r.Network, "retry")
				}
			}
			switch metric {
			case "start", "directFirst", "relayFirst", "promoted", "first", "outCancel", "outTimeout", "outDecode", "outCapture", "outDenied", "outUnknown":
				g.countLocked(o.day+"/open15/"+o.slot+"/"+metric, 1)
			}
		}
	}
	once := func(event string) bool {
		if o.seen[event] {
			return false
		}
		o.seen[event] = true
		return true
	}
	if once("start") {
		count("start")
		m.daily = append(m.daily, dailyProbe{Key: g.probeKey(o.day, "opening/"+user), Opening: o.group, Day: o.day, First: key})
	}
	event := r.Event
	tag := event
	if event == "attempt" {
		tag += strconv.Itoa(r.Attempt)
	}
	if event == "complete30" || event == "reconnect" {
		age := r.Ms - o.shown
		// Allow timer jitter on the completion marker only. A retry at
		// 30.1 seconds must not enter the 30-second interruption cohort.
		if !o.seen["shown"] || age < 0 || (event == "complete30" && (age < 29900 || age > 32000)) || (event == "reconnect" && age > 30000) {
			return true
		}
		// A reconnect is already a known outcome, even if the user
		// immediately leaves. A later checkpoint must not count it twice.
		if o.seen["directObservation"] {
			if once("observed30") {
				count("observed30")
			}
			if event == "reconnect" && once("interrupted30") {
				count("interrupted30")
			}
		}
	}
	if event == "freeze" {
		if o.freezes >= 8 || !once("gap"+strconv.Itoa(r.Ms)) {
			return true
		}
		o.freezes++
		m.opens[key] = o
		count("gapEvents")
	}
	if !once(tag) {
		return true
	}
	count(event)
	// New viewers append one outcome after the first verified display or
	// when observation ends. Cumulative snapshots are time-sorted above.
	// Older viewers never enter this denominator.
	if event == "outcome" {
		switch {
		case o.seen["shown"]:
			count("outShown")
			if o.seen["timeout"] {
				count("outRecovered")
			}
		case o.seen["renderUnknown"]:
			count("outUnknown")
		case o.seen["cancel"]:
			count("outCancel")
		case o.seen["denied"]:
			count("outDenied")
		case o.seen["decodeError"]:
			count("outDecode")
			m.live.issue(user, r.device, "decodeError", false)
		case o.seen["captureError"]:
			count("outCapture")
			m.live.issue(user, r.device, "captureError", false)
		case o.seen["timeout"]:
			count("outTimeout")
			// One deepest confirmed milestone per timed-out opening, not per retry.
			stage := "BeforeAnswer"
			for _, k := range []string{"signal", "pair", "channel", "packet", "frame", "decode"} {
				if o.seen[k] {
					stage = strings.ToUpper(k[:1]) + k[1:]
				}
			}
			m.live.issue(user, r.device, "timeout"+stage, false)
			if stage == "BeforeAnswer" {
				count("timeoutBeforeAnswer")
			} else {
				count("timeoutAfter" + stage)
			}
		default:
			count("outUnknown")
		}
	}
	if event == "visible" {
		m.live.directPicture(user, r.device, now)
	}
	if event == "visible" || event == "privateVisible" || event == "relayVisible" {
		if event == "visible" && o.seen["relayFirst"] && r.Ms >= o.shown {
			count("promoted")
			for _, limit := range openingLimits {
				if r.Ms-o.shown <= limit {
					count("promotedMs" + strconv.Itoa(limit))
					break
				}
			}
		}
		if r.Attempt == 1 && event == "visible" && !o.seen["shown"] {
			count("first")
			m.daily = append(m.daily, dailyProbe{Key: g.probeKey(o.day, "opening/"+user), Opening: o.group, Day: o.day, Success: key})
		}
		if once("shown") {
			if event == "relayVisible" {
				o.seen["relayFirst"] = true
				count("relayFirst")
			} else if event == "privateVisible" {
				count("privateFirst")
			} else {
				count("directFirst")
				// Separate denominator so days containing legacy data do not
				// silently turn unobserved sessions into successes.
				o.seen["directObservation"] = true
				count("directObservation")
			}
			o.shown = r.Ms
			m.opens[key] = o
			count("shown")
			for _, limit := range openingLimits {
				if r.Ms <= limit {
					count("ms" + strconv.Itoa(limit))
					break
				}
			}
		}
	}
	if slices.Contains([]string{"signal", "pair", "channel", "packet", "frame", "decode", "visible"}, event) {
		for _, limit := range openingLimits {
			if r.Ms <= limit {
				count(event + "Ms" + strconv.Itoa(limit))
				break
			}
		}
	}
	return true
}
func readOpenings(t *bolt.Tx, day string) (map[string]map[string]int, error) {
	return readTransportGroups(t, day, "exp")
}
func readTransportGroups(t *bolt.Tx, day, category string) (map[string]map[string]int, error) {
	out := map[string]map[string]int{}
	prefix := "/transport/" + day + "/" + category + "/"
	cursor := bucket(t, "counts").Cursor()
	for k, _ := cursor.Seek([]byte(prefix)); k != nil && strings.HasPrefix(string(k), prefix); k, _ = cursor.Next() {
		group, event, ok := strings.Cut(string(k[len(prefix):]), "/")
		if !ok {
			continue
		}
		if out[group] == nil {
			out[group] = map[string]int{}
		}
		v, e := counter(t, string(k))
		if e != nil {
			return nil, e
		}
		out[group][event] = v
	}
	return out, nil
}
