package peer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

const (
	tailnetDefaultHostname = "sharkode-android"
	tailnetRunningState    = "Running"
	tailnetPollInterval    = 400 * time.Millisecond
	tailnetPollTimeout     = 3 * time.Second
	tailnetLogoutTimeout   = 10 * time.Second
	tailnetPrefsTimeout    = 10 * time.Second
	tailnetPeersTimeout    = 6 * time.Second
	tailnetPrefsFile       = "sharkode-tailnet-prefs.json"
	tailnetRoutesRefresh   = 2 * time.Second
)

var (
	tailnetOps sync.Mutex // serializes StartAndroidTailnet / StopAndroidTailnet
)

func currentTailnet() tailnetOverlay {
	return currentOverlay()
}

func setCurrentTailnet(overlay tailnetOverlay) {
	setOverlay(overlay)
}

// tailnetStatus is the JSON exposed to the UI. It never contains the auth key.
type tailnetStatus struct {
	Enabled          bool     `json:"enabled"`
	State            string   `json:"state"`
	IP4              string   `json:"ip4,omitempty"`
	IP6              string   `json:"ip6,omitempty"`
	Hostname         string   `json:"hostname,omitempty"`
	DNSName          string   `json:"dnsName,omitempty"`
	Tailnet          string   `json:"tailnet,omitempty"`
	LoginURL         string   `json:"loginUrl,omitempty"`
	KeyExpiry        string   `json:"keyExpiry,omitempty"`
	Expired          bool     `json:"expired,omitempty"`
	MagicDNSEnabled  bool     `json:"magicDnsEnabled,omitempty"`
	MagicDNSSuffix   string   `json:"magicDnsSuffix,omitempty"`
	AcceptRoutes     bool     `json:"acceptRoutes,omitempty"`
	ExitNodeID       string   `json:"exitNodeId,omitempty"`
	ExitNodeName     string   `json:"exitNodeName,omitempty"`
	ExitNodeAllowLAN bool     `json:"exitNodeAllowLan,omitempty"`
	SubnetRoutes     []string `json:"subnetRoutes,omitempty"`
	Health           []string `json:"health,omitempty"`
	Error            string   `json:"error,omitempty"`
}

// tailnetPrefs are the routing preferences persisted by this app because
// tsnet rebuilds its ipn.Prefs on every Server.Start.
type tailnetPrefs struct {
	AcceptRoutes     bool   `json:"acceptRoutes,omitempty"`
	ExitNodeID       string `json:"exitNodeId,omitempty"`
	ExitNodeName     string `json:"exitNodeName,omitempty"`
	ExitNodeAllowLAN bool   `json:"exitNodeAllowLan,omitempty"`
}

func (p tailnetPrefs) isZero() bool {
	return !p.AcceptRoutes && p.ExitNodeID == "" && !p.ExitNodeAllowLAN
}

type tailnetPeerEntry struct {
	ID             string   `json:"id"`
	Name           string   `json:"name"`
	DNSName        string   `json:"dnsName,omitempty"`
	IPs            []string `json:"ips,omitempty"`
	OS             string   `json:"os,omitempty"`
	Online         bool     `json:"online"`
	Self           bool     `json:"self,omitempty"`
	ExitNodeOption bool     `json:"exitNodeOption,omitempty"`
	Routes         []string `json:"routes,omitempty"`
	Tags           []string `json:"tags,omitempty"`
}

type tailnetPeersResult struct {
	Enabled        bool               `json:"enabled"`
	MagicDNSSuffix string             `json:"magicDnsSuffix,omitempty"`
	ExitNodeID     string             `json:"exitNodeId,omitempty"`
	ExitNodeName   string             `json:"exitNodeName,omitempty"`
	Peers          []tailnetPeerEntry `json:"peers"`
}

type tailnetDNSResult struct {
	Name      string   `json:"name"`
	Addresses []string `json:"addresses"`
}

type tailnetNode struct {
	server     *tsnet.Server
	hostname   string
	controlURL string
	dir        string
	cancel     context.CancelFunc
	done       chan struct{}
	started    time.Time

	prefsApply sync.Mutex // serializes EditPrefs calls; acquired before mu
	mu         sync.RWMutex
	prefs      tailnetPrefs
	prefsErr   string
	lastTry    time.Time
	applied    bool
	lastRoute  time.Time
	routes     []netip.Prefix

	state           string
	ip4             netip.Addr
	ip6             netip.Addr
	dnsName         string
	nodeHost        string
	tailnet         string
	loginURL        string
	keyExpiry       string
	expired         bool
	magicDNSEnabled bool
	magicDNSSuffix  string
	health          []string
	errText         string
}

// StartAndroidTailnet joins the device to a tailnet with an embedded tsnet node.
// It returns as soon as the node has started; progress is reported by
// AndroidTailnetStatus. The auth key is only used for this start and is never stored.
func StartAndroidTailnet(dir, hostname, controlURL, authKey string) error {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return errors.New("tailnet: storage directory is required")
	}
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	if err := stopTailnetLocked(); err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	// Android has no usable user cache/temp directory by default, and
	// logpolicy.LogsDir panics when none of its fallbacks exist. Keep tsnet's
	// log state inside the app-private node directory.
	logsDir := filepath.Join(dir, "logs")
	if err := os.MkdirAll(logsDir, 0o700); err != nil {
		return err
	}
	if err := os.Setenv("TS_LOGS_DIR", logsDir); err != nil {
		return err
	}
	host := tailnetHostname(hostname)
	control := strings.TrimSpace(controlURL)
	server := &tsnet.Server{
		Dir:        dir,
		Hostname:   host,
		ControlURL: control,
		AuthKey:    strings.TrimSpace(authKey),
		UserLogf:   func(string, ...any) {},
		Logf:       func(string, ...any) {},
	}
	if err := server.Start(); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	node := &tailnetNode{
		server:     server,
		hostname:   host,
		controlURL: control,
		dir:        dir,
		prefs:      loadTailnetPrefs(dir),
		cancel:     cancel,
		done:       make(chan struct{}),
		started:    time.Now(),
		state:      "Starting",
	}
	setCurrentTailnet(node)
	go node.poll(ctx)
	return nil
}

// StopAndroidTailnet disconnects the embedded node and releases its sockets.
func StopAndroidTailnet() error {
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	return stopTailnetLocked()
}

// LogoutAndroidTailnet logs the node out on the control server before stopping it.
// Callers that want a clean re-login should also remove the state directory.
func LogoutAndroidTailnet() error {
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return nil
	}
	var logoutErr error
	client, err := node.server.LocalClient()
	if err != nil {
		logoutErr = err
	} else {
		ctx, cancel := context.WithTimeout(context.Background(), tailnetLogoutTimeout)
		logoutErr = client.Logout(ctx)
		cancel()
	}
	if stopErr := stopTailnetLocked(); logoutErr == nil {
		logoutErr = stopErr
	}
	return logoutErr
}

func stopTailnetLocked() error {
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return nil
	}
	setCurrentTailnet(nil)
	node.cancel()
	err := node.server.Close()
	<-node.done
	return err
}

// AndroidTailnetStatus reports the embedded node state as JSON for the UI.
func AndroidTailnetStatus() string {
	status := tailnetStatus{State: "Off"}
	if node, ok := currentTailnet().(*tailnetNode); ok && node != nil {
		status.Enabled = true
		node.mu.RLock()
		status.State = node.state
		if node.ip4.IsValid() {
			status.IP4 = node.ip4.String()
		}
		if node.ip6.IsValid() {
			status.IP6 = node.ip6.String()
		}
		status.DNSName = node.dnsName
		status.Tailnet = node.tailnet
		status.LoginURL = node.loginURL
		status.KeyExpiry = node.keyExpiry
		status.Expired = node.expired
		status.MagicDNSEnabled = node.magicDNSEnabled
		status.MagicDNSSuffix = node.magicDNSSuffix
		prefs := node.prefs
		status.AcceptRoutes = prefs.AcceptRoutes
		status.ExitNodeID = prefs.ExitNodeID
		status.ExitNodeName = prefs.ExitNodeName
		status.ExitNodeAllowLAN = prefs.ExitNodeID != "" && prefs.ExitNodeAllowLAN
		if len(node.routes) > 0 {
			status.SubnetRoutes = make([]string, 0, len(node.routes))
			for _, prefix := range node.routes {
				status.SubnetRoutes = append(status.SubnetRoutes, prefix.String())
			}
		}
		status.Health = append([]string(nil), node.health...)
		status.Error = node.errText
		if status.Error == "" {
			status.Error = node.prefsErr
		}
		host := node.nodeHost
		if host == "" {
			host = node.hostname
		}
		status.Hostname = host
		node.mu.RUnlock()
		if status.State == "" {
			status.State = "Starting"
		}
	}
	data, _ := json.Marshal(status)
	return string(data)
}

func (n *tailnetNode) poll(ctx context.Context) {
	defer close(n.done)
	client, err := n.server.LocalClient()
	if err != nil {
		n.fail(ctx, err)
		return
	}
	n.applySavedPrefs(ctx, client, true)
	ticker := time.NewTicker(tailnetPollInterval)
	defer ticker.Stop()
	for {
		n.refresh(ctx, client)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (n *tailnetNode) applySavedPrefs(ctx context.Context, client *local.Client, immediate bool) {
	n.prefsApply.Lock()
	defer n.prefsApply.Unlock()
	n.mu.RLock()
	prefs := n.prefs
	applied := n.applied
	lastTry := n.lastTry
	n.mu.RUnlock()
	if applied || prefs.isZero() {
		return
	}
	if !immediate && time.Since(lastTry) < 3*time.Second {
		return
	}
	applyCtx, cancel := context.WithTimeout(ctx, tailnetPrefsTimeout)
	err := applyTailnetPrefs(applyCtx, client, prefs)
	cancel()
	n.mu.Lock()
	n.lastTry = time.Now()
	if err != nil {
		if ctx.Err() == nil {
			n.prefsErr = "应用路由设置失败：" + err.Error()
		}
	} else {
		n.applied = true
		n.prefsErr = ""
	}
	n.mu.Unlock()
}

func (n *tailnetNode) refresh(ctx context.Context, client *local.Client) {
	probe, cancel := context.WithTimeout(ctx, tailnetPollTimeout)
	defer cancel()
	n.applySavedPrefs(ctx, client, false)
	if n.routesDue() {
		status, err := client.Status(probe)
		if err == nil {
			n.observePeers(status)
			n.apply(status)
			return
		}
	}
	status, err := client.StatusWithoutPeers(probe)
	if err != nil {
		n.fail(ctx, err)
		return
	}
	n.apply(status)
}

func (n *tailnetNode) routesDue() bool {
	n.mu.RLock()
	defer n.mu.RUnlock()
	return n.prefs.AcceptRoutes && time.Since(n.lastRoute) >= tailnetRoutesRefresh
}

func (n *tailnetNode) fail(ctx context.Context, err error) {
	if ctx.Err() != nil || err == nil {
		return
	}
	n.mu.Lock()
	n.errText = err.Error()
	n.mu.Unlock()
}

func (n *tailnetNode) apply(status *ipnstate.Status) {
	if status == nil {
		return
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.state = status.BackendState
	n.loginURL = status.AuthURL
	n.ip4, n.ip6 = netip.Addr{}, netip.Addr{}
	n.dnsName = ""
	n.nodeHost = ""
	n.tailnet = ""
	n.keyExpiry = ""
	n.expired = false
	n.magicDNSEnabled = false
	n.magicDNSSuffix = ""
	for _, ip := range status.TailscaleIPs {
		ip = ip.Unmap()
		if ip.Is4() && !n.ip4.IsValid() {
			n.ip4 = ip
		}
		if ip.Is6() && !n.ip6.IsValid() {
			n.ip6 = ip
		}
	}
	if status.Self != nil {
		n.dnsName = strings.TrimSuffix(status.Self.DNSName, ".")
		n.nodeHost = status.Self.HostName
		n.expired = status.Self.Expired
		if status.Self.KeyExpiry != nil {
			n.keyExpiry = status.Self.KeyExpiry.UTC().Format(time.RFC3339)
		}
	}
	if status.CurrentTailnet != nil {
		n.tailnet = status.CurrentTailnet.Name
		n.magicDNSEnabled = status.CurrentTailnet.MagicDNSEnabled
		n.magicDNSSuffix = strings.TrimSuffix(status.CurrentTailnet.MagicDNSSuffix, ".")
	} else {
		n.magicDNSSuffix = strings.TrimSuffix(status.MagicDNSSuffix, ".")
	}
	n.health = append(n.health[:0], status.Health...)
	n.errText = ""
}

func (n *tailnetNode) addresses() []netip.Addr {
	n.mu.RLock()
	defer n.mu.RUnlock()
	if n.state != tailnetRunningState {
		return nil
	}
	var out []netip.Addr
	if n.ip4.IsValid() {
		out = append(out, n.ip4)
	}
	if n.ip6.IsValid() {
		out = append(out, n.ip6)
	}
	return out
}

func loadTailnetPrefs(dir string) tailnetPrefs {
	data, err := os.ReadFile(filepath.Join(dir, tailnetPrefsFile))
	if err != nil {
		return tailnetPrefs{}
	}
	var prefs tailnetPrefs
	if json.Unmarshal(data, &prefs) != nil {
		return tailnetPrefs{}
	}
	prefs.ExitNodeID = strings.TrimSpace(prefs.ExitNodeID)
	prefs.ExitNodeName = strings.TrimSpace(prefs.ExitNodeName)
	if prefs.ExitNodeID == "" {
		prefs.ExitNodeName = ""
		prefs.ExitNodeAllowLAN = false
	}
	return prefs
}

func saveTailnetPrefs(dir string, prefs tailnetPrefs) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.Marshal(prefs)
	if err != nil {
		return err
	}
	tmp := filepath.Join(dir, tailnetPrefsFile+".tmp")
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, tailnetPrefsFile))
}

// prefsMask builds the LocalAPI prefs patch for the persisted routing options.
// tsnet resets ipn.Prefs on Start, so these are re-applied after every Start.
func prefsMask(prefs tailnetPrefs) *ipn.MaskedPrefs {
	mp := &ipn.MaskedPrefs{
		RouteAllSet:               true,
		ExitNodeIDSet:             true,
		ExitNodeIPSet:             true,
		AutoExitNodeSet:           true,
		ExitNodeAllowLANAccessSet: true,
	}
	mp.RouteAll = prefs.AcceptRoutes
	mp.ExitNodeID = tailcfg.StableNodeID(prefs.ExitNodeID)
	mp.ExitNodeIP = netip.Addr{}
	mp.AutoExitNode = ""
	mp.ExitNodeAllowLANAccess = prefs.ExitNodeID != "" && prefs.ExitNodeAllowLAN
	return mp
}

func applyTailnetPrefs(ctx context.Context, client *local.Client, prefs tailnetPrefs) error {
	_, err := client.EditPrefs(ctx, prefsMask(prefs))
	return err
}

func commitTailnetPrefs(node *tailnetNode, next tailnetPrefs) error {
	node.prefsApply.Lock()
	client, err := node.server.LocalClient()
	if err != nil {
		node.prefsApply.Unlock()
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), tailnetPrefsTimeout)
	err = applyTailnetPrefs(ctx, client, next)
	cancel()
	if err != nil {
		node.prefsApply.Unlock()
		return err
	}
	if err := saveTailnetPrefs(node.dir, next); err != nil {
		node.prefsApply.Unlock()
		return err
	}
	node.mu.Lock()
	node.prefs = next
	node.prefsErr = ""
	node.applied = true
	if !next.AcceptRoutes {
		node.routes = nil
		node.lastRoute = time.Time{}
	}
	node.mu.Unlock()
	node.prefsApply.Unlock()
	if next.AcceptRoutes {
		probe, cancel := context.WithTimeout(context.Background(), tailnetPollTimeout)
		if status, err := client.Status(probe); err == nil {
			node.observePeers(status)
		}
		cancel()
	}
	return nil
}

// SetTailnetAcceptRoutes toggles accepting subnet routes advertised by peers.
func SetTailnetAcceptRoutes(enabled bool) error {
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return errTailnetUnavailable
	}
	node.mu.RLock()
	next := node.prefs
	node.mu.RUnlock()
	if next.AcceptRoutes == enabled {
		return nil
	}
	next.AcceptRoutes = enabled
	return commitTailnetPrefs(node, next)
}

// SetTailnetExitNode selects an approved exit node by stable node ID, or
// clears the selection when id is empty.
func SetTailnetExitNode(id string) error {
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return errTailnetUnavailable
	}
	id = strings.TrimSpace(id)
	node.mu.RLock()
	next := node.prefs
	node.mu.RUnlock()
	if next.ExitNodeID == id {
		return nil
	}
	name := ""
	if id != "" {
		client, err := node.server.LocalClient()
		if err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), tailnetPeersTimeout)
		status, err := client.Status(ctx)
		cancel()
		if err != nil {
			return err
		}
		for _, p := range status.Peer {
			if p != nil && string(p.ID) == id {
				if !p.ExitNodeOption {
					return errors.New("所选设备未被批准为 Exit Node")
				}
				name = peerDisplayName(p)
				break
			}
		}
		if name == "" {
			return errors.New("未在 tailnet 中找到所选 Exit Node")
		}
	}
	next.ExitNodeID = id
	next.ExitNodeName = name
	if id == "" {
		next.ExitNodeAllowLAN = false
	}
	if err := commitTailnetPrefs(node, next); err != nil {
		return err
	}
	node.mu.Lock()
	node.prefs.ExitNodeName = name
	node.mu.Unlock()
	return nil
}

// SetTailnetExitNodeAllowLan controls whether local LAN subnets stay reachable
// while an exit node is selected.
func SetTailnetExitNodeAllowLan(enabled bool) error {
	tailnetOps.Lock()
	defer tailnetOps.Unlock()
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return errTailnetUnavailable
	}
	node.mu.RLock()
	next := node.prefs
	node.mu.RUnlock()
	if next.ExitNodeID == "" && enabled {
		return errors.New("请先选择 Exit Node")
	}
	if next.ExitNodeAllowLAN == enabled {
		return nil
	}
	next.ExitNodeAllowLAN = enabled
	return commitTailnetPrefs(node, next)
}

// allowsDestination reports whether an embedded socket may send to dst:
// tailnet addresses, accepted subnet routes, or anything when an exit node is
// selected. Everything else stays blocked.
func (n *tailnetNode) allowsDestination(ip netip.Addr) bool {
	if !ip.IsValid() {
		return false
	}
	ip = ip.Unmap()
	if overlayAddress(ip) {
		return true
	}
	if n == nil {
		return false
	}
	n.mu.RLock()
	defer n.mu.RUnlock()
	if n.state != tailnetRunningState {
		return false
	}
	if n.prefs.ExitNodeID != "" {
		return true
	}
	if n.prefs.AcceptRoutes {
		for _, prefix := range n.routes {
			if prefix.Contains(ip) {
				return true
			}
		}
	}
	return false
}

func routableSubnetPrefix(prefix netip.Prefix) (netip.Prefix, bool) {
	prefix = prefix.Masked()
	if !prefix.IsValid() || prefix.Bits() == 0 || prefix.Overlaps(shared4) || prefix.Overlaps(tail6) {
		return netip.Prefix{}, false
	}
	return prefix, true
}

func collectPeerRoutes(p *ipnstate.PeerStatus, seen map[netip.Prefix]bool, out *[]netip.Prefix) {
	add := func(sl interface {
		Len() int
		At(int) netip.Prefix
	}) {
		for i := 0; i < sl.Len(); i++ {
			if prefix, ok := routableSubnetPrefix(sl.At(i)); ok && !seen[prefix] {
				seen[prefix] = true
				*out = append(*out, prefix)
			}
		}
	}
	if p.AllowedIPs != nil {
		add(p.AllowedIPs)
	}
	if p.PrimaryRoutes != nil {
		add(p.PrimaryRoutes)
	}
}

func (n *tailnetNode) observePeers(status *ipnstate.Status) {
	if status == nil {
		return
	}
	n.mu.RLock()
	prefs := n.prefs
	n.mu.RUnlock()
	var routes []netip.Prefix
	seen := map[netip.Prefix]bool{}
	exitName := ""
	for _, p := range status.Peer {
		if p == nil {
			continue
		}
		if prefs.ExitNodeID != "" && string(p.ID) == prefs.ExitNodeID {
			exitName = peerDisplayName(p)
		}
		if prefs.AcceptRoutes {
			collectPeerRoutes(p, seen, &routes)
		}
	}
	sort.Slice(routes, func(i, j int) bool { return routes[i].String() < routes[j].String() })
	n.mu.Lock()
	n.lastRoute = time.Now()
	if prefs.AcceptRoutes {
		n.routes = routes
	} else {
		n.routes = nil
	}
	if prefs.ExitNodeID != "" && exitName != "" {
		n.prefs.ExitNodeName = exitName
	}
	n.mu.Unlock()
}

func peerDisplayName(p *ipnstate.PeerStatus) string {
	if p == nil {
		return ""
	}
	if name := strings.TrimSpace(p.HostName); name != "" {
		return name
	}
	if dns := strings.TrimSuffix(strings.TrimSpace(p.DNSName), "."); dns != "" {
		return strings.SplitN(dns, ".", 2)[0]
	}
	return string(p.ID)
}

func peerRouteStrings(p *ipnstate.PeerStatus) []string {
	if p == nil {
		return nil
	}
	var prefixes []netip.Prefix
	collectPeerRoutes(p, map[netip.Prefix]bool{}, &prefixes)
	sort.Slice(prefixes, func(i, j int) bool { return prefixes[i].String() < prefixes[j].String() })
	if len(prefixes) == 0 {
		return nil
	}
	out := make([]string, len(prefixes))
	for i, prefix := range prefixes {
		out[i] = prefix.String()
	}
	return out
}

func buildTailnetPeers(status *ipnstate.Status, prefs tailnetPrefs) tailnetPeersResult {
	res := tailnetPeersResult{
		Enabled:      true,
		ExitNodeID:   prefs.ExitNodeID,
		ExitNodeName: prefs.ExitNodeName,
		Peers:        []tailnetPeerEntry{},
	}
	if status == nil {
		return res
	}
	if status.CurrentTailnet != nil {
		res.MagicDNSSuffix = strings.TrimSuffix(status.CurrentTailnet.MagicDNSSuffix, ".")
	}
	if res.MagicDNSSuffix == "" {
		res.MagicDNSSuffix = strings.TrimSuffix(status.MagicDNSSuffix, ".")
	}
	entry := func(p *ipnstate.PeerStatus, self bool) tailnetPeerEntry {
		e := tailnetPeerEntry{
			ID:             string(p.ID),
			Name:           p.HostName,
			DNSName:        strings.TrimSuffix(p.DNSName, "."),
			OS:             p.OS,
			Online:         p.Online || self,
			Self:           self,
			ExitNodeOption: p.ExitNodeOption,
			Routes:         peerRouteStrings(p),
		}
		for _, ip := range p.TailscaleIPs {
			if ip.IsValid() {
				e.IPs = append(e.IPs, ip.Unmap().String())
			}
		}
		if self && len(e.IPs) == 0 {
			for _, ip := range status.TailscaleIPs {
				if ip.IsValid() {
					e.IPs = append(e.IPs, ip.Unmap().String())
				}
			}
		}
		if p.Tags != nil {
			for i := 0; i < p.Tags.Len(); i++ {
				e.Tags = append(e.Tags, p.Tags.At(i))
			}
		}
		if e.Name == "" {
			if e.DNSName != "" {
				e.Name = strings.SplitN(e.DNSName, ".", 2)[0]
			} else if self {
				e.Name = "本机"
			} else {
				e.Name = e.ID
			}
		}
		if self && e.OS == "" {
			e.OS = runtime.GOOS
		}
		if self && e.ID == "" {
			e.ID = "self"
		}
		return e
	}
	if status.Self != nil {
		res.Peers = append(res.Peers, entry(status.Self, true))
	}
	for _, p := range status.Peer {
		if p != nil {
			res.Peers = append(res.Peers, entry(p, false))
		}
	}
	sort.SliceStable(res.Peers, func(i, j int) bool {
		a, b := res.Peers[i], res.Peers[j]
		if a.Self != b.Self {
			return a.Self
		}
		if a.Online != b.Online {
			return a.Online
		}
		an, bn := strings.ToLower(a.Name), strings.ToLower(b.Name)
		if an != bn {
			return an < bn
		}
		return a.ID < b.ID
	})
	return res
}

// TailnetPeers returns the device list and learned subnet routes as JSON.
func TailnetPeers() (string, error) {
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		data, _ := json.Marshal(tailnetPeersResult{Peers: []tailnetPeerEntry{}})
		return string(data), nil
	}
	client, err := node.server.LocalClient()
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(context.Background(), tailnetPeersTimeout)
	defer cancel()
	status, err := client.Status(ctx)
	if err != nil {
		return "", err
	}
	node.mu.RLock()
	prefs := node.prefs
	node.mu.RUnlock()
	node.observePeers(status)
	data, err := json.Marshal(buildTailnetPeers(status, prefs))
	if err != nil {
		return "", err
	}
	return string(data), nil
}

var (
	errDNSNameNotFound = errors.New("未找到该设备的 MagicDNS 记录")
	errDNSQueryFailed  = errors.New("DNS 查询失败，请稍后重试")
)

func parseDNSAddresses(raw []byte) ([]string, error) {
	var p dnsmessage.Parser
	header, err := p.Start(raw)
	if err != nil {
		return nil, err
	}
	switch header.RCode {
	case dnsmessage.RCodeSuccess:
	case dnsmessage.RCodeNameError:
		return nil, errDNSNameNotFound
	default:
		return nil, errDNSQueryFailed
	}
	_ = p.SkipAllQuestions()
	var out []string
	for {
		answer, err := p.AnswerHeader()
		if errors.Is(err, dnsmessage.ErrSectionDone) {
			break
		}
		if err != nil {
			return nil, err
		}
		switch answer.Type {
		case dnsmessage.TypeA:
			body, err := p.AResource()
			if err != nil {
				return nil, err
			}
			out = append(out, net.IP(body.A[:]).String())
		case dnsmessage.TypeAAAA:
			body, err := p.AAAAResource()
			if err != nil {
				return nil, err
			}
			out = append(out, net.IP(body.AAAA[:]).String())
		default:
			if err := p.SkipAnswer(); err != nil {
				return nil, err
			}
		}
	}
	return out, nil
}

// ResolveTailnetName resolves a MagicDNS short name or FQDN through the
// embedded node's local DNS resolver. It returns JSON with the addresses.
func ResolveTailnetName(raw string) (string, error) {
	node, _ := currentTailnet().(*tailnetNode)
	if node == nil {
		return "", errTailnetUnavailable
	}
	name := strings.TrimSuffix(strings.TrimSpace(raw), ".")
	if name == "" {
		return "", errors.New("请输入 MagicDNS 名称")
	}
	if len(name) > 253 || strings.ContainsAny(name, " \t\r\n/\\") {
		return "", errors.New("MagicDNS 名称无效")
	}
	client, err := node.server.LocalClient()
	if err != nil {
		return "", err
	}
	node.mu.RLock()
	suffix := node.magicDNSSuffix
	node.mu.RUnlock()
	candidates := []string{name + "."}
	if !strings.Contains(name, ".") && suffix != "" {
		candidates = append(candidates, name+"."+suffix+".")
	}
	var addresses []string
	seen := map[string]bool{}
	var lastErr error
	for _, candidate := range candidates {
		for _, queryType := range []string{"A", "AAAA"} {
			ctx, cancel := context.WithTimeout(context.Background(), tailnetPollTimeout)
			rawResp, _, err := client.QueryDNS(ctx, candidate, queryType)
			cancel()
			if err != nil {
				lastErr = err
				continue
			}
			ips, err := parseDNSAddresses(rawResp)
			if err != nil {
				if !errors.Is(err, errDNSNameNotFound) {
					lastErr = err
				}
				continue
			}
			for _, ip := range ips {
				if !seen[ip] {
					seen[ip] = true
					addresses = append(addresses, ip)
				}
			}
		}
		if len(addresses) > 0 {
			break
		}
	}
	if len(addresses) == 0 {
		if lastErr != nil {
			message := lastErr.Error()
			if errors.Is(lastErr, context.DeadlineExceeded) || strings.Contains(message, "context deadline exceeded") {
				return "", errors.New("解析超时，请检查网络后重试")
			}
			if errors.Is(lastErr, errDNSQueryFailed) || strings.Contains(message, "local-tailscaled.sock") {
				return "", errDNSQueryFailed
			}
			return "", fmt.Errorf("解析失败：%v", lastErr)
		}
		return "", errDNSNameNotFound
	}
	data, _ := json.Marshal(tailnetDNSResult{Name: name, Addresses: addresses})
	return string(data), nil
}

// tailnetHostname normalizes a device name to a DNS label tsnet can register.
func tailnetHostname(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var name strings.Builder
	dash := false
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			name.WriteRune(r)
			dash = false
		} else if !dash && name.Len() > 0 {
			name.WriteByte('-')
			dash = true
		}
	}
	host := strings.Trim(name.String(), "-")
	if len(host) > 63 {
		host = strings.TrimRight(host[:63], "-")
	}
	if host == "" {
		return tailnetDefaultHostname
	}
	return host
}
