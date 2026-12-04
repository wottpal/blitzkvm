package broker

// S1: a screen's frame must fit every receiver's 64 KiB message limit (a
// Mac's WebSocket, the relay). Each test failed while EncodeScreen aimed at
// wire.MaxScreen, 64 KiB of JPEG, whose frame is 117 KiB.

import (
	"bytes"
	"context"
	"image"
	"image/jpeg"
	"math/rand"
	"sync"
	"testing"

	"github.com/wottpal/blitzkvm/approval/wire"
)

var screenSizes = []image.Point{{640, 360}, {640, 480}, {1280, 720}, {1920, 1080}, {2448, 1024}, {2560, 1440}, {3008, 1268}, {3840, 2160}}

// noise is the picture that compresses worst.
func noise(size image.Point) *image.YCbCr {
	img := image.NewYCbCr(image.Rectangle{Max: size}, image.YCbCrSubsampleRatio422)
	rng := rand.New(rand.NewSource(1))
	rng.Read(img.Y)
	rng.Read(img.Cb)
	rng.Read(img.Cr)
	return img
}

// hexGlyphs are 0-9 and A-F in a 5×7 font, a row per byte (0x10 leftmost).
var hexGlyphs = [16][7]byte{
	{0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E}, {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E},
	{0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F}, {0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E},
	{0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02}, {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E},
	{0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E}, {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08},
	{0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E}, {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C},
	{0x0E, 0x11, 0x11, 0x11, 0x1F, 0x11, 0x11}, {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E},
	{0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E}, {0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C},
	{0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F}, {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10},
}

// denseText is a screen full of the smallest text there is: a hex dump in
// black 5×7 glyphs at a 6×10 pitch on white, edge to edge (at 640 pixels
// 106 columns and 36 or 48 lines), with a colored sidebar and title bar.
// On a larger screen the glyphs are larger by as much, as text is.
func denseText(size image.Point) *image.YCbCr {
	img := image.NewYCbCr(image.Rectangle{Max: size}, image.YCbCrSubsampleRatio422)
	for i := range img.Y {
		img.Y[i] = 235
	}
	for i := range img.Cb {
		img.Cb[i], img.Cr[i] = 128, 128
	}
	rng := rand.New(rand.NewSource(2))
	dot := max(1, size.X/640)
	for row := 0; (row+1)*10*dot <= size.Y; row++ {
		for col := 0; (col+1)*6*dot <= size.X; col++ {
			if col%3 == 2 {
				continue // "4F 2A 9C ..."
			}
			glyph := hexGlyphs[rng.Intn(16)]
			for gy := 0; gy < 7; gy++ {
				for gx := 0; gx < 5; gx++ {
					if glyph[gy]>>(4-gx)&1 == 0 {
						continue
					}
					for dy := 0; dy < dot; dy++ {
						for dx := 0; dx < dot; dx++ {
							img.Y[(row*10*dot+(gy+1)*dot+dy)*img.YStride+col*6*dot+gx*dot+dx] = 20
						}
					}
				}
			}
		}
	}
	for y := 0; y < size.Y; y++ {
		for x := 0; x < size.X/2; x++ {
			if y < size.Y/20 || x < size.X/16 {
				img.Cb[y*img.CStride+x], img.Cr[y*img.CStride+x] = 170, 100
			}
		}
	}
	return img
}

// desktop is a screen as it usually is: a wallpaper (a gradient), and a
// window whose text, as dense as denseText's, covers a quarter of it.
func desktop(size image.Point) *image.YCbCr {
	img := image.NewYCbCr(image.Rectangle{Max: size}, image.YCbCrSubsampleRatio422)
	for y := 0; y < size.Y; y++ {
		for x := 0; x < size.X; x++ {
			img.Y[y*img.YStride+x] = byte(60 + 120*(x+y)/(size.X+size.Y))
		}
		for x := 0; x < img.CStride; x++ {
			img.Cb[y*img.CStride+x], img.Cr[y*img.CStride+x] = byte(140+30*y/size.Y), byte(110+20*2*x/size.X)
		}
	}
	text := denseText(size)
	for y := size.Y / 4; y < size.Y*3/4; y++ {
		copy(img.Y[y*img.YStride+size.X/4:y*img.YStride+size.X*3/4], text.Y[y*text.YStride+size.X/4:])
		copy(img.Cb[y*img.CStride+size.X/8:y*img.CStride+size.X*3/8], text.Cb[y*text.CStride+size.X/8:])
		copy(img.Cr[y*img.CStride+size.X/8:y*img.CStride+size.X*3/8], text.Cr[y*text.CStride+size.X/8:])
	}
	return img
}

// frameRecorder keeps the longest message the broker wrote to a connection.
type frameRecorder struct {
	mu      sync.Mutex
	longest int
}

func (r *frameRecorder) saw(data []byte) {
	r.mu.Lock()
	r.longest = max(r.longest, len(data))
	r.mu.Unlock()
}

// screenFrames runs one request with picture as its screen through a broker
// with a Mac on a direct socket and a relay, and returns the lengths of the
// frames that carried the screen: the Mac's "box" message, the "send" to the
// relay, and the "box" message the relay makes of it for its approvers.
func screenFrames(t *testing.T, picture []byte) (direct, send, relayed int, sent bool) {
	h, relay := newRelayHarness(t)
	h.b.cfg.Screen = func(context.Context) ([]byte, error) { return picture, nil }
	var toMac frameRecorder
	h.wrap = func(c Conn) Conn { return hookConn{c, toMac.saw} }
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, err := h.connectDaemon(h.target)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	d.read()
	mac.next("request")
	if line := h.log.wait("req "+id, "screen"); bytes.Contains([]byte(line), []byte("no-screen")) {
		return 0, 0, 0, false
	}
	// The Mac verifies what it got: the frame is whole.
	m := mac.next("screen")
	if _, err := wire.VerifyScreen(&h.roster, envFrom(t, m["screen"]), decodeBytes(m["jpeg"])); err != nil {
		t.Fatalf("the Mac's screen: %v", err)
	}
	isScreen := func(m map[string]any) bool { return m["op"] == "screen" }
	relay.wait("screen for the iPhone", h.phone, isScreen)
	relay.mu.Lock()
	defer relay.mu.Unlock()
	for _, s := range relay.sends {
		if s.msg != nil && isScreen(s.msg) {
			send = max(send, s.bytes)
			// The relay writes the same box to an approver's socket as
			// {"op":"box","box":…} (relay/src/messages.ts).
			relayed = max(relayed, s.bytes-len(`{"box":"","op":"send","to":""}`)-len(s.to)+len(`{"op":"box","box":""}`))
		}
	}
	toMac.mu.Lock()
	defer toMac.mu.Unlock()
	return toMac.longest, send, relayed, true
}

func TestScreenFrameFitsEveryReceiver(t *testing.T) {
	t.Logf("budget: a JPEG of at most %d bytes (wire.MaxScreen %d), for frames of at most %d", screenBudget, wire.MaxScreen, maxMessage)
	if screenFrame(screenBudget) > maxMessage-screenMargin || screenFrame(screenBudget+1) <= maxMessage-screenMargin {
		t.Fatalf("the budget isn't the largest JPEG that fits: frames of %d and %d bytes", screenFrame(screenBudget), screenFrame(screenBudget+1))
	}
	// The largest picture the broker sends, as the real frames carry it:
	// the formula holds and each frame fits.
	largest := bytes.Repeat([]byte{0xA5}, screenBudget)
	direct, send, relayed, sent := screenFrames(t, largest)
	t.Logf("a %d-byte JPEG: %d bytes to a direct approver, %d to the relay, %d from the relay to an approver", len(largest), direct, send, relayed)
	if !sent {
		t.Fatal("a picture within the budget wasn't sent")
	}
	if send > screenFrame(len(largest)) {
		t.Fatalf("the relay's frame has %d bytes, the formula says at most %d", send, screenFrame(len(largest)))
	}
	for name, n := range map[string]int{"a direct approver's": direct, "the relay's": send, "a relayed approver's": relayed} {
		if n == 0 || n > maxMessage-screenMargin {
			t.Fatalf("%s frame has %d bytes, more than %d", name, n, maxMessage-screenMargin)
		}
	}
	// One byte more is never sent: its frame could be over a receiver's limit.
	if _, _, _, sent := screenFrames(t, append(largest, 0)); sent {
		t.Fatal("a picture over the budget was sent")
	}
}

func TestEncodeScreenFitsTheFrameAtEverySize(t *testing.T) {
	for _, tc := range []struct {
		name string
		make func(image.Point) *image.YCbCr
		// What stays of the 640 pixels at least: all of a usual screen; of
		// one that is small text or noise all over, what the frame carries
		// at the lowest quality (the frame holds about 36 KB of JPEG).
		minWidth int
	}{{"noise", noise, 400}, {"dense text", denseText, 400}, {"desktop", desktop, screenWidth}} {
		for _, size := range screenSizes {
			data, got, quality, err := encodeScreen(tc.make(size), screenBudget)
			if err != nil {
				t.Fatalf("%s %v: %v", tc.name, size, err)
			}
			t.Logf("%-10s %4dx%-4d -> %3dx%-3d quality %d, %5d bytes, frame %5d", tc.name, size.X, size.Y, got.X, got.Y, quality, len(data), screenFrame(len(data)))
			if len(data) > screenBudget || screenFrame(len(data)) > maxMessage-screenMargin {
				t.Errorf("%s %v: %d bytes, a frame of %d", tc.name, size, len(data), screenFrame(len(data)))
			}
			decoded, err := jpeg.DecodeConfig(bytes.NewReader(data))
			if err != nil || decoded.Width != got.X || decoded.Height != got.Y {
				t.Errorf("%s %v: decodes as %dx%d: %v", tc.name, size, decoded.Width, decoded.Height, err)
			}
			if got.X > screenWidth || got.X < tc.minWidth || got.X*size.Y/size.X-got.Y > 1 || got.Y-got.X*size.Y/size.X > 1 {
				t.Errorf("%s %v: became %v", tc.name, size, got)
			}
		}
	}
	// Through the broker, the worst case at the largest size: a real frame.
	data, err := EncodeScreen(noise(image.Point{3840, 2160}))
	if err != nil {
		t.Fatal(err)
	}
	direct, send, relayed, sent := screenFrames(t, data)
	if !sent || max(direct, send, relayed) > maxMessage-screenMargin {
		t.Fatalf("noise at 3840x2160: sent %v, frames of %d, %d and %d bytes", sent, direct, send, relayed)
	}
}

// shrink keeps a picture's content: flat areas stay flat, and a picture of
// two halves keeps its edge in place.
func TestShrink(t *testing.T) {
	src := image.NewYCbCr(image.Rect(0, 0, 640, 480), image.YCbCrSubsampleRatio422)
	for y := 0; y < 480; y++ {
		for x := 0; x < 640; x++ {
			if x >= 320 {
				src.Y[y*src.YStride+x] = 200
			}
		}
	}
	for i := range src.Cb {
		src.Cb[i], src.Cr[i] = 90, 160
	}
	dst := shrink(src, 480, 360)
	if dst.Rect.Dx() != 480 || dst.Rect.Dy() != 360 || dst.SubsampleRatio != src.SubsampleRatio {
		t.Fatalf("shrunk to %v %v", dst.Rect, dst.SubsampleRatio)
	}
	for y := 0; y < 360; y++ {
		for x := 0; x < 480; x++ {
			want := byte(0)
			if x >= 240 {
				want = 200
			}
			if got := dst.Y[y*dst.YStride+x]; got != want {
				t.Fatalf("luma at %d,%d is %d, want %d", x, y, got, want)
			}
		}
	}
	for i := range dst.Cb {
		if dst.Cb[i] != 90 || dst.Cr[i] != 160 {
			t.Fatalf("chroma %d is %d,%d", i, dst.Cb[i], dst.Cr[i])
		}
	}
	// A mean: one white pixel in four makes a quarter.
	small := image.NewYCbCr(image.Rect(0, 0, 4, 2), image.YCbCrSubsampleRatio422)
	small.Y[0] = 255
	if got := shrink(small, 2, 1).Y[0]; got != 64 {
		t.Fatalf("mean of 255,0,0,0 is %d", got)
	}
}
