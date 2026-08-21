package protocol

import (
	"log"
	"sync"
	"sync/atomic"
)

// Datagrammer is the slice of quic.Connection that Writer needs. Narrowing it
// to one method keeps Writer unit-testable without a live QUIC stack.
type Datagrammer interface {
	SendDatagram([]byte) error
}

// Queue depths, one per priority class.
//
// audioDepth is the one that matters, and it is a latency budget rather than a
// buffer size: the queue drains in send order, so whatever is in it is added to
// every listener's delay. 16 packets is 320 ms at 50 packets/s.
//
// The right size for it is whatever the client will still play on arrival —
// queue less and audio is discarded here that would have been heard; queue more
// and the client discards it anyway, having paid the uplink bytes to carry it.
// That number was 120 ms when this was set to 8, and it is 400 ms now: the
// client's cushion was measured against the real path and found to be a
// quarter of the jitter it had to absorb (see PlayoutTuning in the Apple
// client, which carries the numbers). Shedding at 160 ms while the listener
// would happily have played 400 ms was throwing away audio for nothing.
//
// It was 64, a second and a third of audio, and the argument for shedding
// instead of queueing is much stronger than that: three of these queues sit in
// series on the path (Pi → uplink → relay → client), so a stall anywhere put
// seconds of standing latency in front of the listener. Worse, the client sheds
// anything past 400 ms of backlog, so most of what a deep queue held was
// audio it would discard on arrival — uplink bytes spent, from a 14 KB/s budget,
// on packets nobody would ever hear, delaying the ones behind them. Shedding
// the oldest instead is also the loss pattern Opus in-band FEC handles best:
// the copy of a dropped frame rides in the packet after it.
//
// ctlDepth covers commands, status, seq marks and pongs. They are small and
// infrequent, and a shed command is a user-visible bug — the frequency change
// that didn't happen — so this queue is deep enough never to overflow in
// practice, and drains ahead of audio because it can never crowd it out.
//
// fftDepth is 2 because a stale spectrum frame has no value: if the link can't
// keep up, the newest frame is the only one worth sending.
const (
	ctlDepth   = 32
	audioDepth = 16
	fftDepth   = 2
)

// Writer serializes datagram sends for one QUIC connection and never blocks
// the caller.
//
// This exists because quic-go's Connection.SendDatagram blocks once 32
// datagram frames are queued (see datagram_queue.go: "Once that limit is
// reached, Add blocks until the queue size has reduced"). Every producer in
// this system is realtime — the SDR pipeline, the relay fan-out, the uplink
// bridge — and for all of them blocking is the wrong answer:
//
//	pipeline blocks in SendDatagram
//	  → stops draining iqChan
//	  → SDR callback drops buffers
//	  → pipeline resets DSP state and skips blocks
//	  → a 300 ms network hiccup becomes seconds of dropped audio
//
// In the relay the same stall propagates further: one slow client used to
// block the fan-out loop, which stopped reading from upstream, which blocked
// the uplink, which blocked the Pi's pipeline. One bad phone froze everyone.
//
// Writer moves the blocking send into its own goroutine and gives producers a
// Send that drops the oldest queued datagram rather than waiting. Loss is
// already the design assumption on this path (unreliable datagrams, Opus FEC,
// client-side loss reporting), so shedding is strictly better than stalling.
type Writer struct {
	conn Datagrammer

	ctl  chan []byte // commands, status, seq marks, pongs — never shed in practice
	aud  chan []byte // Opus frames — shed oldest-first past a latency budget
	fft  chan []byte // spectrum frames — shed first, keep only the newest
	done chan struct{}

	closeOnce  sync.Once
	drops      atomic.Uint64
	audioDrops atomic.Uint64
	errs       atomic.Uint64
}

// NewWriter starts the writer goroutine for conn. Call Close to stop it.
func NewWriter(conn Datagrammer) *Writer {
	w := &Writer{
		conn: conn,
		ctl:  make(chan []byte, ctlDepth),
		aud:  make(chan []byte, audioDepth),
		fft:  make(chan []byte, fftDepth),
		done: make(chan struct{}),
	}
	go w.run()
	return w
}

// Send queues a datagram. Never blocks. If the queue for this datagram's
// priority class is full, the oldest queued datagram is discarded to make
// room and the drop counter is incremented.
//
// The caller must not mutate dgram afterwards; the same slice may legitimately
// be handed to several Writers (relay fan-out does exactly that), and quic-go
// copies the payload into the frame before sending.
func (w *Writer) Send(dgram []byte) {
	if len(dgram) == 0 {
		return
	}
	q := w.ctl
	switch dgram[0] {
	case DatagramFFT:
		q = w.fft
	case DatagramAudio, DatagramAudioSeq:
		q = w.aud
	}
	if !offer(q, dgram) {
		w.drops.Add(1)
		if q == w.aud {
			w.audioDrops.Add(1)
		}
	}
}

// Close stops the writer goroutine. Safe to call more than once; queued
// datagrams are abandoned (they are realtime data, so replaying them on the
// way out would be worse than dropping them).
func (w *Writer) Close() {
	w.closeOnce.Do(func() { close(w.done) })
}

// Stats reports cumulative dropped datagrams and send errors. Useful for
// logging on disconnect — a non-zero drop count means the link couldn't keep
// up with the configured bitrate.
func (w *Writer) Stats() (drops, errs uint64) {
	return w.drops.Load(), w.errs.Load()
}

// AudioDrops is how many of Stats' drops were Opus frames. Worth separating in
// a log line: shed spectrum frames are the adaptation working as designed and
// cost the listener nothing, while shed audio is the link failing to carry the
// voice.
func (w *Writer) AudioDrops() uint64 {
	return w.audioDrops.Load()
}

func (w *Writer) run() {
	for {
		// Strict priority, control down to spectrum, so nothing can delay the
		// class above it. The non-blocking passes come first; only when every
		// queue is empty does the writer park on all of them at once.
		select {
		case <-w.done:
			return
		case b := <-w.ctl:
			w.emit(b)
			continue
		default:
		}

		select {
		case <-w.done:
			return
		case b := <-w.aud:
			w.emit(b)
			continue
		default:
		}

		select {
		case <-w.done:
			return
		case b := <-w.ctl:
			w.emit(b)
		case b := <-w.aud:
			w.emit(b)
		case b := <-w.fft:
			w.emit(b)
		}
	}
}

func (w *Writer) emit(dgram []byte) {
	if err := w.conn.SendDatagram(dgram); err != nil {
		// Log the first failure and then sparsely: a dead connection would
		// otherwise fill the journal at datagram rate. DatagramTooLargeError
		// on a reduced-MTU path is the interesting case to see here.
		if n := w.errs.Add(1); n == 1 || n%1000 == 0 {
			log.Printf("[writer] send datagram type 0x%02x (%d B): %v (error %d)",
				dgram[0], len(dgram), err, n)
		}
	}
}

// offer pushes b onto ch, discarding the oldest entry if ch is full. Returns
// false if anything had to be dropped.
func offer(ch chan []byte, b []byte) bool {
	select {
	case ch <- b:
		return true
	default:
	}
	// Make room. Best-effort: with concurrent producers another goroutine may
	// win the slot we just freed, in which case we drop b itself. Either way
	// exactly one datagram is lost and we never block.
	select {
	case <-ch:
	default:
	}
	select {
	case ch <- b:
	default:
	}
	return false
}
