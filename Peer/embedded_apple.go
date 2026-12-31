//go:build ios || shark_tailnet

package peer

import (
	"context"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"time"

	"tailscale.com/envknob"
	"tailscale.com/tsnet"
)

func init() { embedded.start = startAppleNode }

func startAppleNode(dir string) (*embeddedNode, error) {
	if !filepath.IsAbs(dir) {
		return nil, os.ErrInvalid
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	envknob.SetNoLogsNoSupport()
	silent := func(string, ...any) {}
	s := &tsnet.Server{Dir: dir, Hostname: "sharkode-ios", UserLogf: silent, Logf: silent}
	if err := s.Start(); err != nil {
		return nil, err
	}
	c, err := s.LocalClient()
	if err != nil {
		s.Close()
		return nil, err
	}
	n := &embeddedNode{server: s}
	n.status = func() (string, []netip.Addr) {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		st, err := c.StatusWithoutPeers(ctx)
		if err != nil {
			return `{"state":"Error"}`, nil
		}
		var ips []netip.Addr
		if st.BackendState == "Running" {
			for _, ip := range st.TailscaleIPs {
				if overlayAddress(ip) {
					ips = append(ips, ip.Unmap())
				}
			}
		}
		login := ""
		if st.BackendState == "NeedsLogin" {
			login = st.AuthURL
		}
		data, _ := json.Marshal(map[string]any{"state": st.BackendState, "login": login, "addresses": ips})
		return string(data), ips
	}
	n.stop = func(logout bool) error {
		defer s.Close()
		if !logout {
			return nil
		}
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		return c.Logout(ctx)
	}
	return n, nil
}
