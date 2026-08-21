// Command linkprobe measures the transport, not the radio.
//
// airprobe answers "why does this sound bad" for the audio itself. This
// answers the other question — "why does it stutter" — which is about
// datagrams arriving late, in bursts, or not at all, and which no amount of
// listening to the decoded audio can separate from a DSP fault.
//
// It reads the sequence numbers the server already stamps on audio
// (DatagramAudioSeq) so a lost packet is distinguishable from a closed
// squelch, times the arrival of every one, and pings across the whole path.
// What comes out is: how much audio never arrived, whether it went missing in
// bursts or as an even drizzle, and how steady the ones that did arrive were.
//
// Read-only: it sends Hello, Start and pings, and never retunes. Tuning is
// last-writer-wins, so a probe that retuned would change the radio for
// everyone listening.
//
//	go run ./cmd/linkprobe radio.local:4444
//	go run ./cmd/linkprobe -password hunter2 -secs 120 relay.example.com:443
package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"flag"
	"fmt"
	"log"
	"math"
	"os"
	"sort"
	"time"

	"github.com/pierr3/narrowcast/pkg/protocol"
	"github.com/quic-go/quic-go"
)

func main() {
	password := flag.String("password", "", "relay client password (omit when connecting straight to a Pi)")
	secs := flag.Int("secs", 60, "how long to measure")
	flag.Parse()
	if flag.NArg() != 1 {
		fmt.Fprintln(os.Stderr, "usage: linkprobe [-password PW] [-secs N] host:port")
		os.Exit(2)
	}
	addr := flag.Arg(0)

	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*secs+20)*time.Second)
	defer cancel()

	conn, err := quic.DialAddr(ctx, addr,
		&tls.Config{InsecureSkipVerify: true, NextProtos: []string{"narrowcast-v1"}},
		&quic.Config{EnableDatagrams: true, KeepAlivePeriod: 5 * time.Second})
	if err != nil {
		log.Fatalf("dial: %v", err)
	}
	defer conn.CloseWithError(0, "done")

	if *password != "" {
		sum := sha256.Sum256([]byte(*password))
		if err := conn.SendDatagram(append([]byte{protocol.CmdAuth}, sum[:]...)); err != nil {
			log.Fatalf("auth: %v", err)
		}
	}
	_ = conn.SendDatagram([]byte{protocol.CmdHello, protocol.ProtoVersion})
	_ = conn.SendDatagram([]byte{protocol.CmdStart})

	p := &probe{start: time.Now(), pings: map[uint32]time.Time{}, lastSeq: -1}

	// Ping twice a second. RTT over the whole path is the only way to tell a
	// stall that is the network from one that is the sender: a queue draining
	// slowly while RTT stays flat is the sender's fault.
	stop := make(chan struct{})
	go func() {
		t := time.NewTicker(500 * time.Millisecond)
		defer t.Stop()
		var token uint32
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				token++
				p.notePing(token)
				_ = conn.SendDatagram([]byte{protocol.CmdPing,
					byte(token), byte(token >> 8), byte(token >> 16), byte(token >> 24)})
			}
		}
	}()

	deadline := time.Now().Add(time.Duration(*secs) * time.Second)
	for time.Now().Before(deadline) {
		d, err := conn.ReceiveDatagram(ctx)
		if err != nil {
			fmt.Printf("\nconnection ended after %.1fs: %v\n", time.Since(p.start).Seconds(), err)
			break
		}
		p.observe(d)
	}
	close(stop)
	p.report(addr, *secs)
}

type probe struct {
	start time.Time

	audio      int
	audioFirst int64
	audioLast  int64
	lost       int
	lossEvents []int
	gaps       []float64 // ms between consecutive-seq audio datagrams, within a transmission
	lastSeq    int64
	lastAt     time.Time

	// Lateness against a 20 ms clock started at each transmission's first
	// frame. This is the quantity a jitter buffer has to cover: a buffer
	// shorter than the worst lateness runs dry and the listener hears a hole.
	transmissions int
	txStart       time.Time
	txStartSeq    int64
	lateness      []float64

	markAudioSent uint32

	pings     map[uint32]time.Time
	rtts      []float64
	unmatched int
}

func (p *probe) notePing(token uint32) { p.pings[token] = time.Now() }

// startTransmission restarts the 20 ms reference clock. Lateness is only
// meaningful within one transmission: the gap before it is the radio being
// quiet, which no buffer needs to cover.
func (p *probe) startTransmission(seq int64, at time.Time) {
	p.transmissions++
	p.txStart, p.txStartSeq = at, seq
}

func (p *probe) observe(d []byte) {
	now := time.Now()
	switch d[0] {
	case protocol.DatagramAudioSeq:
		if len(d) < 3 {
			return
		}
		seq := int64(uint16(d[1]) | uint16(d[2])<<8)
		p.audio++
		if p.lastSeq < 0 {
			p.audioFirst = seq
			p.startTransmission(seq, now)
			p.lastSeq, p.lastAt = seq, now
			return
		}
		// Wrapping at 2^16 is unambiguous: the counter runs at 50/s, so a
		// real gap is never anywhere near half a wrap.
		delta := (seq - p.lastSeq + 65536) % 65536
		spacing := float64(now.Sub(p.lastAt).Microseconds()) / 1000

		// The sequence counter only advances for frames actually sent, so two
		// frames either side of a closed squelch are adjacent in sequence and
		// minutes apart in time. Anything past half a second is a new
		// transmission, not a stall — counting it as jitter would swamp the
		// measurement with the radio being quiet.
		if spacing > 500 {
			p.startTransmission(seq, now)
		} else {
			switch {
			case delta == 1:
				p.gaps = append(p.gaps, spacing)
			case delta > 1 && delta < 1000:
				// A burst: one loss event, however many frames it swallowed.
				p.lost += int(delta - 1)
				p.lossEvents = append(p.lossEvents, int(delta-1))
			}
			expected := p.txStart.Add(time.Duration(seq-p.txStartSeq) * 20 * time.Millisecond)
			p.lateness = append(p.lateness, float64(now.Sub(expected).Microseconds())/1000)
		}
		p.lastSeq, p.lastAt, p.audioLast = seq, now, seq

	case protocol.DatagramAudio:
		p.audio++

	case protocol.DatagramSeqMark:
		if len(d) >= 5 {
			p.markAudioSent = uint32(d[1]) | uint32(d[2])<<8 | uint32(d[3])<<16 | uint32(d[4])<<24
		}

	case protocol.DatagramPong:
		if len(d) < 5 {
			return
		}
		token := uint32(d[1]) | uint32(d[2])<<8 | uint32(d[3])<<16 | uint32(d[4])<<24
		sent, ok := p.pings[token]
		if !ok {
			p.unmatched++ // a pong for another client, fanned out by the relay
			return
		}
		delete(p.pings, token)
		p.rtts = append(p.rtts, float64(now.Sub(sent).Microseconds())/1000)
	}
}

func pct(sorted []float64, q float64) float64 {
	if len(sorted) == 0 {
		return math.NaN()
	}
	return sorted[int(float64(len(sorted)-1)*q)]
}

func (p *probe) report(addr string, secs int) {
	fmt.Printf("\n=== %s, %ds ===\n", addr, secs)

	fmt.Printf("\nAudio datagrams: %d received", p.audio)
	if p.markAudioSent > 0 {
		fmt.Printf(", %d queued by the server", p.markAudioSent)
		if missing := int(p.markAudioSent) - p.audio; missing > 0 {
			fmt.Printf("  → %d never arrived (%.1f%%)",
				missing, 100*float64(missing)/float64(p.markAudioSent))
		}
	}
	fmt.Println()

	if p.audio == 0 {
		fmt.Println("\nNo audio at all. Either the squelch never opened or nothing is getting through.")
		return
	}

	// Loss by sequence number. The server's counter includes datagrams its
	// own writer shed, so this is everything that went missing between the
	// encoder and here, wherever it happened.
	fmt.Printf("\nLost in flight: %d frames (%.1f s of audio) in %d bursts\n",
		p.lost, float64(p.lost)*0.02, len(p.lossEvents))
	if len(p.lossEvents) > 0 {
		sizes := make([]float64, len(p.lossEvents))
		for i, n := range p.lossEvents {
			sizes[i] = float64(n)
		}
		sort.Float64s(sizes)
		fmt.Printf("  burst length: median %.0f frames (%.0f ms), worst %.0f frames (%.0f ms)\n",
			pct(sizes, 0.5), pct(sizes, 0.5)*20, sizes[len(sizes)-1], sizes[len(sizes)-1]*20)
		fmt.Printf("  a burst past ~%d frames is audible as a hole rather than covered by FEC\n", 2)
	}

	// Arrival steadiness, measured only across frames that are adjacent in
	// sequence — so a closed squelch is not counted as a stall.
	if len(p.gaps) > 10 {
		g := append([]float64(nil), p.gaps...)
		sort.Float64s(g)
		fmt.Printf("\nArrival spacing of consecutive frames (should be 20 ms):\n")
		fmt.Printf("  median %5.1f   p95 %5.1f   p99 %5.1f   worst %6.1f ms\n",
			pct(g, 0.5), pct(g, 0.95), pct(g, 0.99), g[len(g)-1])
		var over int
		for _, v := range p.gaps {
			if v > 120 {
				over++
			}
		}
		fmt.Printf("  %d arrivals more than 120 ms apart\n", over)
	}

	// The headline number. A jitter buffer shorter than this runs dry, and a
	// dry buffer is the hole the listener actually complains about.
	if len(p.lateness) > 10 {
		l := append([]float64(nil), p.lateness...)
		sort.Float64s(l)
		fmt.Printf("\nLateness against a 20 ms clock, within %d transmissions:\n", p.transmissions)
		fmt.Printf("  median %5.1f   p95 %6.1f   p99 %6.1f   worst %7.1f ms\n",
			pct(l, 0.5), pct(l, 0.95), pct(l, 0.99), l[len(l)-1])
		fmt.Printf("  → a jitter buffer must be at least p99 %.0f ms to cover all but 1%% of frames\n", pct(l, 0.99))
		for _, buf := range []float64{60, 120, 200, 300, 400, 600} {
			var dry int
			for _, v := range p.lateness {
				if v > buf {
					dry++
				}
			}
			fmt.Printf("  %4.0f ms buffer → %5d frames arrive too late (%.2f%%)\n",
				buf, dry, 100*float64(dry)/float64(len(p.lateness)))
		}
	}

	if len(p.rtts) > 2 {
		r := append([]float64(nil), p.rtts...)
		sort.Float64s(r)
		fmt.Printf("\nRound trip over the whole path (%d pings):\n", len(p.rtts))
		fmt.Printf("  median %5.1f   p95 %5.1f   worst %6.1f ms   jitter(p95-median) %.1f ms\n",
			pct(r, 0.5), pct(r, 0.95), r[len(r)-1], pct(r, 0.95)-pct(r, 0.5))
	}
	if lost := len(p.pings); lost > 0 {
		fmt.Printf("  %d pings never came back\n", lost)
	}
}
