package peer

import (
	"fmt"
	"github.com/pion/transport/v5/stdnet"
	"github.com/pion/turn/v5"
	w "github.com/pion/webrtc/v4"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

func TestPrivateRelayTunnel(t *testing.T) {
	for _, proto := range []string{"udp", "tcp"} {
		t.Run(proto, func(t *testing.T) { runRelay(t, proto) })
	}
}
func runRelay(t *testing.T, proto string) {
	ip := net.ParseIP("127.0.0.1")
	udp, e := net.ListenPacket("udp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	tcp, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	addr := udp.LocalAddr().String()
	if proto == "tcp" {
		addr = tcp.Addr().String()
	}
	server, e := turn.NewServer(turn.ServerConfig{Realm: "test", AuthHandler: func(r *turn.RequestAttributes) (string, []byte, bool) {
		return r.Username, turn.GenerateAuthKey(r.Username, "test", "temp-secret"), r.Username == "viewer"
	}, ListenerConfigs: []turn.ListenerConfig{{Listener: tcp, RelayAddressGenerator: &turn.RelayAddressGeneratorStatic{RelayAddress: ip, Address: "127.0.0.1"}}}, PacketConnConfigs: []turn.PacketConnConfig{{PacketConn: udp, RelayAddressGenerator: &turn.RelayAddressGeneratorStatic{RelayAddress: ip, Address: "127.0.0.1"}}}})
	if e != nil {
		t.Fatal(e)
	}
	defer server.Close()
	opt := &relayOption{"abcdefghijklmnopqrstuv", w.ICEServer{URLs: []string{"turn:" + addr + "?transport=" + proto}, Username: "viewer", Credential: "temp-secret"}, true}
	relayRoundTrip(t, opt, opt, false)
	relayRoundTrip(t, opt, opt, true)
}
func TestPrivateCoturn(t *testing.T) {
	if os.Getenv("SHARKODE_TEST_TURN_USER") == "" {
		t.Skip("requires isolated coturn")
	}
	makeSide := func(suffix string) *relayOption {
		return &relayOption{"abcdefghijklmnopqrstuv", w.ICEServer{URLs: []string{"turn:192.0.2.2:3478?transport=udp", "turn:192.0.2.2:3478?transport=tcp"}, Username: os.Getenv("SHARKODE_TEST_TURN_USER" + suffix), Credential: os.Getenv("SHARKODE_TEST_TURN_PASS" + suffix)}, true}
	}
	relayRoundTrip(t, makeSide(""), makeSide("_HOST"), true)
}
func relayRoundTrip(t *testing.T, opt, host *relayOption, trickle bool) {
	t.Helper()
	base, _ := stdnet.NewNet()
	a, e := configuredLink("", "", "auto", false, base, noTCP, false, opt)
	if e != nil {
		t.Fatal(e)
	}
	defer a.Close()
	if trickle {
		a.EnableTrickle()
	}
	offer, e := a.Offer()
	if e != nil {
		t.Fatal(e)
	}
	if RelayNodeID(offer) != opt.id || strings.Contains(offer, "temp-secret") || strings.Contains(offer, "typ host") || (!trickle && !strings.Contains(offer, "typ relay")) {
		t.Fatal("invalid relay-only offer")
	}
	b, e := answerLinkOnNetwork("", offer, base, host)
	if e != nil {
		t.Fatal(e)
	}
	defer b.Close()
	answer, e := b.Answer(offer)
	if e != nil {
		t.Fatal(e)
	}
	if e = a.Accept(answer); e != nil {
		t.Fatal(e)
	}
	if trickle {
		for i := 0; i < 40 && !a.Ready(30); i++ {
			if batch := a.CandidateBatch(); batch != "" {
				if e = b.ApplyBatch(batch); e != nil {
					t.Fatal(e)
				}
			}
			if batch := b.CandidateBatch(); batch != "" {
				if e = a.ApplyBatch(batch); e != nil {
					t.Fatal(e)
				}
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	if !a.Ready(5000) || !b.Ready(2000) || !a.UsingPrivateRelay() || !b.UsingPrivateRelay() {
		t.Fatal("not relayed", a.Route(), b.Route(), a.ConnectionProgress(), b.ConnectionProgress())
	}
	if e = a.Send([]byte("private test")); e != nil {
		t.Fatal(e)
	}
	data, e := b.Read(2000)
	if e != nil || string(data) != "private test" {
		t.Fatal(e)
	}
}

func TestRelayModes(t *testing.T) {
	for _, item := range []struct {
		mode        string
		retry, only bool
	}{{"only", false, true}, {"only", true, true}, {"first", false, true}, {"first", true, false}, {"auto", true, false}} {
		raw := fmt.Sprintf(`{"node":{"id":"abcdefghijklmnopqrstuv","address":"8.8.8.8","port":3478,"tls":5349},"username":"test","credential":"test","mode":"%s"}`, item.mode)
		opt, err := parseRelay(raw, item.retry)
		if err != nil || opt.only != item.only || len(opt.server.URLs) != 3 {
			t.Fatal(item, err)
		}
		if _, err = parseRelay(strings.Replace(raw, "8.8.8.8", "127.0.0.1", 1), item.retry); err == nil {
			t.Fatal("loopback accepted")
		}
	}
}
