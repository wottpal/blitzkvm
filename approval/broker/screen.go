package broker

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

const (
	// screenWidth is how wide a screen travels at most: about what an
	// approver shows.
	screenWidth = 640
	// screenMargin stays free in a screen's frame, for what a receiver may
	// count on top of the message.
	screenMargin = 1 << 10
)

// screenFrame is the length of the longest message that carries a screen
// whose JPEG has n bytes: the JPEG is base64 inside the sealed message, and
// the box is base64 again in the frame. The longest frame is the "send" to
// the relay; the "box" messages a direct approver and the relay's approvers
// get are shorter.
func screenFrame(n int) int {
	// The sealed message with every field as long as it gets.
	env := wire.Envelope{Type: "screen", Key: strings.Repeat("0", 24), Sig: make([]byte, 64)}
	env.Payload, _ = json.Marshal(wire.Screen{V: 1, Request: strings.Repeat("0", 32), Taken: math.MaxInt64,
		SHA256: make([]byte, sha256.Size)})
	message, _ := json.Marshal(map[string]any{"op": "screen", "screen": &env, "jpeg": wire.Bytes(nil)})
	frame, _ := json.Marshal(map[string]any{"op": "send", "to": strings.Repeat("0", 24), "box": wire.Bytes(nil)})
	return len(frame) + wire.B64.EncodedLen(wire.BoxOverhead+len(message)+wire.B64.EncodedLen(n))
}

// screenBudget is the largest JPEG whose frame fits the message limit of
// every receiver (an approver's WebSocket, the relay's messages and POST
// bodies: 64 KiB each), with screenMargin to spare. wire.MaxScreen stays
// what a verifier accepts: brokers before this one sent up to it, and a
// JPEG over about 36 KB then failed the receive of every Mac it reached.
var screenBudget = sort.Search(wire.MaxScreen, func(n int) bool { return screenFrame(n+1) > maxMessage-screenMargin })

// screenQualities are the JPEG qualities EncodeScreen tries, best first,
// each with the least its JPEG is of the first one's (screens measured 0.83
// to 0.86, 0.70 to 0.75 and 0.59 to 0.66, a soft picture 0.67 at the
// second): a quality that can't fit isn't tried, since an encode costs the
// JetKVM's core a moment. Below the last one small text smears; a smaller
// picture reads better.
var screenQualities = []struct {
	quality int
	atLeast float64
}{{70, 1}, {55, 0.62}, {40, 0.5}, {30, 0.4}}

// EncodeScreen makes a screen's JPEG, small enough for its frame
// (screenBudget): at most screenWidth wide, then at lower qualities, then
// as much smaller as the last try was too large (a screen of dense text
// compresses worst), so the picture keeps the pixels the frame can carry.
func EncodeScreen(img *image.YCbCr) ([]byte, error) {
	data, _, _, err := encodeScreen(img, screenBudget)
	return data, err
}

func encodeScreen(img *image.YCbCr, budget int) (data []byte, size image.Point, quality int, err error) {
	if w, h := img.Rect.Dx(), img.Rect.Dy(); w > screenWidth {
		img = shrink(img, screenWidth, max(1, int(int64(h)*screenWidth/int64(w))))
	}
	var buf bytes.Buffer
	encode := func(m *image.YCbCr, q int) (int, error) {
		buf.Reset()
		err := jpeg.Encode(&buf, m, &jpeg.Options{Quality: q})
		return buf.Len(), err
	}
	last := screenQualities[len(screenQualities)-1].quality
	n, first := 0, 0
	for i, q := range screenQualities {
		// The last one is always tried: its size says how much smaller.
		if float64(first)*q.atLeast > float64(budget) && q.quality != last {
			continue
		}
		if n, err = encode(img, q.quality); err != nil {
			return nil, image.Point{}, 0, err
		}
		if n <= budget {
			return buf.Bytes(), img.Rect.Size(), q.quality, nil
		}
		if i == 0 {
			first = n
		}
	}
	// Smaller, at the last quality (a better one can't fit a size picked
	// for it), always from the full picture. A JPEG shrinks faster than its
	// pixels, as fine detail goes first (text: bytes go with pixels to the
	// power 1.5, noise 1.8): the step is how much it was too large to the
	// power 0.33, and a little more.
	step := func(n int) float64 { return math.Pow(float64(budget)/float64(n), 0.33) * 0.98 }
	scaled := func(scale float64) *image.YCbCr {
		return shrink(img, int(float64(img.Rect.Dx())*scale), int(float64(img.Rect.Dy())*scale))
	}
	scale := 1.0
	var fit *image.YCbCr
	for n > budget {
		scale *= min(max(step(n), 0.5), 0.95)
		if float64(img.Rect.Dx())*scale < 32 || float64(img.Rect.Dy())*scale < 8 {
			return nil, image.Point{}, 0, errors.New("the screen doesn't fit")
		}
		fit = scaled(scale)
		if n, err = encode(fit, last); err != nil {
			return nil, image.Point{}, 0, err
		}
	}
	data, size = append([]byte(nil), buf.Bytes()...), fit.Rect.Size()
	// The guess may leave room: once more, as much larger as that.
	if up := scale * step(n); n < budget*9/10 && up < 1 {
		larger := scaled(up)
		if n, err = encode(larger, last); err == nil && n <= budget {
			data, size = buf.Bytes(), larger.Rect.Size()
		}
	}
	return data, size, last, nil
}

// ScreenFromYUYV turns a captured YUYV frame (4:2:2, limited range, as HDMI
// bridges send it) into full-range YCbCr, as JPEG has it.
func ScreenFromYUYV(width, height int, yuyv []byte) (*image.YCbCr, error) {
	if width < 2 || height < 1 || width%2 != 0 || len(yuyv) < width*height*2 {
		return nil, fmt.Errorf("frame %dx%d with %d bytes", width, height, len(yuyv))
	}
	var luma, chroma [256]uint8
	for i := range 256 {
		luma[i] = uint8(min(max(math.Round(float64(i-16)*255/219), 0), 255))
		chroma[i] = uint8(min(max(math.Round(float64(i-128)*255/224)+128, 0), 255))
	}
	img := image.NewYCbCr(image.Rect(0, 0, width, height), image.YCbCrSubsampleRatio422)
	for y := range height {
		row := yuyv[y*width*2:]
		for x := 0; x < width; x += 2 {
			p := row[x*2:]
			img.Y[y*img.YStride+x] = luma[p[0]]
			img.Y[y*img.YStride+x+1] = luma[p[2]]
			img.Cb[y*img.CStride+x/2] = chroma[p[1]]
			img.Cr[y*img.CStride+x/2] = chroma[p[3]]
		}
	}
	return img, nil
}

// cover is, for one output sample, the first input sample it covers and
// each covered sample's weight (256 for a whole one).
type cover struct {
	first   int
	weights []int64
}

// covers splits in input samples evenly over out output samples.
func covers(in, out int) []cover {
	c := make([]cover, out)
	for i := range c {
		lo, hi := int64(i)*int64(in)*256/int64(out), int64(i+1)*int64(in)*256/int64(out)
		first, last := lo/256, (hi-1)/256
		c[i].first = int(first)
		for j := first; j <= last; j++ {
			c[i].weights = append(c[i].weights, min(hi, (j+1)*256)-max(lo, j*256))
		}
	}
	return c
}

// shrink scales a picture (whose bounds start at 0,0) down to w×h, each
// sample the mean of the area it covers.
func shrink(src *image.YCbCr, w, h int) *image.YCbCr {
	r := src.Rect
	dst := image.NewYCbCr(image.Rect(0, 0, max(1, w), max(1, h)), src.SubsampleRatio)
	plane := func(d []byte, dStride, dw, dh int, s []byte, sStride, sw, sh int) {
		xs, ys := covers(sw, dw), covers(sh, dh)
		for y, cy := range ys {
			for x, cx := range xs {
				var sum, total int64
				for i, wy := range cy.weights {
					row := s[(cy.first+i)*sStride+cx.first:]
					for j, wx := range cx.weights {
						sum += int64(row[j]) * wx * wy
						total += wx * wy
					}
				}
				d[y*dStride+x] = byte((sum + total/2) / total)
			}
		}
	}
	plane(dst.Y, dst.YStride, dst.Rect.Dx(), dst.Rect.Dy(), src.Y, src.YStride, r.Dx(), r.Dy())
	// Chroma planes are CStride wide (NewYCbCr makes them so).
	dRows, sRows := len(dst.Cb)/max(1, dst.CStride), len(src.Cb)/max(1, src.CStride)
	plane(dst.Cb, dst.CStride, dst.CStride, dRows, src.Cb, src.CStride, src.CStride, sRows)
	plane(dst.Cr, dst.CStride, dst.CStride, dRows, src.Cr, src.CStride, src.CStride, sRows)
	return dst
}

// takeScreen takes a picture of the target's screen for a new request and
// sends it to every approver, after the request and without a push (the
// iPhone app fetches it with the request). One grab at a time: a request
// that comes while one runs goes without.
func (b *Broker) takeScreen(id, kind string) {
	started := time.Now()
	none := func(format string, args ...any) {
		ms := since(started)
		b.trace(Event{ID: id, Kind: kind, State: "pending", Step: "no-screen", Ms: ms,
			Detail: fmt.Sprintf("reason=%q in %dms", fmt.Sprintf(format, args...), ms)})
	}
	if b.cfg.Screen == nil {
		none("this device takes none")
		return
	}
	select {
	case b.screening <- struct{}{}:
		defer func() { <-b.screening }()
	default:
		none("another request's is being taken")
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), screenTimeout)
	defer cancel()
	picture, err := b.cfg.Screen(ctx)
	switch {
	case err != nil:
		none("%s", clip(err.Error(), noteSize))
		return
	case len(picture) == 0:
		none("the capture gave no picture")
		return
	case len(picture) > screenBudget:
		// Its frame would be over a receiver's message limit: a Mac's
		// socket fails on it and reconnects, to get it again.
		none("its JPEG has %d bytes, more than the %d a frame carries", len(picture), screenBudget)
		return
	}
	sum := sha256.Sum256(picture)
	env, err := wire.Sign(b.key, "screen", wire.Screen{V: 1, Request: id, Taken: b.cfg.Now().Unix(), SHA256: sum[:]})
	if err != nil {
		none("signing it failed: %v", err)
		return
	}
	msg := map[string]any{"op": "screen", "screen": env, "jpeg": wire.Bytes(picture)}
	b.mu.Lock()
	p := b.pending[id]
	if p == nil || p.state != "pending" {
		b.mu.Unlock()
		none("the request was answered before it was taken")
		return
	}
	p.screen = msg
	var ids []string
	if b.roster != nil {
		for _, a := range b.roster.Approvers {
			ids = append(ids, a.ID)
		}
	}
	b.mu.Unlock()
	taken := since(started)
	var sent tally
	for _, a := range ids {
		sent.add(b.deliver(a, msg, nil, false))
	}
	size := "?"
	if cfg, err := jpeg.DecodeConfig(bytes.NewReader(picture)); err == nil {
		size = fmt.Sprintf("%dx%d", cfg.Width, cfg.Height)
	}
	b.trace(Event{ID: id, Kind: kind, State: "pending", Step: "screen", Ms: taken,
		Detail: fmt.Sprintf("bytes=%d size=%s in %dms approvers=%s", len(picture), size, taken, sent)})
}
