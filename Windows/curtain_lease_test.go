package main

import (
	"encoding/json"
	"testing"
	"testing/synctest"
	"time"
)

func TestPrivacySurvivesPhoneDisconnect(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := newHost(&testDesktop{})
		lease, stop := uuid(), make(chan struct{})
		h.privacy.allowed = true
		h.privacy.stop = stop
		h.privacy.lease = lease
		send := func(id, mode string) bool {
			raw, _ := json.Marshal(object{"_0": h.instance, "_1": id, "_2": mode})
			return h.handle(map[string]json.RawMessage{"privacyScreen": raw})["state"] != nil
		}
		if !send(lease, "renew") {
			t.Fatal("old phone heartbeat")
		}
		time.Sleep(24 * time.Hour)
		synctest.Wait()
		if send(lease, "release") || send(lease, "lease:1:300") {
			t.Fatal("obsolete automatic release accepted")
		}
		state := h.handle(map[string]json.RawMessage{"status": json.RawMessage("{}")})["state"].(object)["_0"].(object)
		if state["privacyManualOff"] != true || state["privacyActive"] != true {
			t.Fatal("curtain lost on disconnect")
		}
		select {
		case <-stop:
			t.Fatal("native screen closed")
		default:
		}
		if !send(uuid(), "off") || h.privacySettings().Active || send(lease, "renew") {
			t.Fatal("remote off after reconnect")
		}
		select {
		case <-stop:
		default:
			t.Fatal("screen not closed")
		}
	})
}
