package rig

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"math"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// Mark is something drawn on the marked copy of a request's picture, in
// the remote display's points (as the request's evidence gives them).
type Mark struct {
	// Kind is "window" (X, Y, W, H: its rectangle) or "click" (X, Y).
	Kind  string  `json:"kind"`
	Label string  `json:"label"`
	Color string  `json:"color"`
	X     float64 `json:"x"`
	Y     float64 `json:"y"`
	W     float64 `json:"w,omitempty"`
	H     float64 `json:"h,omitempty"`
}

// Where the remote side clicks in 1Password's prompt. These mirror
// RemoteCore's OnePassword.buttonInsets and focusSpots (Facts.swift); a
// test fails when they differ.
var (
	// The Authorize button, from the window's bottom right: with a
	// one-line requester, then with two lines.
	buttonInsets = [][2]float64{{77, 61}, {77, 40}}
	// The locked prompt: its title (from the top), then its password
	// field (from the bottom), both at half the width.
	focusTitleTop        = 44.0
	focusFieldBottom     = 100.0
	lockedPromptHeight   = 402.0
	unlockedPromptHeight = 346.0
)

// marksFor are the marks for a request: its window, and for a 1Password
// prompt the places the remote side would click.
func marksFor(ask *wire.Ask) []Mark {
	ev := ask.Evidence
	if ev == nil || ev.Window == nil || ev.Display == nil {
		return nil
	}
	w := ev.Window
	marks := []Mark{{Kind: "window", Label: "window as reported", Color: "#ffd60a", X: w.X, Y: w.Y, W: w.W, H: w.H}}
	if ask.Kind != wire.KindOnePassword {
		return marks
	}
	// Locked by the nearer height, as the remote side decides it.
	if math.Abs(w.H-lockedPromptHeight) < math.Abs(w.H-unlockedPromptHeight) || ask.Secret == wire.SecretOnePassword {
		marks = append(marks,
			Mark{Kind: "click", Label: "click 1: the title (gives the prompt the keyboard)", Color: "#32d7ff", X: w.X + w.W/2, Y: w.Y + focusTitleTop},
			Mark{Kind: "click", Label: "click 2: the password field", Color: "#7d7aff", X: w.X + w.W/2, Y: w.Y + w.H - focusFieldBottom})
	}
	return append(marks,
		Mark{Kind: "click", Label: "Authorize, one-line requester (77, 61 from the bottom right)", Color: "#ff375f",
			X: w.X + w.W - buttonInsets[0][0], Y: w.Y + w.H - buttonInsets[0][1]},
		Mark{Kind: "click", Label: "Authorize, two-line requester (77, 40 from the bottom right)", Color: "#ff9f0a",
			X: w.X + w.W - buttonInsets[1][0], Y: w.Y + w.H - buttonInsets[1][1]})
}

func parseColor(hex string) color.RGBA {
	var c [3]uint8
	if len(hex) == 7 {
		for i := range 3 {
			for _, ch := range hex[1+2*i : 3+2*i] {
				v := uint8(0)
				switch {
				case ch >= '0' && ch <= '9':
					v = uint8(ch - '0')
				case ch >= 'a' && ch <= 'f':
					v = uint8(ch-'a') + 10
				}
				c[i] = c[i]<<4 | v
			}
		}
	}
	return color.RGBA{c[0], c[1], c[2], 255}
}

// annotate draws the marks on a copy of the picture, twice its size so
// that thin outlines stay readable. The picture shows the display whole,
// so points scale by picture size over display size.
func annotate(picture []byte, display wire.Size, marks []Mark) ([]byte, error) {
	if display.W <= 0 || display.H <= 0 {
		return nil, errors.New("no display size")
	}
	src, err := jpeg.Decode(bytes.NewReader(picture))
	if err != nil {
		return nil, err
	}
	const k = 2
	b := src.Bounds()
	dst := image.NewRGBA(image.Rect(0, 0, b.Dx()*k, b.Dy()*k))
	for y := range dst.Rect.Dy() {
		for x := range dst.Rect.Dx() {
			dst.Set(x, y, src.At(b.Min.X+x/k, b.Min.Y+y/k))
		}
	}
	sx, sy := float64(dst.Rect.Dx())/display.W, float64(dst.Rect.Dy())/display.H
	halo := color.RGBA{0, 0, 0, 255}
	for _, m := range marks {
		c := parseColor(m.Color)
		switch m.Kind {
		case "window":
			r := image.Rect(int(math.Round(m.X*sx)), int(math.Round(m.Y*sy)), int(math.Round((m.X+m.W)*sx)), int(math.Round((m.Y+m.H)*sy)))
			outline(dst, r.Inset(-1), 1, halo)
			outline(dst, r, 2, c)
			outline(dst, r.Inset(2), 1, halo)
		case "click":
			cx, cy := m.X*sx, m.Y*sy
			ring(dst, cx, cy, 6.5, 10, halo)
			ring(dst, cx, cy, 7.5, 9, c)
			ring(dst, cx, cy, 0, 2.5, halo)
			ring(dst, cx, cy, 0, 1.5, c)
		}
	}
	var out bytes.Buffer
	if err := jpeg.Encode(&out, dst, &jpeg.Options{Quality: 90}); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// outline draws a rectangle's border, t pixels wide, inside r.
func outline(dst *image.RGBA, r image.Rectangle, t int, c color.RGBA) {
	u := image.NewUniform(c)
	for _, side := range []image.Rectangle{
		image.Rect(r.Min.X, r.Min.Y, r.Max.X, r.Min.Y+t), image.Rect(r.Min.X, r.Max.Y-t, r.Max.X, r.Max.Y),
		image.Rect(r.Min.X, r.Min.Y, r.Min.X+t, r.Max.Y), image.Rect(r.Max.X-t, r.Min.Y, r.Max.X, r.Max.Y)} {
		draw.Draw(dst, side.Intersect(dst.Rect), u, image.Point{}, draw.Src)
	}
}

// ring fills the pixels whose distance from the center is within [inner, outer].
func ring(dst *image.RGBA, cx, cy, inner, outer float64, c color.RGBA) {
	for y := int(cy - outer - 1); y <= int(cy+outer+1); y++ {
		for x := int(cx - outer - 1); x <= int(cx+outer+1); x++ {
			d := math.Hypot(float64(x)+0.5-cx, float64(y)+0.5-cy)
			if d >= inner && d <= outer && image.Pt(x, y).In(dst.Rect) {
				dst.SetRGBA(x, y, c)
			}
		}
	}
}
