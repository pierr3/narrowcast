package dsp

import "math"

// PowerFloor tracks the quietest channel power a receiver has seen recently and
// says whether the block in hand is down at that level.
//
// It exists because "the squelch is shut" is not the same question as "there is
// nothing on this channel", and one stage — IQDCBlocker — genuinely needs the
// second one. The gate's threshold is wherever the listener wanted audio to
// start, so a carrier a decibel under it is a real transmission that happens not
// to be worth hearing; anything learning from those blocks is learning from a
// signal. Measuring against the floor the channel actually reaches instead makes
// the test independent of where the slider sits.
//
// The floor is a minimum over a sliding window rather than a decaying tracker,
// for the same reason SpectralNR's noise estimate is: anything that eases upward
// while a signal is present is dragged up by a long transmission, and then reads
// the next weak carrier as quiet. A window of minima is dragged by nothing — it
// simply forgets, all at once, what it saw more than a window ago.
type PowerFloor struct {
	marginDb  float64
	subBlocks int

	// subMin is a ring of closed windows' minima; cur is the window in progress.
	// Until the first window closes, cur alone is the floor, so the tracker is
	// usable from the first block.
	subMin []float64
	cur    float64
	count  int
	idx    int
	filled int
}

// NewPowerFloor tracks the minimum over subWindows windows of subBlocks blocks
// each, and calls a block quiet when it is within marginDb of that minimum.
func NewPowerFloor(marginDb float64, subBlocks, subWindows int) *PowerFloor {
	if subBlocks < 1 {
		subBlocks = 1
	}
	if subWindows < 1 {
		subWindows = 1
	}
	f := &PowerFloor{
		marginDb:  marginDb,
		subBlocks: subBlocks,
		subMin:    make([]float64, subWindows),
	}
	f.Reset()
	return f
}

// Observe folds one block's channel power into the floor and reports whether the
// block is at it. The first block after a reset is always at the floor, since
// nothing quieter has been seen.
func (f *PowerFloor) Observe(db float64) bool {
	if db < f.cur {
		f.cur = db
	}
	quiet := db <= f.FloorDb()+f.marginDb

	f.count++
	if f.count >= f.subBlocks {
		f.subMin[f.idx] = f.cur
		f.idx = (f.idx + 1) % len(f.subMin)
		f.count = 0
		f.cur = math.Inf(1)
		if f.filled < len(f.subMin) {
			f.filled++
		}
	}
	return quiet
}

// FloorDb is the quietest power in the window, including the window in progress.
func (f *PowerFloor) FloorDb() float64 {
	best := f.cur
	for i := 0; i < f.filled; i++ {
		if v := f.subMin[i]; v < best {
			best = v
		}
	}
	return best
}

// Reset forgets everything. The floor belongs to the channel that was tuned.
func (f *PowerFloor) Reset() {
	for i := range f.subMin {
		f.subMin[i] = math.Inf(1)
	}
	f.cur = math.Inf(1)
	f.count, f.idx, f.filled = 0, 0, 0
}
