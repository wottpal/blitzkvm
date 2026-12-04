package rig

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// makeQR draws a QR code of a text into a PNG, on a larger white canvas,
// as a screenshot of the pairing sheet has it.
const makeQR = `import AppKit
import CoreImage

let text = CommandLine.arguments[1]
let out = URL(fileURLWithPath: CommandLine.arguments[2])
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(Data(text.utf8), forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
let code = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 4, y: 4))
let canvas = CGRect(x: 0, y: 0, width: code.extent.width + 240, height: code.extent.height + 320)
let white = CIImage(color: .white).cropped(to: canvas)
let image = code.transformed(by: CGAffineTransform(translationX: 120, y: 200)).composited(over: white)
try NSBitmapImageRep(ciImage: image).representation(using: .png, properties: [:])!.write(to: out)
`

// TestReadQR: enroll --pairing-image reads the code from a picture of the
// QR code. Opt-in: it runs swift twice (no window opens).
func TestReadQR(t *testing.T) {
	optIn(t)
	if _, err := os.Stat("/usr/bin/swift"); err != nil {
		t.Skip("no swift on this Mac")
	}
	dir := t.TempDir()
	script, picture := filepath.Join(dir, "makeqr.swift"), filepath.Join(dir, "sheet.png")
	if err := os.WriteFile(script, []byte(makeQR), 0o600); err != nil {
		t.Fatal(err)
	}
	code := testInvite(t).String()
	if out, err := exec.Command("/usr/bin/swift", script, code, picture).CombinedOutput(); err != nil {
		t.Skipf("swift couldn't draw the QR code here: %v\n%s", err, out)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	got, err := ReadQR(ctx, picture)
	if err != nil || got != code {
		t.Fatalf("read %q (%v), want %q", got, err, code)
	}
	if _, err := ParseInvite(got); err != nil {
		t.Fatal(err)
	}
	// A picture without a code says so.
	if err := os.WriteFile(script, []byte("import Foundation\nprint(1)\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadQR(ctx, script); err == nil {
		t.Error("a file that is no picture was read")
	}
}
