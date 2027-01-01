# openh264-go (vendored)

Go bindings for OpenH264 (an H.264 encoder and decoder) with static libraries, so nothing has to be installed. The emulator and the tests use them (`pkg/emulator`, `pkg/video/openh264`), the app never does.

- **Upstream:** [Azunyan1111/openh264-go](https://github.com/Azunyan1111/openh264-go) v0.2.0, based on [pion/mediadevices](https://github.com/pion/mediadevices). A `replace` in the root [`go.mod`](../../go.mod) points at this copy.
- **Why a copy:** its linker settings for Windows are patched.
- **Needs:** cgo and a C++ compiler. Libraries for Linux (amd64, arm64, armv7), macOS (amd64, arm64) and Windows (amd64) are in `lib/`. `-tags dynamic` links the system's OpenH264 through pkg-config instead.

Test it from the repository root, as `make test` and CI do:

```sh
cd third_party/openh264-go && go test -count=1 ./...
```

## Use

```go
params := openh264.NewEncoderParams()
params.Width, params.Height, params.BitRate = 640, 480, 500_000
encoder, err := openh264.NewEncoder(params) // Close it when done
data, err := encoder.Encode(img)            // *image.YCbCr, 4:2:0

decoder, err := openh264.NewDecoder(reader) // Close it when done
img, err := decoder.Read()                  // io.EOF at the end of the stream
```

`decoder.Decode(data)` takes H.264 data directly and returns nil while no frame is ready; `decoder.Flush()` then returns the frames still held.

## Licenses

The bindings are MIT ([`LICENSE`](LICENSE)), the OpenH264 libraries BSD-2-Clause from Cisco ([`lib/LICENSE`](lib/LICENSE)).
