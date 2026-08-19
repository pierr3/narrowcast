package main

import (
	"math"
	"math/cmplx"
	"math/rand"
	"testing"
	"time"

	"github.com/pierr3/narrowcast/pkg/config"
	"github.com/pierr3/narrowcast/pkg/protocol"
)

// End-to-end measurement of the AM receive chain: synthetic RF in, audio out,
// output SNR reported. This is the only way to answer "is the channel too wide"
// with a number instead of an opinion — the hiss a listener complains about is
// output SNR, and every stage between antenna and speaker moves it.

const (
	amTestRate  = 960_000 // SDR rate, as configured
	amToneHz    = 1000.0  // modulating tone
	amBlockLen  = 19200   // 20 ms of IQ at 960 kS/s, as the SDR delivers
	amAudioRate = 16000
)

// amSignal builds one block of CU8-scale complex IQ: a DSB-AM carrier at
// carrierOffsetHz from centre, modulated by a 1 kHz tone, plus complex AWGN.
//
// noiseSigma is per-component standard deviation. Carrier amplitude is fixed at
// 1, so the channel SNR is set entirely by noiseSigma.
func amSignal(n int, phase *float64, modPhase *float64, carrierOffsetHz, noiseSigma, depth float64, rng *rand.Rand) []complex128 {
	out := make([]complex128, n)
	for i := range out {
		*modPhase += 2 * math.Pi * amToneHz / amTestRate
		*phase += 2 * math.Pi * carrierOffsetHz / amTestRate
		env := 1 + depth*math.Sin(*modPhase)
		re := env*math.Cos(*phase) + rng.NormFloat64()*noiseSigma
		im := env*math.Sin(*phase) + rng.NormFloat64()*noiseSigma
		out[i] = complex(re, im)
	}
	return out
}

// goertzel returns the power at freqHz in samples.
func goertzel(samples []float64, freqHz, sampleRate float64) float64 {
	k := 2 * math.Cos(2*math.Pi*freqHz/sampleRate)
	var s0, s1, s2 float64
	for _, v := range samples {
		s0 = v + k*s1 - s2
		s2, s1 = s1, s0
	}
	return s1*s1 + s2*s2 - k*s1*s2
}

func totalPower(samples []float64) float64 {
	var sum float64
	for _, v := range samples {
		sum += v * v
	}
	return sum
}

// measureAMSNR runs a noisy AM signal through a real chain and returns the
// output SNR in dB: tone power against everything else in the audio band.
func measureAMSNR(t *testing.T, halfBandwidthHz, noiseSigma, carrierOffsetHz float64) float64 {
	t.Helper()

	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	cfg.AMHalfBandwidthHz = halfBandwidthHz
	// Gate held open: this measures the demodulator, not the squelch.
	cfg.SquelchDBm = -200

	chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
	if err != nil {
		t.Fatal(err)
	}

	rng := rand.New(rand.NewSource(1))
	var phase, modPhase float64
	var audio []float64

	// 40 blocks = 800 ms. The first half is discarded so filter history, the DC
	// blocker, the AGC and the carrier tracker have all settled.
	const blocks = 40
	for b := 0; b < blocks; b++ {
		iq := amSignal(amBlockLen, &phase, &modPhase, carrierOffsetHz, noiseSigma, 0.7, rng)
		out, _, open := chain.demodBlock(iq, float64(cfg.SquelchDBm), 125_500_000, testClock(b))
		if !open {
			t.Fatalf("block %d: squelch closed with the threshold at -200 dBm", b)
		}
		if b >= blocks/2 {
			audio = append(audio, out...)
		}
	}

	tone := goertzel(audio, amToneHz, amAudioRate)
	// Goertzel's power is scaled by N/2 relative to the per-sample sum used for
	// total power; normalise so the difference is the real noise.
	toneP := tone * 2 / float64(len(audio))
	noiseP := totalPower(audio) - toneP
	if noiseP <= 0 {
		t.Fatalf("degenerate measurement: tone %.3g, total %.3g", toneP, totalPower(audio))
	}
	return 10 * math.Log10(toneP/noiseP)
}

// The chain's clock only drives the carrier-scan interval; a synthetic one
// keeps the measurement deterministic.
func testClock(block int) time.Time {
	return time.Unix(0, 0).Add(time.Duration(block) * 20 * time.Millisecond)
}

// The question behind "there's still a lot of white noise": how much output SNR
// does narrowing the AM filter actually buy? Envelope-detected noise power
// scales with the bandwidth admitted, so this should improve as the filter
// tightens — right up until the filter starts eating the sidebands that carry
// the voice.
func TestAMFilterWidthVsNoise(t *testing.T) {
	// ~10 dB channel SNR in the wide channel: a weak-but-readable signal, which
	// is where hiss is actually a complaint.
	const noiseSigma = 0.25

	for _, halfBW := range []float64{5000, 4000, 3500, 3000, 2500, 2000} {
		snr := measureAMSNR(t, halfBW, noiseSigma, 0)
		t.Logf("half-bandwidth %5.0f Hz → output SNR %6.2f dB", halfBW, snr)
	}
}

// Same sweep against an offset carrier, the case the tracker exists for. A
// narrow filter must not start clipping the carrier it has centred.
func TestAMFilterWidthVsNoiseOffsetCarrier(t *testing.T) {
	const noiseSigma = 0.25

	for _, halfBW := range []float64{3500, 3000, 2500} {
		snr := measureAMSNR(t, halfBW, noiseSigma, -7500)
		t.Logf("offset carrier, half-bandwidth %5.0f Hz → output SNR %6.2f dB", halfBW, snr)
	}
}

// How output SNR tracks channel SNR. Envelope detection is non-coherent, so it
// degrades faster than linearly once the carrier stops dominating the noise —
// the classic AM threshold effect — and that is the regime a listener describes
// as hiss. Establishes what a better detector would have to beat.
func TestAMOutputSNRVsChannelSNR(t *testing.T) {
	for _, sigma := range []float64{0.05, 0.1, 0.25, 0.5, 1.0, 2.0} {
		// Carrier amplitude is 1 by construction, and noise power is 2*sigma^2
		// across the two components.
		channelSNR := 10 * math.Log10(1/(2*sigma*sigma))
		out := measureAMSNR(t, 3500, sigma, 0)
		t.Logf("sigma %.2f (carrier/noise %6.2f dB in the wide channel) → output SNR %6.2f dB",
			sigma, channelSNR, out)
	}
}

// noiseOnly builds a block with no carrier in it at all, i.e. dead air between
// transmissions.
func noiseOnly(n int, sigma float64, rng *rand.Rand) []complex128 {
	out := make([]complex128, n)
	for i := range out {
		out[i] = complex(rng.NormFloat64()*sigma, rng.NormFloat64()*sigma)
	}
	return out
}

// blockSNR is the 1 kHz tone against everything else in one block of audio.
func blockSNR(audio []float64) float64 {
	if len(audio) == 0 {
		return math.Inf(-1)
	}
	tone := goertzel(audio, amToneHz, amAudioRate) * 2 / float64(len(audio))
	rest := totalPower(audio) - tone
	if tone <= 0 || rest <= 0 {
		return math.Inf(-1)
	}
	return 10 * math.Log10(tone/rest)
}

// Two stations on one channel with carriers several kHz apart, which is what an
// offset-carrier airband channel is: the ground station transmits off the
// nominal frequency and the aircraft answering it transmits on. The fine filter
// is only ±3.5 kHz wide, so if it stays pointed where the last station was, the
// new one is outside it and what comes out is not speech.
//
// The tracker used to need two scans 200 ms apart to *agree* before it would
// move, and it wouldn't start counting until the first scan after the gate
// opened. Measured here, that cost the first 200 ms of the second station at
// output SNR between -5 and -16 dB — audible as a burst of mush over the
// opening syllables, on every handover, which on a busy sector is every other
// transmission.
func TestAMCarrierHandoverToANewStation(t *testing.T) {
	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	// Above the noise-only channel power below, so the gate really closes in the
	// gap; the handover is only interesting if the chain sees a new transmission.
	cfg.SquelchDBm = -20

	chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
	if err != nil {
		t.Fatal(err)
	}
	rng := rand.New(rand.NewSource(1))
	var phase, modPhase float64
	const sigma = 0.1

	block := 0
	feed := func(iq []complex128) ([]float64, bool) {
		out, _, open := chain.demodBlock(iq, float64(cfg.SquelchDBm), 125_500_000, testClock(block))
		block++
		return out, open
	}

	// A ground station 5 kHz off the nominal channel, long enough to lock on.
	for i := 0; i < 60; i++ {
		feed(amSignal(amBlockLen, &phase, &modPhase, -5000, sigma, 0.7, rng))
	}
	if off := chain.fineTune.OffsetHz(); math.Abs(off+5000) > 200 {
		t.Fatalf("tracker sits at %+.0f Hz, expected it to have found the carrier at -5000", off)
	}

	// Dead air, long enough for the hang timer to expire and the gate to shut.
	for i := 0; i < 50; i++ {
		if _, open := feed(noiseOnly(amBlockLen, sigma, rng)); i == 49 && open {
			t.Fatal("gate still open after a second of dead air")
		}
	}

	// An aircraft on the nominal channel answers.
	var worst = math.Inf(1)
	for i := 0; i < 15; i++ {
		out, open := feed(amSignal(amBlockLen, &phase, &modPhase, 0, sigma, 0.7, rng))
		if !open {
			t.Fatalf("block %d: gate shut on a full-strength carrier", i)
		}
		snr := blockSNR(out)
		if i <= 1 {
			// The block the gate opens on straddles the dead air before it, and
			// the one after still has the transition in its filter history.
			t.Logf("block %d (%3.0f ms, settling): output SNR %6.1f dB", i, float64(i)*20, snr)
			continue
		}
		t.Logf("block %d (%3.0f ms): output SNR %6.1f dB", i, float64(i)*20, snr)
		if snr < worst {
			worst = snr
		}
	}
	if worst < 10 {
		t.Errorf("worst output SNR in the first 300 ms of the new station was %.1f dB", worst)
	}
}

// scaledIQ applies a level and a tuner leakage term to a block, modelling a weak
// station seen through a real dongle. Every RTL-SDR leaks its LO into its own
// passband as a constant complex offset, and the simulator models it too; without
// it these measurements would flatter the receiver, because the whole hazard is
// that an on-channel carrier is indistinguishable from that leakage.
func scaledIQ(iq []complex128, level float64, leakage complex128) []complex128 {
	out := make([]complex128, len(iq))
	for i, s := range iq {
		out[i] = s*complex(level, 0) + leakage
	}
	return out
}

// amWeakCarrierChain runs the chain the way the pipeline does — subtract the DC
// estimate, then demodulate — over dead air, then optionally over a weak carrier
// held under the squelch, then over the same carrier with the gate open. It
// returns the worst output SNR once the chain has settled, and the DC estimate.
func amWeakCarrierChain(t *testing.T, shutBlocks int, shutDb float64) (worstSNR float64, dcMag float64) {
	t.Helper()
	const level = 0.15
	leakage := complex(0.02, -0.015)

	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
	if err != nil {
		t.Fatal(err)
	}
	rng := rand.New(rand.NewSource(5))
	var phase, modPhase float64
	block := 0
	feed := func(iq []complex128, thresh float64) ([]float64, float64, bool) {
		chain.dcBlock.Process(iq)
		out, pwr, open := chain.demodBlock(iq, thresh, 121_500_000, testClock(block))
		block++
		return out, pwr, open
	}
	carrier := func() []complex128 {
		return scaledIQ(amSignal(amBlockLen, &phase, &modPhase, 0, 0.02, 0.7, rng), level, leakage)
	}

	// Dead air first, with the gate shut, so the estimate learns the leakage and
	// nothing else.
	for i := 0; i < 150; i++ {
		feed(scaledIQ(noiseOnly(amBlockLen, 0.02, rng), level, leakage), shutDb)
	}
	if got := cmplx.Abs(chain.dcBlock.Offset()); math.Abs(got-cmplx.Abs(leakage)) > 0.1*cmplx.Abs(leakage) {
		t.Fatalf("priming on dead air estimated %.4f, want the leakage at %.4f", got, cmplx.Abs(leakage))
	}

	// The weak station transmits, still under the squelch.
	for i := 0; i < shutBlocks; i++ {
		if _, pwr, open := feed(carrier(), shutDb); open {
			t.Fatalf("gate open at %.1f dB with the threshold at %.1f", pwr, shutDb)
		}
	}
	dcMag = cmplx.Abs(chain.dcBlock.Offset())

	// The operator lowers the squelch to hear it.
	worstSNR = math.Inf(1)
	for i := 0; i < 40; i++ {
		out, _, open := feed(carrier(), -200)
		if !open {
			t.Fatalf("block %d: gate shut with the threshold at -200", i)
		}
		if i >= 20 {
			if snr := blockSNR(out); snr < worstSNR {
				worstSNR = snr
			}
		}
	}
	return worstSNR, dcMag
}

// A station too weak to open the squelch must not teach the receiver to cancel
// its own carrier.
//
// An AM carrier tuned dead on frequency sits at DC, which is exactly where the
// tuner's leakage sits, so the DC blocker cannot tell them apart — and it used to
// refine on any block with the gate shut. But the gate's threshold is wherever
// the listener wanted audio to start, not where the channel goes quiet, so every
// transmission below it was learned as leakage and then subtracted out of the
// next one. Measured here, that cost 57 dB of output SNR: with the carrier gone
// the envelope detector rectifies what is left, which doubles the pitch and is
// the "robotic voice" a listener reports. Refining only on blocks down at the
// channel's own noise floor (dsp.PowerFloor) is what fixes it.
func TestAMWeakCarrierSurvivesTheSquelch(t *testing.T) {
	// -10 dB is above the weak carrier's channel power, so the gate stays shut
	// over a station that is genuinely transmitting.
	const shutDb = -10

	control, _ := amWeakCarrierChain(t, 0, shutDb)
	after, dc := amWeakCarrierChain(t, 100, shutDb)
	t.Logf("output SNR %.1f dB after 2 s under the squelch, %.1f dB without it; DC estimate %.4f",
		after, control, dc)

	if after < 20 {
		t.Errorf("output SNR %.1f dB after the carrier sat under the squelch", after)
	}
	if dc > 0.05 {
		t.Errorf("DC estimate grew to %.4f, i.e. it absorbed the carrier", dc)
	}
}

// The bootstrap the priming window exists for, which the noise-floor test must
// not break: leakage is what inflates channel power, so an uncorrected receiver
// reads a dead channel as busy and holds the gate open. If refining needed a shut
// gate it would never start, and the receiver would sit there deaf.
func TestAMDCEstimateConvergesWithTheGateHeldOpen(t *testing.T) {
	leakage := complex(0.05, -0.04)
	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
	if err != nil {
		t.Fatal(err)
	}
	rng := rand.New(rand.NewSource(9))

	for i := 0; i < 150; i++ {
		iq := scaledIQ(noiseOnly(amBlockLen, 0.02, rng), 1, leakage)
		chain.dcBlock.Process(iq)
		// Threshold below anything, so the gate never shuts.
		if _, _, open := chain.demodBlock(iq, -200, 121_500_000, testClock(i)); !open {
			t.Fatalf("block %d: gate shut with the threshold at -200", i)
		}
	}
	got := chain.dcBlock.Offset()
	t.Logf("estimated %.4f%+.4fi against a leakage of %.4f%+.4fi",
		real(got), imag(got), real(leakage), imag(leakage))
	if cmplx.Abs(got-leakage) > 0.1*cmplx.Abs(leakage) {
		t.Errorf("estimate %v never converged on the leakage at %v", got, leakage)
	}
}

// twoToneAM modulates the carrier with two equal tones at once. Measuring the
// ratio between them at the output is the only honest way to see a shaping
// filter through an AGC: with a single tone the AGC simply normalises whatever
// the filter did and the effect vanishes from the measurement.
func twoToneAM(n int, phase, mod *float64, loHz, hiHz, noiseSigma float64, rng *rand.Rand) []complex128 {
	out := make([]complex128, n)
	for i := range out {
		*mod += 2 * math.Pi / amTestRate
		lo := math.Sin(*mod * loHz)
		hi := math.Sin(*mod * hiHz)
		env := 1 + 0.35*(lo+hi)
		re := env*math.Cos(*phase) + rng.NormFloat64()*noiseSigma
		im := env*math.Sin(*phase) + rng.NormFloat64()*noiseSigma
		out[i] = complex(re, im)
	}
	return out
}

// The presence lift has to reach the audio, apply to AM only, and land on the
// consonant band rather than the vowel body.
func TestAMPresenceLiftsConsonantsRelativeToVowels(t *testing.T) {
	const loHz, hiHz = 700.0, 2400.0

	ratio := func(presenceDb float64) float64 {
		cfg := config.DefaultConfig()
		cfg.SampleRate = amTestRate
		cfg.SquelchDBm = -200
		cfg.AMPresenceDb = presenceDb

		chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
		if err != nil {
			t.Fatal(err)
		}
		rng := rand.New(rand.NewSource(7))
		var phase, mod float64
		var audio []float64
		const blocks = 40
		for b := 0; b < blocks; b++ {
			iq := twoToneAM(amBlockLen, &phase, &mod, loHz, hiHz, 0.02, rng)
			out, _, open := chain.demodBlock(iq, float64(cfg.SquelchDBm), 125_500_000, testClock(b))
			if !open {
				t.Fatal("squelch closed with the threshold at -200 dBm")
			}
			if b >= blocks/2 {
				audio = append(audio, out...)
			}
		}
		lo := goertzel(audio, loHz, amAudioRate)
		hi := goertzel(audio, hiHz, amAudioRate)
		return 10 * math.Log10(hi/lo)
	}

	off := ratio(0)
	on := ratio(5)
	t.Logf("2400/700 Hz ratio: %.2f dB with presence off, %.2f dB on (lift %.2f dB)",
		off, on, on-off)

	if lift := on - off; lift < 2.0 || lift > 6.0 {
		t.Errorf("presence changed the consonant/vowel ratio by %.2f dB, want ~3-5", lift)
	}
}

// Filters added for the airband must not touch the other modes.
func TestPresenceIsAMOnly(t *testing.T) {
	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	for _, m := range []protocol.DemodMode{protocol.ModeNFM, protocol.ModeWFM} {
		chain, err := buildDSPChain(m, cfg, cfg.OpusBitrate)
		if err != nil {
			t.Fatal(err)
		}
		if chain.presence != nil {
			t.Errorf("%s built a presence filter", m)
		}
	}
}

// The carrier search window has to hold two conflicting requirements at once,
// and the numbers are close enough together that only a test keeps them honest:
// it must reach the ±7.5 kHz offset carriers a 25 kHz channel can be served by,
// and it must stop short of the 8.33 kHz neighbour that the same channel has in
// Europe, because the 25 kHz channels are a subset of the 8.33 grid.
func TestAirbandSearchWindowExcludesTheNeighbouringChannel(t *testing.T) {
	const (
		offsetCarrier = 7_500.0      // furthest legal offset-carrier transmitter
		spacing833    = 25_000.0 / 3 // 8.33 kHz grid step
	)
	for _, tc := range []struct {
		name   string
		freqHz uint64
		near   float64 // must be inside the window
		far    float64 // must be outside it
	}{
		{"25 kHz channel", 121_500_000, offsetCarrier, spacing833},
		// On the 8.33 grid there are no offset carriers, and the neighbours are
		// one step away in both directions.
		{"8.33 kHz channel", 121_505_000, 2_500, spacing833 / 2},
	} {
		got := airbandSearchHz(tc.freqHz)
		if got <= tc.near {
			t.Errorf("%s: window ±%.0f Hz cannot reach a carrier at %.0f Hz", tc.name, got, tc.near)
		}
		if got >= tc.far {
			t.Errorf("%s: window ±%.0f Hz reaches the neighbour at %.0f Hz", tc.name, got, tc.far)
		}
	}
	if airbandSearchHz(144_800_000) != 0 {
		t.Error("tracking should be disabled outside the airband")
	}
}

// channelPowerAt reports the power the squelch and S-meter read, in dB, for a
// station of fixed strength sitting carrierOffsetHz from the tuned channel.
// The gate is held open so the measurement is of the power reading itself.
func channelPowerAt(t *testing.T, tunedHz uint64, carrierOffsetHz float64) float64 {
	t.Helper()

	cfg := config.DefaultConfig()
	cfg.SampleRate = amTestRate
	cfg.SquelchDBm = -200

	chain, err := buildDSPChain(protocol.ModeAM, cfg, cfg.OpusBitrate)
	if err != nil {
		t.Fatal(err)
	}

	rng := rand.New(rand.NewSource(1))
	var phase, modPhase float64
	var powerDb float64

	// 40 blocks: filter history, the DC blocker and the carrier tracker all
	// settle well inside that, and the last block's reading is the settled one.
	const blocks = 40
	for b := 0; b < blocks; b++ {
		iq := amSignal(amBlockLen, &phase, &modPhase, carrierOffsetHz, 0.001, 0.7, rng)
		_, powerDb, _ = chain.demodBlock(iq, float64(cfg.SquelchDBm), tunedHz, testClock(b))
	}
	return powerDb
}

// The squelch and the S-meter read the wide 25 kHz channel, which on an 8.33
// channel is four neighbours wide. A station on the next 8.33 channel up is
// rejected by the wide filter by only a few dB, so it reads as signal here: the
// gate opens on a transmission the listener cannot hear, and what they get is
// AGC'd-up nothing. The narrow filter downstream already rejects it by 46 dB —
// the gate simply is not reading that stream.
func TestSquelchRejectsTheNeighbouring833Channel(t *testing.T) {
	const (
		tuned833   = 121_508_333 // an 8.33 channel: not a multiple of 25 kHz
		neighbour  = 25_000.0 / 3
		wantReject = 40.0
	)

	onChannel := channelPowerAt(t, tuned833, 0)
	adjacent := channelPowerAt(t, tuned833, neighbour)
	reject := onChannel - adjacent

	t.Logf("8.33 channel: on-channel %.1f dB, neighbour at +%.0f Hz %.1f dB, rejection %.1f dB",
		onChannel, neighbour, adjacent, reject)
	if reject < wantReject {
		t.Errorf("adjacent-channel rejection at the gate is %.1f dB, want at least %.1f dB — "+
			"the neighbouring channel opens the squelch", reject, wantReject)
	}
}
