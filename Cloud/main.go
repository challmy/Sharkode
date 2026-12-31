// PulseLink's account gateway forwards encrypted requests between two outbound HTTPS clients.
package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var encode = base64.RawURLEncoding
var nameOK = regexp.MustCompile(`^[a-zA-Z0-9._@+-]{1,240}$`)
var deviceOK = regexp.MustCompile(`^[a-fA-F0-9-]{36}$`)

type credential struct {
	RegisteredAt  int64 `json:",omitempty"`
	Salt, Hash    []byte
	VerifiedEmail string `json:",omitempty"`
	OTPOnly       bool   `json:",omitempty"`
}
type envelope struct {
	ID   string `json:"id"`
	Data string `json:"data"`
}
type job struct {
	access relayAccess
	packet envelope
	result chan envelope
	ctx    context.Context
}
type lane struct {
	queues      chan *job
	attachments chan *job
	refs        int
	inflight    map[string]*job
}
type gateway struct {
	private         privateRegistry
	androidPay      *androidMerchant
	now             *nowGateway
	fx              atomic.Pointer[referenceRates]
	fxBackup        atomic.Pointer[referenceRates]
	androidSignals  androidWaiters
	deliverNotice   func(phoneAnnouncement, noticeSub, string) int
	eraseMu         sync.Mutex
	media           *mediaBudget
	routes          routeMeter
	mailer          func(letter) error
	directory       accountDirectory
	challenges      map[string]time.Time
	biz             *business
	sandboxBiz      *business
	public          map[string][]time.Time
	sponsorTraffic  sponsorBudget
	reportTraffic   sponsorBudget
	grants          map[[32]byte]*invitation
	dir             string
	signing         []byte
	mu              sync.Mutex
	lanes           map[string]*lane
	hostLastPullAt  map[string]time.Time
	hostNextPrune   time.Time
	hostActivePulls map[string]int
	clock           func() time.Time
	streams         map[string]*liveRoom
	polls           chan struct{}
	requests        chan struct{}
	auth            chan struct{}
	attempts        map[string][]time.Time
}

const (
	hostOfflineFastFailAfter = 18 * time.Second
	hostPullHistoryTTL       = 24 * time.Hour
	hostPullHistoryPruneAt   = 4096
)

func (g *gateway) nowTime() time.Time {
	if g.clock != nil {
		return g.clock()
	}
	return time.Now()
}

func (g *gateway) pruneHostPullHistoryLocked(now time.Time) {
	if len(g.hostLastPullAt) < hostPullHistoryPruneAt || now.Before(g.hostNextPrune) {
		return
	}
	g.hostNextPrune = now.Add(time.Minute)
	for k, last := range g.hostLastPullAt {
		if g.hostActivePulls[k] == 0 && now.Sub(last) > hostPullHistoryTTL {
			delete(g.hostLastPullAt, k)
		}
	}
}

func (g *gateway) beginHostPull(key string) {
	g.mu.Lock()
	if g.hostActivePulls == nil {
		g.hostActivePulls = map[string]int{}
	}
	if g.hostLastPullAt == nil {
		g.hostLastPullAt = map[string]time.Time{}
	}
	now := g.nowTime()
	g.hostActivePulls[key]++
	g.hostLastPullAt[key] = now
	g.pruneHostPullHistoryLocked(now)
	g.mu.Unlock()
}

func (g *gateway) endHostPull(key string) {
	g.mu.Lock()
	if g.hostActivePulls != nil {
		g.hostActivePulls[key]--
		if g.hostActivePulls[key] <= 0 {
			delete(g.hostActivePulls, key)
		}
	}
	if g.hostLastPullAt == nil {
		g.hostLastPullAt = map[string]time.Time{}
	}
	now := g.nowTime()
	g.hostLastPullAt[key] = now
	g.pruneHostPullHistoryLocked(now)
	g.mu.Unlock()
}

func (g *gateway) isHostConfirmedOffline(key string) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.hostActivePulls[key] > 0 {
		return false
	}
	last, seen := g.hostLastPullAt[key]
	if !seen {
		return false
	}
	age := g.nowTime().Sub(last)
	if age > hostPullHistoryTTL {
		delete(g.hostLastPullAt, key)
		return false
	}
	return age > hostOfflineFastFailAfter
}

func random(n int) []byte { b := make([]byte, n); rand.Read(b); return b }
func derive(password string, salt []byte) []byte {
	b, err := pbkdf2.Key(sha256.New, password, salt, 600000, 32)
	if err != nil {
		panic(err)
	}
	return b
}
func (g *gateway) user(name string) (credential, error) {
	var c credential
	if !nameOK.MatchString(name) {
		return c, errors.New("invalid account")
	}
	if erasing(g.dir, name) {
		return c, errDenied
	}
	b, e := os.ReadFile(filepath.Join(g.dir, "user-"+name))
	if e == nil {
		e = json.Unmarshal(b, &c)
	}
	return c, e
}
func (g *gateway) sign(payload string, c credential) string {
	mac := hmac.New(sha256.New, g.signing)
	mac.Write([]byte(payload))
	mac.Write(c.Hash)
	return encode.EncodeToString(mac.Sum(nil))
}
func (g *gateway) principal(r *http.Request) string {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	parts := strings.Split(token, ":")
	if len(parts) != 4 {
		return ""
	}
	ttl, e := strconv.ParseInt(parts[1], 10, 64)
	if e != nil || time.Now().Unix() >= ttl {
		return ""
	}
	c, e := g.user(parts[0])
	if e != nil || !hmac.Equal([]byte(g.sign(strings.Join(parts[:3], ":"), c)), []byte(parts[3])) {
		return ""
	}
	if g.biz.blocked(parts[0]) {
		return ""
	}
	return parts[0]
}
func respond(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}
func (g *gateway) login(w http.ResponseWriter, r *http.Request) {
	var b struct{ Username, Password string }
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&b) != nil || !nameOK.MatchString(b.Username) {
		w.WriteHeader(400)
		return
	}
	select {
	case g.auth <- struct{}{}:
		defer func() { <-g.auth }()
	default:
		w.WriteHeader(429)
		return
	}
	c, err := g.user(b.Username)
	if err != nil {
		if normalized := normalizedEmail(b.Username); normalized != "" && normalized != b.Username {
			if verified, e := g.user(normalized); e == nil && verified.VerifiedEmail == normalized {
				b.Username = normalized
				c = verified
				err = nil
			}
		}
	}
	// Bound login work per account. Unknown names share one bucket.
	bucket := b.Username
	if err != nil {
		bucket = ""
	}
	now := time.Now()
	g.mu.Lock()
	recent := g.attempts[bucket][:0]
	for _, t := range g.attempts[bucket] {
		if now.Sub(t) < time.Minute {
			recent = append(recent, t)
		}
	}
	allowed := len(recent) < 12
	if allowed {
		recent = append(recent, now)
	}
	g.attempts[bucket] = recent
	g.mu.Unlock()
	if !allowed {
		w.WriteHeader(429)
		return
	}
	hash := derive(b.Password, c.Salt)
	if err != nil || c.OTPOnly || g.biz.blocked(b.Username) || subtle.ConstantTimeCompare(c.Hash, hash) != 1 {
		w.WriteHeader(401)
		return
	}
	if c.VerifiedEmail != "" && !g.emailEnabled(w) {
		return
	}
	respond(w, map[string]string{"token": g.issue(b.Username, c, encode.EncodeToString(random(16)), 90*24*time.Hour), "username": b.Username})
}
func (g *gateway) issue(user string, c credential, kind string, ttl time.Duration) string {
	payload := fmt.Sprintf("%s:%d:%s", user, time.Now().Add(ttl).Unix(), kind)
	return payload + ":" + g.sign(payload, c)
}
func (g *gateway) authorizeDevice(r *http.Request, host bool) (string, int) {
	user := g.principal(r)
	if user == "" {
		return "", 401
	}
	id := r.PathValue("device")
	if scope := deviceScope(r); scope != "" && (scope != id || !host) {
		return "", 403
	}
	if !deviceOK.MatchString(id) {
		return "", 400
	}
	if g.biz != nil {
		if host && deviceScope(r) == "" {
			var p policy
			e := g.biz.db.View(func(t *bolt.Tx) error { var e error; p, e = settings(t); return e })
			if e != nil || p.Enforced {
				return "", 403
			}
		}
		if e := g.biz.deviceAccess(user, id, strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "), host && deviceScope(r) != "", r.Header.Get("X-Sharkode-Meter")); e != nil {
			return "", 403
		}
	}
	return user, http.StatusOK
}

func (g *gateway) route(w http.ResponseWriter, r *http.Request) {
	op := r.PathValue("op")
	user, status := g.authorizeDevice(r, op != "call")
	if status == 200 && (op == "call" || op == "pull") && g.requiresUpgrade(r, op == "pull") {
		status = http.StatusPreconditionFailed
	}
	if status != http.StatusOK {
		w.WriteHeader(status)
		return
	}
	id := r.PathValue("device")
	if g.biz != nil && r.PathValue("op") == "call" && r.Header.Get("X-Sharkode-Traffic") == "privacy" && !g.requireProFeature(w, user, privacyScreen) {
		return
	}
	if g.biz != nil && r.PathValue("op") == "call" && r.Header.Get("X-Sharkode-Traffic") == "attachment" && !g.requireProFeature(w, user, fileUpload) {
		return
	}
	if op == "call" && directOnly(user) && !allowDirectCall(w, r) {
		if r.Header.Get("X-Sharkode-Video") == "relay" {
			g.routes.live.relayIssue(user, id, "direct_required")
		}
		return
	}
	slots := g.requests
	if r.PathValue("op") == "pull" {
		g.routes.live.client(user, id, r, true)
		slots = g.polls
	}
	select {
	case slots <- struct{}{}:
		defer func() { <-slots }()
	default:
		w.WriteHeader(503)
		return
	}
	key := user + "/" + id
	g.mu.Lock()
	l := g.lanes[key]
	if l == nil {
		l = &lane{queues: make(chan *job), attachments: make(chan *job), inflight: map[string]*job{}}
		g.lanes[key] = l
	}
	l.refs++
	g.mu.Unlock()
	defer func() {
		g.mu.Lock()
		l.refs--
		if l.refs == 0 {
			delete(g.lanes, key)
		}
		g.mu.Unlock()
	}()
	ctx, cancel := context.WithTimeout(r.Context(), 12*time.Second)
	defer cancel()
	if op == "pull" {
		g.beginHostPull(key)
		defer g.endHostPull(key)
		// Service waiting interactive calls before taking the next file chunk.
		select {
		case j := <-l.queues:
			g.forward(w, j.packet, j.access, true)
			return
		default:
		}
		select {
		case j := <-l.attachments:
			if g.biz != nil && r.Header.Get("X-Sharkode-Upload-Meter") != "1" {
				required, err := g.biz.needsUploadMeter(user)
				if err != nil || required {
					select {
					case j.result <- envelope{}:
					default:
					}
					w.WriteHeader(204)
					return
				}
			}
			g.forward(w, j.packet, j.access, true)
		case j := <-l.queues:
			g.forward(w, j.packet, j.access, true)
		case <-ctx.Done():
			w.WriteHeader(204)
		}
		return
	}
	var packet envelope
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 3_500_000)).Decode(&packet) != nil || !deviceOK.MatchString(packet.ID) || packet.Data == "" {
		w.WriteHeader(400)
		return
	}
	// Swift and Android may serialize the same UUID with different casing.
	// Normalize only the lookup key, preserving the wire packet and device scope.
	requestID := strings.ToLower(packet.ID)
	switch op {
	case "call":
		access, ok := g.checkRelay(w, user, r.Header.Get("X-Sharkode-Video") == "relay")
		if !ok {
			if r.Header.Get("X-Sharkode-Video") == "relay" {
				g.routes.live.client(user, id, r, false)
				g.routes.live.relayIssue(user, id, access.denied)
			}
			return
		}
		day := routeDay() + "/"
		interactive := r.Header.Get("X-Sharkode-Traffic") != "attachment"
		if g.isHostConfirmedOffline(key) {
			if interactive {
				g.addRoute(day+"pickupTimeout", 1)
				if r.Header.Get("X-Sharkode-Video") == "relay" {
					g.routes.live.relayIssue(user, id, "pickupTimeout")
				}
			}
			w.WriteHeader(504)
			return
		}
		j := &job{access, packet, make(chan envelope, 1), ctx}
		g.mu.Lock()
		if l.inflight[requestID] != nil {
			g.mu.Unlock()
			w.WriteHeader(409)
			return
		}
		l.inflight[requestID] = j
		g.mu.Unlock()
		defer func() { g.mu.Lock(); delete(l.inflight, requestID); g.mu.Unlock() }()
		queue := l.queues
		if r.Header.Get("X-Sharkode-Traffic") == "attachment" {
			queue = l.attachments
		}
		start := time.Now()
		select {
		case queue <- j:
		case <-ctx.Done():
			if interactive && errors.Is(ctx.Err(), context.DeadlineExceeded) {
				g.addRoute(day+"pickupTimeout", 1)
				if r.Header.Get("X-Sharkode-Video") == "relay" {
					g.routes.live.relayIssue(user, id, "pickupTimeout")
				}
			}
			w.WriteHeader(504)
			return
		}
		picked := time.Now()
		if interactive {
			g.addRoute(day+"picked", 1)
			g.addRoute(day+"pickupUs", int(picked.Sub(start).Microseconds()))
		}
		select {
		case reply := <-j.result:
			if reply.ID == "" {
				http.Error(w, "upload_host_update_required", 426)
				return
			}
			if interactive {
				g.addRoute(day+"replied", 1)
				g.addRoute(day+"replyUs", int(time.Since(picked).Microseconds()))
			}
			// Older still-image requests can share the encrypted control path.
			// Bound unclassified replies without inspecting plaintext.
			if directOnly(user) && len(reply.Data) > 16*1024 {
				http.Error(w, "direct_required", http.StatusForbidden)
				return
			}
			n := g.forward(g.replyWriter(w, r, j.access.tier), reply, j.access, false)
			if tag := r.Header.Get("X-Sharkode-Video"); tag != "" && n > 0 {
				g.routes.live.client(user, id, r, false)
				if tag == "relay" {
					// Old clients may also send preview setup here. Keep these
					// encrypted replies separate from confirmed video bytes.
					kind := r.Header.Get("X-Sharkode-Picture")
					if kind != "open" && kind != "still" {
						kind = "pull"
					}
					if kind != "open" {
						g.watchRelay(user, id, start, time.Now())
						g.tallyRelay(user, id, int64(n), false, time.Now())
					}
					g.routes.live.observeReply(user, id, tag, int64(n), kind, start)
				} else {
					if tag == "direct" {
						g.watchSample(user, id, true, true, time.Now())
					}
					g.routes.live.record(user, id, tag)
				}
			}
		case <-ctx.Done():
			if interactive && errors.Is(ctx.Err(), context.DeadlineExceeded) {
				g.addRoute(day+"replyTimeout", 1)
				if r.Header.Get("X-Sharkode-Video") == "relay" {
					g.routes.live.relayIssue(user, id, "replyTimeout")
				}
			}
			w.WriteHeader(504)
		}
	case "reply":
		g.mu.Lock()
		j := l.inflight[requestID]
		g.mu.Unlock()
		if j == nil {
			w.WriteHeader(410)
			return
		}
		select {
		case j.result <- packet:
			w.WriteHeader(204)
		default:
			w.WriteHeader(409)
		}
	default:
		w.WriteHeader(404)
	}
}
func (g *gateway) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/sponsors/report", g.sharedSponsor)
	mux.HandleFunc("GET /v1/sponsors", g.listSponsors)
	mux.HandleFunc("POST /v1/sponsors/event", g.sponsorEvent)
	mux.HandleFunc("GET /v1/sponsors/logo/{key}", g.sponsorLogo)
	mux.HandleFunc("POST /v1/email/availability", g.emailAvailability)
	mux.HandleFunc("POST /v1/email/{step}", g.emailAccount)
	mux.HandleFunc("POST /v1/newsletter/{op}", g.newsletter)
	mux.HandleFunc("GET /v1/newsletter/{op}", g.newsletterPage)
	mux.HandleFunc("POST /v1/login", g.login)
	mux.HandleFunc("POST /v1/register", g.signup)
	mux.HandleFunc("POST /v1/apple/{step}", g.appleLogin)
	mux.HandleFunc("POST /v1/enroll/start", g.begin)
	mux.HandleFunc("POST /v1/enroll/claim", g.complete)
	mux.HandleFunc("POST /v1/enroll/poll", g.complete)
	mux.HandleFunc("POST /v1/private-relay/enroll", g.enrollRelay)
	mux.HandleFunc("POST /v1/private-relay/{device}/{op}", g.privateRelay)
	mux.HandleFunc("POST /v1/devices/{device}/{op}", g.route)
	mux.HandleFunc("POST /v1/routes/{device}/{session}/{phase}", g.routeEvent)
	mux.HandleFunc("GET /v1/preview/{device}/{session}/{role}", g.livePreview)
	mux.HandleFunc("POST /v1/speech", g.speech)
	mux.HandleFunc("GET /v1/speech/live", g.liveSpeech)
	mux.HandleFunc("POST /v1/android/watch/{device}/{op}", g.androidWatch)
	mux.HandleFunc("POST /v1/watch/{device}/{task}/{op}", g.taskWatch)
	mux.HandleFunc("POST /v1/system-notices/subscription", g.noticeSubscription)
	mux.HandleFunc("POST /v1/watch/{device}/windows", g.watchedWindows)
	mux.HandleFunc("POST /v1/voice-usage", g.voiceUsage)
	mux.HandleFunc("POST /v1/feedback", g.feedback)
	mux.HandleFunc("POST /v1/feedback/history", g.feedback)
	mux.HandleFunc("POST /v1/support", g.submitSupport)
	mux.HandleFunc("POST /v1/account/delete", g.deleteAccount)
	mux.HandleFunc("POST /v1/alipay/notify", g.androidNotify)
	mux.HandleFunc("POST /v1/commerce/{op}", g.commerceAPI)
	mux.HandleFunc("POST /v1/store/notifications", g.storeNotification)
	mux.HandleFunc("POST /v1/store/sandbox-notifications", func(w http.ResponseWriter, r *http.Request) { handleStoreNotification(w, r, g.sandboxBiz, "Sandbox") })
	mux.HandleFunc("GET /v1/announcements/ios", g.phoneAnnouncement)
	mux.HandleFunc("GET /v1/updates/{platform}", g.updateNotice)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		g.serveMetered(mux, w, r)
	})
}
func run() error {
	if len(os.Args) == 2 && os.Args[1] == "pilot-speech" {
		return runPilotSpeech()
	}
	dir := os.Getenv("PULSE_STATE")
	if dir == "" {
		dir = "state"
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	if len(os.Args) == 3 && os.Args[1] == "add-user" {
		name := os.Args[2]
		if !nameOK.MatchString(name) {
			return errors.New("invalid username")
		}
		raw, err := bufio.NewReader(io.LimitReader(os.Stdin, 1024)).ReadString('\n')
		if err != nil && err != io.EOF {
			return err
		}
		password := strings.TrimRight(raw, "\r\n")
		if len(password) < 12 {
			return errors.New("password must have at least 12 bytes")
		}
		c := credential{Salt: random(16), RegisteredAt: time.Now().Unix()}
		c.Hash = derive(password, c.Salt)
		f, err := os.OpenFile(filepath.Join(dir, "user-"+name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		defer f.Close()
		return json.NewEncoder(f).Encode(c)
	}
	path := filepath.Join(dir, "session-key")
	signing, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		signing = random(32)
		f, e := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if e != nil {
			return e
		}
		_, err = f.Write(signing)
		f.Close()
	}
	if err != nil || len(signing) != 32 {
		return errors.New("invalid session key")
	}
	g := &gateway{dir: dir, signing: signing, lanes: map[string]*lane{}, attempts: map[string][]time.Time{}, polls: make(chan struct{}, 5000), requests: make(chan struct{}, 5000), auth: make(chan struct{}, 3)}
	g.media, err = newMediaBudget(os.Getenv("SHARKODE_RELAY_KBPS"))
	if err != nil {
		return err
	}
	biz, e := openBusiness(dir)
	if e != nil {
		return e
	}
	defer biz.db.Close()
	g.biz = biz
	if g.androidPay, e = loadMerchant(); e != nil {
		return e
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if g.androidPay != nil {
		go g.reconcileAndroid(ctx)
	}
	if g.now, e = configureNow(g.androidPay); e != nil {
		return e
	}
	if g.now != nil {
		go g.refreshNow(ctx)
	}
	go g.updateRates(ctx)
	if storeConfigured() {
		go biz.fillPurchaseDates(ctx, lookup)
	}
	if os.Getenv("SHARKODE_SANDBOX_BILLING") == "1" {
		sandboxDir := filepath.Join(dir, "apple-sandbox")
		if err := os.MkdirAll(sandboxDir, 0700); err != nil {
			return err
		}
		sb, err := openBusiness(sandboxDir)
		if err != nil {
			return err
		}
		g.sandboxBiz = sb
		defer sb.db.Close()
	}
	go func() {
		timer := time.NewTicker(time.Second)
		defer timer.Stop()
		lastClean := time.Time{}
		for now := range timer.C {
			if now.Sub(lastClean) >= time.Hour {
				if err := g.snapshotOverview(now); err != nil {
					log.Print("overview snapshot: ", err)
				}
				if err := g.retryAppleRevocations(); err != nil {
					log.Print("Apple revocation pending")
				}
				if err := g.resumeDeletions(); err != nil {
					log.Print("account deletion pending")
				}
				if err := g.expireMail(); err != nil {
					log.Print("mail cleanup: ", err)
				}
				lastClean = now
			}
			if err := g.dispatchLetter(); err != nil {
				log.Print("mail queue: ", err)
			}
		}
	}()
	go func() {
		for range time.Tick(time.Second) {
			if e := g.dispatchNotice(); e != nil {
				log.Print("system notice queue error")
			}
		}
	}()
	if err := g.startAdmin(); err != nil {
		return err
	}
	server := http.Server{Addr: "127.0.0.1:48700", Handler: g.handler(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 25 * time.Second, IdleTimeout: 40 * time.Second, MaxHeaderBytes: 16384}
	return server.ListenAndServe()
}
func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
