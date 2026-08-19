package dsp

import (
	"math"
	"testing"
)

// The first block has nothing to be compared against, so it has to count as the
// floor — otherwise nothing downstream would ever get to learn anything.
func TestPowerFloorStartsAtTheFirstBlock(t *testing.T) {
	f := NewPowerFloor(3, 10, 4)
	if !f.Observe(-40) {
		t.Error("first block was not treated as the floor")
	}
	if got := f.FloorDb(); got != -40 {
		t.Errorf("floor = %.1f, want -40", got)
	}
}

// The case this exists for: a carrier a few dB up from the noise is a signal,
// even when it is under the squelch and the gate is shut.
func TestPowerFloorRejectsACarrierAboveTheNoise(t *testing.T) {
	f := NewPowerFloor(3, 10, 4)
	for i := 0; i < 40; i++ {
		f.Observe(-60)
	}
	for _, tc := range []struct {
		db    float64
		quiet bool
	}{
		{-60, true},  // the floor itself
		{-58, true},  // within the margin: noise wanders
		{-55, false}, // 5 dB up: something is transmitting
		{-30, false},
	} {
		if got := f.Observe(tc.db); got != tc.quiet {
			t.Errorf("%.0f dB against a -60 dB floor: quiet = %v, want %v", tc.db, got, tc.quiet)
		}
	}
}

// A long transmission must not drag the floor up behind it, which is what a
// decaying tracker would do — and would then read the next weak carrier as quiet.
func TestPowerFloorIsNotDraggedUpByATransmission(t *testing.T) {
	f := NewPowerFloor(3, 50, 4)
	for i := 0; i < 100; i++ {
		f.Observe(-60)
	}
	for i := 0; i < 150; i++ { // 150 blocks of signal, over one sub-window
		f.Observe(-20)
	}
	if got := f.FloorDb(); got > -57 {
		t.Errorf("floor rose to %.1f dB during a transmission", got)
	}
	if f.Observe(-50) {
		t.Error("a carrier 10 dB over the floor was called quiet")
	}
}

// It has to forget, or a receiver whose noise floor has genuinely risen never
// sees a quiet block again.
func TestPowerFloorForgetsPastItsWindow(t *testing.T) {
	f := NewPowerFloor(3, 10, 4)
	f.Observe(-80) // one very quiet block, long ago
	for i := 0; i < 10*4+10; i++ {
		f.Observe(-50)
	}
	if got := f.FloorDb(); got < -55 {
		t.Errorf("floor is still %.1f dB, an old window it should have forgotten", got)
	}
	if !f.Observe(-50) {
		t.Error("the current noise floor is not being recognised as quiet")
	}
}

func TestPowerFloorResetForgetsEverything(t *testing.T) {
	f := NewPowerFloor(3, 10, 4)
	for i := 0; i < 40; i++ {
		f.Observe(-90)
	}
	f.Reset()
	if got := f.FloorDb(); !math.IsInf(got, 1) {
		t.Errorf("floor = %.1f after Reset, want +Inf", got)
	}
	if !f.Observe(-30) {
		t.Error("first block after Reset was not treated as the floor")
	}
}

func BenchmarkPowerFloor(b *testing.B) {
	f := NewPowerFloor(3, 250, 4)
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		f.Observe(float64(-60 + i%40))
	}
}
