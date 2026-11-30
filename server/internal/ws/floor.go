package ws

import (
	"context"
	"time"

	"github.com/google/uuid"

	"github.com/jonwilkey/ptt/server/internal/audioframe"
)

// Floor control and frame relay (protocol sections 11.6 and 11.7).
//
// A decision (grant, busy, release) and the control messages it produces are made and enqueued
// under one hold of the hub's mu, so each socket's queue sees decisions in the order taken.
// Relayed frames are enqueued under mu too, which puts floor_released behind the last frame of
// its transmission.

// Floor timers of protocol section 11.6.
const (
	silenceAfterFrame = time.Second      // no accepted frame for this long since the last one
	silenceBeforeData = 3 * time.Second  // ... or, before the first frame, since the grant
	maxTransmission   = 60 * time.Second // from the grant
)

// Release reasons (protocol section 11.6).
const (
	reasonReleased     = "released"
	reasonSilence      = "silence"
	reasonMaxLength    = "max_length"
	reasonDisconnected = "disconnected"
)

type floorGrantedMsg struct {
	Type           string `json:"type"`
	Talker         string `json:"talker"`
	TransmissionID string `json:"transmission_id"`
}

type floorBusyMsg struct {
	Type string `json:"type"`
}

type floorReleasedMsg struct {
	Type           string `json:"type"`
	Talker         string `json:"talker"`
	TransmissionID string `json:"transmission_id"`
	Reason         string `json:"reason"`
}

// floorState is the floor of one session. Guarded by the hub's mu.
type floorState struct {
	// talker is the socket holding the floor, nil when free. It is always a joined member: a
	// detaching talker releases the floor first.
	talker *conn
	// txID is the transmission id in canonical form, txRaw the 16 bytes a frame header carries.
	txID  string
	txRaw [audioframe.IDSize]byte
	// clip is the clip flag of the granting floor_request.
	clip bool
	// tx is the buffered transmission of the grant (protocol section 13.3).
	tx *transmission
	// gen counts grants. A timer callback carries the generation it was armed for and does
	// nothing if the floor has moved on, so a firing already past its timer's cancellation is
	// harmless.
	gen uint64
	// The silence timer is not reset per frame (50 a second): it reads lastFrame when it fires
	// and re-arms itself if a frame arrived since.
	grantedAt time.Time
	lastFrame time.Time
	hasFrame  bool

	silence, maxLen timer

	// used holds every transmission id granted in this session, until the session ends.
	used map[[audioframe.IDSize]byte]struct{}
}

func (f *floorState) stop() {
	f.silence.stop()
	f.maxLen.stop()
}

// floorSnapshotLocked sends the joiner floor_granted when the floor is held (protocol section
// 11.4), right after peer_joined.
func (s *session) floorSnapshotLocked(c *conn) {
	if f := &s.floor; f.talker != nil {
		c.send(floorGrantedMsg{Type: "floor_granted", Talker: f.talker.deviceID, TransmissionID: f.txID})
	}
}

// floorDetachLocked runs before a joined socket is removed from the session, so that the peer
// hears floor_released "disconnected" ahead of peer_left.
func (s *session) floorDetachLocked(c *conn) {
	if s.floor.talker == c {
		s.releaseLocked(reasonDisconnected)
	}
}

// grantLocked gives the floor to c under tx; the caller has checked everything. It starts the
// buffered transmission (protocol sections 13.3, 13.4).
func (s *session) grantLocked(c *conn, tx string, raw [audioframe.IDSize]byte, clip bool) {
	f := &s.floor
	now := s.h.clk.Now()
	if f.used == nil {
		f.used = map[[audioframe.IDSize]byte]struct{}{}
	}
	f.used[raw] = struct{}{}
	f.talker, f.txID, f.txRaw, f.clip, f.tx = c, tx, raw, clip, nil
	f.gen++
	f.grantedAt, f.lastFrame, f.hasFrame = now, time.Time{}, false
	gen := f.gen
	f.silence.reset(f.firstFrameAllowance(), func() { s.h.silenceFired(s, gen) })
	f.maxLen.reset(maxTransmission, func() { s.h.maxLengthFired(s, gen) })
	s.h.clips.transmissions.Add(1)

	peer := s.peerOf(c)
	f.tx = s.buf.grant(raw, tx, c.deviceID, s.otherOf(c.deviceID), clip)
	f.tx.gapped = clip || peer == nil
	msg := floorGrantedMsg{Type: "floor_granted", Talker: c.deviceID, TransmissionID: tx}
	c.send(msg)
	if peer != nil {
		peer.send(msg)
	} else {
		s.gapLocked(f.tx) // right after the requester's floor_granted
	}
	s.resetIdleLocked()
}

// The silence allowances (protocol sections 11.6 and 13.9).
func (f *floorState) firstFrameAllowance() time.Duration {
	if f.clip {
		return clipSilenceLimit
	}
	return silenceBeforeData
}

func (f *floorState) nextFrameAllowance() time.Duration {
	if f.clip {
		return clipSilenceLimit
	}
	return silenceAfterFrame
}

// releaseLocked frees the floor and tells the participants still connected (protocol sections
// 11.6, 13.3). "disconnected" goes to the peer only: the talker's socket is going away.
func (s *session) releaseLocked(reason string) {
	f := &s.floor
	talker := f.talker
	if talker == nil {
		return
	}
	msg := floorReleasedMsg{Type: "floor_released", Talker: talker.deviceID, TransmissionID: f.txID, Reason: reason}
	tx := f.tx
	f.stop()
	f.talker, f.tx = nil, nil
	f.gen++
	if reason != reasonDisconnected {
		talker.send(msg)
	}
	if peer := s.peerOf(talker); peer != nil {
		peer.send(msg)
	}
	s.resetIdleLocked()
	if reason == reasonReleased {
		s.finishTxLocked(tx)
	} else {
		s.openTxLocked(tx)
	}
}

// currentFloorLocked reports whether s is still live and gen is its floor's current grant.
func (h *Hub) currentFloorLocked(s *session, gen uint64) bool {
	return h.rooms[s.pageID] == s && s.floor.talker != nil && s.floor.gen == gen
}

// silenceFired releases the floor if the silence allowance is used up, and otherwise re-arms
// for the remainder.
func (h *Hub) silenceFired(s *session, gen uint64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if !h.currentFloorLocked(s, gen) {
		return
	}
	f := &s.floor
	deadline := f.grantedAt.Add(f.firstFrameAllowance())
	if f.hasFrame {
		deadline = f.lastFrame.Add(f.nextFrameAllowance())
	}
	if wait := deadline.Sub(h.clk.Now()); wait > 0 {
		f.silence.reset(wait, func() { h.silenceFired(s, gen) })
		return
	}
	s.releaseLocked(reasonSilence)
}

// maxLengthFired releases a transmission that reached maxTransmission.
func (h *Hub) maxLengthFired(s *session, gen uint64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.currentFloorLocked(s, gen) {
		s.releaseLocked(reasonMaxLength)
	}
}

// onFloorRequest handles floor_request. The order of the checks is part of the contract
// (protocol section 11.6): revoked, malformed id, no_peer, reused id, current talker, busy.
func (c *conn) onFloorRequest(transmissionID string, clip bool) {
	h := c.h
	ctx, cancel := context.WithTimeout(c.ctx, dbTimeout)
	defer cancel()
	if c.revokedCheck(ctx) {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	s := c.sess
	if s == nil || !c.joined || c.isClosing() {
		return // gone, or closing: a grant to it would only be lost
	}
	s.closeOpenOfLocked(c.deviceID)
	if !validTransmissionID(transmissionID) {
		c.send(errorMsg{Type: "error", Code: errBadTransmission})
		return
	}
	raw := uuid.MustParse(transmissionID) // validated above
	// A session whose idle end is under way takes no new floor: the grant would be lost with
	// the session (see idleFired). Peer away: protocol section 13.7.
	if s.ending || s.self() || s.peerOf(c) == nil && s.answerer == "" {
		c.send(errorMsg{Type: "error", Code: errNoPeer})
		return
	}
	f := &s.floor
	if _, used := f.used[raw]; used {
		c.send(errorMsg{Type: "error", Code: errBadTransmission})
		return
	}
	switch {
	case f.talker == c:
		// ignored (section 11.6)
	case f.talker != nil:
		c.send(floorBusyMsg{Type: "floor_busy"})
	default:
		s.grantLocked(c, transmissionID, raw, clip)
	}
}

// onFloorRelease handles floor_release (protocol sections 11.6, 13.3). Anything else, such as
// a stale message that crossed the server's own release, is ignored.
func (c *conn) onFloorRelease(transmissionID string) {
	h := c.h
	h.mu.Lock()
	defer h.mu.Unlock()
	s := c.sess
	if s == nil {
		return
	}
	if s.floor.talker == c && s.floor.txID == transmissionID {
		s.releaseLocked(reasonReleased)
		return
	}
	if id, err := uuid.Parse(transmissionID); err == nil {
		if t := s.findOwnLocked(c.deviceID, id, txOpen); t != nil {
			s.closeTxLocked(t)
		}
	}
}

// relayFrame receives a parsed audio frame from a joined socket (protocol sections 11.7,
// 13.3). The ciphertext is never looked at. frame is the slice the reader allocated for this
// one message, so it can be queued as it is.
func (h *Hub) relayFrame(c *conn, hdr audioframe.Header, frame []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	s := c.sess
	if s == nil || !c.joined {
		h.dropped.Add(1)
		return
	}
	if t := s.buf.find(hdr.TransmissionID); t != nil && t.talker == c.deviceID && t.state != txClosed {
		s.acceptFrameLocked(t, int(hdr.Seq), frame)
		return
	}
	h.dropped.Add(1)
}

// floorFrameLocked counts an accepted frame for the silence timer.
func (s *session) floorFrameLocked() {
	fl := &s.floor
	fl.lastFrame = s.h.clk.Now()
	if !fl.hasFrame {
		// Re-arm once for the shorter between-frames allowance; later frames only move lastFrame.
		fl.hasFrame = true
		gen := fl.gen
		fl.silence.reset(fl.nextFrameAllowance(), func() { s.h.silenceFired(s, gen) })
	}
}

// FrameCounts returns the aggregate counts of audio frames relayed and dropped.
func (h *Hub) FrameCounts() (relayed, dropped uint64) { return h.relayed.Load(), h.dropped.Load() }
