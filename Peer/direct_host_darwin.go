//go:build !ios

package peer

func (screenSharingNet) supportsLoopbackDelivery() bool { return true }
