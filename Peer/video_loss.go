package peer

import (
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/rtcp"
)

const gapRepairBudget = 60 * time.Millisecond

// 32 bursts at 4ms spacing cover the 120ms ceiling, below the 1024-packet sender history.
const videoRepairPackets = 32 * videoBurst

// A quiet desktop may send no more packets after losing the end of a frame.
// A sequence gap deserves early feedback, but a missing marker alone might
// simply be a large paced IDR. Give that case a longer *inactivity* budget.
// Only arm one timer per track, and never poll when a frame is complete.
type pictureWatch struct {
	link          *Link
	mu            sync.Mutex
	timer         *time.Timer
	refreshTimer  *time.Timer
	quietRetry    bool
	due           time.Time
	gap           bool
	nackSupported bool
	missing       []uint16
	fallback      time.Time
	tail          uint16
	lastRepair    atomic.Int64
}

// Share one rate limit between ordinary and terminal losses. A single
// missing marker is invisible to sequence-gap based feedback on a quiet
// desktop. Ask for just the next sequence, never an unbounded tail.
func (w *pictureWatch) repair(at time.Time, missing []uint16) {
	if !w.nackSupported || len(missing) == 0 {
		return
	}
	us := at.Sub(w.link.wire.origin).Microseconds() + 1
	last := w.lastRepair.Load()
	if last != 0 && us-last < 40000 || !w.lastRepair.CompareAndSwap(last, us) {
		return
	}
	select {
	case <-w.link.done:
		return
	default:
	}
	nack := &rtcp.TransportLayerNack{MediaSSRC: uint32(w.link.wire.ssrc.Load()), Nacks: rtcp.NackPairsFromSequenceNumbers(missing)}
	if w.link.pc.WriteRTCP([]rtcp.Packet{nack}) != nil {
		return
	}
	w.link.wire.nackCount.Add(1)
	w.link.wire.requestedPackets.Add(int64(len(missing)))
}

// Only the receiver goroutine reads order. The timer owns a snapshot of
// missing sequence numbers, never the reorder map or its packet payloads.
func (w *pictureWatch) observe(order *videoPacketOrder, partial bool, missing []uint16) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.quietRetry {
		w.stopLocked()
	}
	gap := len(order.pending) > 0
	if w.gap && len(w.missing) > 0 {
		remaining := w.missing[:0]
		for _, seq := range w.missing {
			if uint16(seq-order.next) < videoBurst && order.pending[seq] == nil {
				remaining = append(remaining, seq)
			}
		}
		// Include disjoint holes observed during the same 2ms reorder window.
		// Never speculate beyond an observed packet or send a second NACK.
		if gap && !w.fallback.IsZero() {
			for offset := uint16(videoBurst); offset > 0; offset-- {
				if order.pending[order.next+offset] == nil {
					continue
				}
				remaining = remaining[:0]
				for i := uint16(0); i < offset; i++ {
					seq := order.next + i
					if order.pending[seq] == nil {
						remaining = append(remaining, seq)
					}
				}
				break
			}
		}
		if len(remaining) == 0 {
			w.link.wire.cancelledNacks.Add(1)
		}
		w.missing = remaining
	}
	if !gap && !partial {
		w.stopLocked()
		return
	}
	if gap && w.gap {
		return
	}
	now := time.Now()
	w.gap = gap
	w.fallback = time.Time{}
	w.missing = nil
	delay := 160 * time.Millisecond
	if gap {
		delay = gapRepairBudget
		if len(missing) > 0 {
			w.fallback = order.repairUntil
			if w.fallback.IsZero() {
				w.fallback = now.Add(delay)
			}
			w.missing = missing
			delay = 2 * time.Millisecond
		}
	} else if w.nackSupported {
		w.fallback = now.Add(delay)
		w.tail = order.next
		delay = 60 * time.Millisecond
	}
	deadline := now.Add(delay)
	reschedule := w.due.IsZero() || deadline.Before(w.due)
	w.due = deadline
	if reschedule {
		if w.timer == nil {
			w.timer = time.AfterFunc(delay, w.check)
		} else {
			w.timer.Reset(delay)
		}
	}
}

// Packet completeness alone does not restore the decoder reference chain.
// Keep one independent refresh timer until a keyframe actually enters the queue.
func (w *pictureWatch) lostSync() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.refreshTimer != nil {
		return
	}
	w.retryRefresh(0)
}
func (w *pictureWatch) retryRefresh(delay time.Duration) {
	var t *time.Timer
	t = time.AfterFunc(delay, func() {
		w.mu.Lock()
		defer w.mu.Unlock()
		if w.refreshTimer != t {
			return
		}
		select {
		case <-w.link.done:
			w.refreshTimer = nil
			return
		default:
		}
		if w.link.CaptureFailed() {
			w.refreshTimer = nil
			return
		}
		if age := w.link.ago(&w.link.wire.lastRefresh); age >= 0 && age < 250 {
			t.Reset(time.Duration(250-age) * time.Millisecond)
			return
		}
		w.mu.Unlock()
		sent := w.link.RequestRefresh()
		w.mu.Lock()
		if w.refreshTimer != t {
			return
		}
		if sent {
			t.Reset(time.Second)
		} else {
			t.Reset(250 * time.Millisecond)
		}
	})
	w.refreshTimer = t
}
func (w *pictureWatch) recovered() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.refreshTimer != nil {
		w.refreshTimer.Stop()
		w.refreshTimer = nil
	}
}
func (w *pictureWatch) stop() {
	w.recovered()
	w.mu.Lock()
	defer w.mu.Unlock()
	w.stopLocked()
}

func (w *pictureWatch) stopLocked() {
	if w.due.IsZero() {
		return
	}
	w.timer.Stop()
	w.quietRetry = false
	w.due = time.Time{}
	w.gap = false
	w.missing = nil
	w.fallback = time.Time{}
}

func (w *pictureWatch) check() {
	refresh, missing := w.expired()
	if len(missing) > 0 {
		w.repair(time.Now(), missing)
	} else if refresh && !w.link.CaptureFailed() {
		w.link.RequestRefresh()
	}
}
func (w *pictureWatch) expired() (refresh bool, missing []uint16) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.due.IsZero() {
		return false, nil
	}
	select {
	case <-w.link.done:
		w.stopLocked()
		return false, nil
	default:
	}
	if remaining := time.Until(w.due); remaining > 0 {
		w.timer.Reset(remaining)
		return false, nil
	}
	if !w.fallback.IsZero() {
		// Never extend the original repair deadline for a clean frame.
		missing = w.missing
		if !w.gap {
			missing = []uint16{w.tail}
		}
		w.missing = nil
		w.due = w.fallback
		w.fallback = time.Time{}
		w.timer.Reset(time.Until(w.due))
		return false, missing
	}
	// Defer a new loss within the preceding PLI's cooldown instead of silently
	// abandoning it. Reordering or an intervening IDR cancels this deadline.
	if age := w.link.ago(&w.link.wire.lastRefresh); age >= 0 && age < 250 {
		delay := time.Duration(250-age) * time.Millisecond
		w.due = time.Now().Add(delay)
		w.timer.Reset(delay)
		return false, nil
	}
	// A quiet desktop may never reveal a lost PLI. Retry once, only if
	// there was no subsequent RTP and no independent decoder recovery.
	retry := !w.quietRetry && w.refreshTimer == nil && !w.link.CaptureFailed()
	w.stopLocked()
	if retry {
		w.quietRetry = true
		w.due = time.Now().Add(time.Second)
		w.timer.Reset(time.Second)
	}
	return true, nil
}
