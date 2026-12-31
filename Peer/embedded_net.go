// Adapted from BlanCat (@BlanCatOra), Sharkode community PR #2.
package peer

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"

	"github.com/pion/transport/v5"
)

const (
	// Reuse the name routeForLink already treats as a Tailscale overlay.
	tailnetInterfaceName  = "tailscale0"
	tailnetInterfaceIndex = 0x7a01
	tailnetInterfaceMTU   = 1280
)

var errTailnetUnavailable = errors.New("embedded tailnet is not connected")

// tailnetInterface returns the synthetic overlay interface while the embedded
// node is running. It looks like a system Tailscale interface to routeNet.
func tailnetInterface(overlay tailnetOverlay) *transport.Interface {
	if overlay == nil {
		return nil
	}
	ips := overlay.addresses()
	if len(ips) == 0 {
		return nil
	}
	iface := transport.NewInterface(net.Interface{
		Index: tailnetInterfaceIndex,
		MTU:   tailnetInterfaceMTU,
		Name:  tailnetInterfaceName,
		Flags: net.FlagUp | net.FlagRunning,
	})
	for _, ip := range ips {
		ip = ip.Unmap()
		bits := 128
		if ip.Is4() {
			bits = 32
		}
		iface.AddAddress(&net.IPNet{IP: net.IP(ip.AsSlice()), Mask: net.CIDRMask(bits, bits)})
	}
	return iface
}

// listenUDP binds a tailnet socket on one of the node's own overlay addresses.
// Traffic stays inside tsnet; no OS socket or system VPN is created.
func (n *embeddedNode) listenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	if addr == nil {
		return nil, errTailnetUnavailable
	}
	ip, ok := netip.AddrFromSlice(addr.IP)
	if !ok {
		return nil, errTailnetUnavailable
	}
	ip = ip.Unmap()
	owned := false
	for _, current := range n.addresses() {
		if current == ip {
			owned = true
			break
		}
	}
	if !owned {
		return nil, errTailnetUnavailable
	}
	base := "udp"
	switch {
	case network == "" || network == "udp":
		if ip.Is4() {
			base = "udp4"
		} else {
			base = "udp6"
		}
	case network == "udp4":
		if !ip.Is4() {
			return nil, fmt.Errorf("tailnet: %s does not match %s", network, ip)
		}
		base = "udp4"
	case network == "udp6":
		if !ip.Is6() || ip.Is4In6() {
			return nil, fmt.Errorf("tailnet: %s does not match %s", network, ip)
		}
		base = "udp6"
	default:
		return nil, fmt.Errorf("tailnet: unsupported network %q", network)
	}
	packet, err := n.server.ListenPacket(base, net.JoinHostPort(ip.String(), strconv.Itoa(addr.Port)))
	if err != nil {
		return nil, err
	}
	local, ok := packet.LocalAddr().(*net.UDPAddr)
	if !ok {
		port, perr := netip.ParseAddrPort(packet.LocalAddr().String())
		if perr != nil {
			_ = packet.Close()
			return nil, fmt.Errorf("tailnet: unexpected local address %q", packet.LocalAddr())
		}
		local = &net.UDPAddr{IP: net.IP(port.Addr().AsSlice()), Port: int(port.Port())}
	}
	return &tailnetUDP{PacketConn: packet, local: local}, nil
}

// tailnetUDP adapts tsnet's userspace PacketConn to Pion's transport.UDPConn.
// Pion type-asserts LocalAddr and packet sources to *net.UDPAddr.
type tailnetUDP struct {
	net.PacketConn
	local *net.UDPAddr
}

func (c *tailnetUDP) LocalAddr() net.Addr  { return c.local }
func (c *tailnetUDP) RemoteAddr() net.Addr { return nil }

func (c *tailnetUDP) Read(b []byte) (int, error) {
	n, _, err := c.PacketConn.ReadFrom(b)
	return n, err
}

func (c *tailnetUDP) Write([]byte) (int, error) { return 0, transport.ErrNotSupported }

func (c *tailnetUDP) ReadFrom(p []byte) (int, net.Addr, error) {
	n, addr, err := c.PacketConn.ReadFrom(p)
	if err != nil {
		return n, nil, err
	}
	if udp, ok := addr.(*net.UDPAddr); ok {
		return n, udp, nil
	}
	parsed, perr := netip.ParseAddrPort(addr.String())
	if perr != nil {
		return n, addr, nil
	}
	return n, &net.UDPAddr{IP: net.IP(parsed.Addr().AsSlice()), Port: int(parsed.Port())}, nil
}

func (c *tailnetUDP) ReadFromUDP(b []byte) (int, *net.UDPAddr, error) {
	n, addr, err := c.ReadFrom(b)
	udp, _ := addr.(*net.UDPAddr)
	return n, udp, err
}

func (c *tailnetUDP) WriteTo(p []byte, addr net.Addr) (int, error) {
	if udp, ok := addr.(*net.UDPAddr); ok {
		return c.PacketConn.WriteTo(p, udp)
	}
	parsed, err := netip.ParseAddrPort(addr.String())
	if err != nil {
		return 0, transport.ErrNotUDPAddress
	}
	return c.PacketConn.WriteTo(p, &net.UDPAddr{IP: net.IP(parsed.Addr().AsSlice()), Port: int(parsed.Port())})
}

func (c *tailnetUDP) WriteToUDP(b []byte, addr *net.UDPAddr) (int, error) {
	return c.PacketConn.WriteTo(b, addr)
}

func (c *tailnetUDP) ReadMsgUDP(b, _ []byte) (int, int, int, *net.UDPAddr, error) {
	n, addr, err := c.ReadFrom(b)
	udp, _ := addr.(*net.UDPAddr)
	return n, 0, 0, udp, err
}

func (c *tailnetUDP) WriteMsgUDP(b, _ []byte, addr *net.UDPAddr) (int, int, error) {
	n, err := c.PacketConn.WriteTo(b, addr)
	return n, 0, err
}

func (c *tailnetUDP) SetReadBuffer(int) error  { return nil }
func (c *tailnetUDP) SetWriteBuffer(int) error { return nil }
