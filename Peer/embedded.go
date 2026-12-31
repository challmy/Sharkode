package peer

import (
	"errors"
	"github.com/pion/transport/v5"
	"net"
	"net/netip"
	"sync"
)

type tailnetOverlay interface {
	addresses() []netip.Addr
	listenUDP(string, *net.UDPAddr) (transport.UDPConn, error)
}

// The exported binding surface must be identical on all gomobile targets.
// Only the iOS slice imports tsnet. Snapshot the node per offer.
type embeddedNode struct {
	sync.RWMutex
	ips    []netip.Addr
	server interface {
		ListenPacket(string, string) (net.PacketConn, error)
	}
	status func() (string, []netip.Addr)
	stop   func(bool) error
}

func (n *embeddedNode) addresses() []netip.Addr {
	n.RLock()
	defer n.RUnlock()
	return append([]netip.Addr(nil), n.ips...)
}

var embedded struct {
	sync.Mutex
	node  *embeddedNode
	start func(string) (*embeddedNode, error)
}
var activeOverlay struct {
	sync.RWMutex
	node tailnetOverlay
}

func setOverlay(n tailnetOverlay) {
	activeOverlay.Lock()
	activeOverlay.node = n
	activeOverlay.Unlock()
}
func currentOverlay() tailnetOverlay {
	activeOverlay.RLock()
	defer activeOverlay.RUnlock()
	return activeOverlay.node
}

// StartTailnet starts a browser-authorized app node without installing a VPN.
func StartTailnet(dir string) error {
	embedded.Lock()
	defer embedded.Unlock()
	if embedded.start == nil || dir == "" {
		return errors.New("tailnet unavailable")
	}
	if embedded.node != nil {
		return nil
	}
	n, err := embedded.start(dir)
	if err != nil {
		return err
	}
	embedded.node = n
	return nil
}

// TailnetStatus is called off the main thread. Never log the login URL.
func TailnetStatus() string {
	embedded.Lock()
	defer embedded.Unlock()
	n := embedded.node
	if n == nil {
		return `{"state":"Off"}`
	}
	result, ips := n.status()
	n.Lock()
	n.ips = ips
	n.Unlock()
	if len(ips) > 0 {
		setOverlay(n)
	} else {
		setOverlay(nil)
	}
	return result
}

func StopTailnet(logout bool) error {
	embedded.Lock()
	defer embedded.Unlock()
	n := embedded.node
	if n == nil {
		return nil
	}
	embedded.node = nil
	setOverlay(nil)
	n.Lock()
	n.ips = nil
	n.Unlock()
	return n.stop(logout)
}
