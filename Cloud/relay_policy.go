package main

import (
	bolt "go.etcd.io/bbolt"
	"net/http"
)

type relayAccess struct {
	privateRoute string
	tier         string
	denied       string
}

func (g *gateway) relayAccess(user string) (a relayAccess, err error) {
	a.tier = "free"
	if g.biz == nil {
		return
	}
	err = g.biz.db.View(func(t *bolt.Tx) error {
		p, e := settings(t)
		if e != nil {
			return e
		}
		c, e := person(t, user)
		if e != nil {
			return e
		}
		if _, until := effective(c, p); until > 0 && !c.Disabled {
			a.tier = "pro"
		}
		var nodes privateSettings
		if e := load(t, "settings", "private-turn/"+user, &nodes); e != nil {
			return e
		}
		if nodes.Selected != "" {
			a.privateRoute = nodes.Mode
			if nodes.Official && nodes.Mode != "only" {
				a.privateRoute += "+official"
			} else {
				a.denied = "relay_disabled"
			}
		}
		switch p.RelayMode {
		case "off":
			a.denied = "relay_disabled"
		case "pro":
			if a.tier != "pro" {
				a.denied = "relay_pro_required"
			}
		}
		return nil
	})
	return
}

func (g *gateway) checkRelay(w http.ResponseWriter, user string, picture bool) (relayAccess, bool) {
	a, err := g.relayAccess(user)
	if err != nil {
		w.WriteHeader(503)
		return a, false
	}
	if rmode := a.privateRoute; rmode != "" {
		w.Header().Set("X-Sharkode-Private", rmode)
	} else {
		w.Header().Set("X-Sharkode-Private", "off")
	}
	if picture && a.denied != "" {
		http.Error(w, a.denied, http.StatusPaymentRequired)
		return a, false
	}
	return a, true
}

func (g *gateway) recordTraffic(kind, tier string, n int) {
	day := routeDay() + "/"
	g.addRoute(day+kind, n)
	g.addRoute(day+"tier-"+tier, n)
}
