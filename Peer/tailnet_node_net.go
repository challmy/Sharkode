package peer

import (
	"net"

	"github.com/pion/transport/v5"
)

func (n *tailnetNode) listenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	return (&embeddedNode{server: n.server, ips: n.addresses()}).listenUDP(network, addr)
}
