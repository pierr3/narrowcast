package audio

import (
	"fmt"
	"math"
	"math/rand"
	"testing"

	"gopkg.in/hraban/opus.v2"
)

// tocKind decodes the Opus TOC byte's mode/bandwidth (RFC 6716 §3.1).
func tocKind(toc byte) string {
	cfg := int(toc >> 3)
	switch {
	case cfg < 4:
		return "SILK-NB"
	case cfg < 8:
		return "SILK-MB"
	case cfg < 12:
		return "SILK-WB"
	case cfg < 14:
		return "Hybrid-SWB"
	case cfg < 16:
		return "Hybrid-FB"
	case cfg < 20:
		return "CELT-NB"
	case cfg < 24:
		return "CELT-WB"
	case cfg < 28:
		return "CELT-SWB"
	default:
		return "CELT-FB"
	}
}

// atcVoice builds something closer to airband voice than the harmonic stack in
// speech(): a 400-3000 Hz band with drifting formants, a syllabic amplitude
// envelope, unvoiced bursts, and a noise floor 20 dB down.
func atcVoice(sampleRate, n int, seed int64) []float64 {
	rng := rand.New(rand.NewSource(seed))
	out := make([]float64, n)
	var ph [3]float64
	f0 := 130.0
	for i := range out {
		t := float64(i) / float64(sampleRate)
		// Syllables at ~4 Hz with hard gaps.
		env := 0.5 + 0.5*math.Sin(2*math.Pi*3.7*t)
		env *= env
		// Pitch drift.
		f := f0 * (1 + 0.05*math.Sin(2*math.Pi*1.3*t))
		formants := [3]float64{600, 1400, 2500}
		var v float64
		for k := range ph {
			ph[k] += 2 * math.Pi * f * float64(k+1) * 3 / float64(sampleRate)
			v += math.Sin(ph[k]) / float64(k+2)
			_ = formants
		}
		// Fricative energy in the consonant band during part of each syllable.
		fric := 0.0
		if math.Mod(t, 0.27) < 0.06 {
			fric = 0.3 * rng.NormFloat64()
		}
		out[i] = 0.35*env*v + fric*env + 0.01*rng.NormFloat64()
	}
	// Band-limit crudely to 400-3000 Hz with a 1-pole pair, as the chain does.
	hp := 0.0
	for i, s := range out {
		hp = 0.96*hp + 0.04*s
		out[i] = s - hp
	}
	lp := 0.0
	for i, s := range out {
		lp = 0.7*lp + 0.3*s
		out[i] = lp
	}
	return out
}

func encodeProbe(t *testing.T, app opus.Application, bitrate int, in []float64) {
	t.Helper()
	enc, err := opus.NewEncoder(16000, 1, app)
	if err != nil {
		t.Fatal(err)
	}
	must := func(e error) {
		if e != nil {
			t.Fatal(e)
		}
	}
	must(enc.SetBitrate(bitrate))
	must(enc.SetComplexity(5))
	must(enc.SetInBandFEC(true))
	must(enc.SetPacketLossPerc(10))

	dec, err := opus.NewDecoder(16000, 1)
	if err != nil {
		t.Fatal(err)
	}

	frame := 320
	kinds := map[string]int{}
	var sigE, errE float64
	pcm := make([]int16, frame)
	dst := make([]byte, 1024)
	outPCM := make([]int16, frame)
	var totalBytes int
	// Skip the first 10 frames: encoder/decoder warm-up and the 2.5-frame
	// SILK lookahead make them unrepresentative.
	for f := 0; f*frame+frame <= len(in); f++ {
		for i := 0; i < frame; i++ {
			pcm[i] = int16(math.Max(-1, math.Min(1, in[f*frame+i])) * 32767)
		}
		n, err := enc.Encode(pcm, dst)
		must(err)
		totalBytes += n
		kinds[tocKind(dst[0])]++
		_, err = dec.Decode(dst[:n], outPCM)
		must(err)
		if f < 10 {
			continue
		}
		for i := 0; i < frame; i++ {
			s := float64(pcm[i])
			e := s - float64(outPCM[i])
			sigE += s * s
			errE += e * e
		}
	}
	frames := len(in) / frame
	t.Logf("app=%v bitrate=%d  SNR=%.1f dB  actual=%.0f kbps  modes=%v",
		app, bitrate, 10*math.Log10(sigE/errE), float64(totalBytes)*8/(float64(frames)*0.020)/1000, kinds)
}

func TestProbeOpusApplicationModes(t *testing.T) {
	in := atcVoice(16000, 16000*6, 7)
	var peak float64
	for _, v := range in {
		if math.Abs(v) > peak {
			peak = math.Abs(v)
		}
	}
	t.Logf("input peak %.2f", peak)
	for _, br := range []int{16000, 24000, 32000} {
		for _, app := range []opus.Application{opus.AppAudio, opus.AppVoIP} {
			encodeProbe(t, app, br, in)
		}
	}
	fmt.Println()
}
