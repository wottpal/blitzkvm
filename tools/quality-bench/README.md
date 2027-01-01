# Quality bench

**It sends input and takes over the device's session.** Close the app first, and run it only against a device whose target is not the Mac you work on.

This bench measures what the JetKVM stream does to a known image. A 1920×1080 test pattern runs full screen on the target, and each decoded frame is scored against the exact pattern, both static and while scrolling.

It produced the numbers in [BENCHMARKS.md](../../BENCHMARKS.md#picture-quality) (stock vs. patched encoder, QP floor, bitrate, frame rate, H.264 vs. H.265, the BT.601 color finding, still refresh, chroma reconstruction, luma correction, text upscaling).

## Files

| File | Purpose |
|---|---|
| `make_pattern.swift` | Renders `pattern.png`: text in 9–28 px on light and dark backgrounds, colored text, code, UI widgets, 1-px gratings and checkerboards, color patches, a gray ramp, gradients, a photo-like texture, and corner markers. `make_pattern.swift pattern2x.png 2` draws the same layout natively at 2×, the reference for enlarging |
| `index.html` | Shows the pattern at 1:1 with the pointer hidden. Keys: `f` full screen, `s` start/stop scrolling, `1`–`9` scroll speed (2·N px per display frame) |
| `kvmd.py` / `kvm.py` | A persistent session through `blitzkvm-engine`, controlled over `127.0.0.1:8799`. It handles keys, typing, relative and absolute pointer, JSON-RPC, snapshots (decoded current GOP) and recordings (Annex-B, starting at the current GOP) |
| `nav.py` | Closed-loop pointer steering with relative moves: it finds the cursor by frame differencing and adapts the gain, so it works when an absolute pointer cannot reach a display |
| `score.py` | Scores the static last frame of a clip. It reports luma PSNR/SSIM against the ideal BT.601 luma, RGB PSNR after the app's conversion (luma-guided chroma, luma correction), per-region text, gradient and colored-text scores, and color-patch and gray-ramp error |
| `motion.py` | Scores a scrolling clip: finds each frame's offset and reports PSNR/SSIM over the visible part |
| `motion_score.py` | Scores a recording of `tools/latency-probe/latency_motion.html` (the pattern scrolling in bursts behind the latency probe): PSNR-Y of moving frames, still frames and the picture each still phase settles at |
| `bench.py` | Runs one `setVideoEncoderParams` configuration. It reports quality over time after the screen stops changing (the still refresh), a still screen's bitrate, scrolling right after a refresh, and scrolling. Results are appended to `out/bench/results.jsonl` |
| `sweep.py` | The round-1 sweep (codec, quality factor, encoder parameters; static and motion), to `out/sweep/results.jsonl` |
| `replay.sh` / `score_render.py` | Replays a recording through the app's own renderer (pixel for pixel, or Actual Size at Retina 2×) and scores the snapshot against `pattern.png` or `pattern2x.png`. A/B switches go to the app as environment (`BLITZKVM_UPSCALER=fsr`, `BLITZKVM_CHROMA=bicubic`) |
| `align_psnr.py` | Finds the pattern in a snapshot of any size and scores its luma. A low worst band shows stripes or shear from a display mode that the HDMI bridge can't carry |
| `plot.py` | Draws `sweep.py`'s results, quality vs. bitrate and vs. frame rate, into `out/shots/` |
| `make_kvm_main_display.swift` | Run on a Mac target to make the JetKVM display the main display. Takes `revert` to undo |

## Run

Needs `ffmpeg`, [uv](https://docs.astral.sh/uv/) and a built engine (`make -C macos app`). Results go to `out/`, or to the folder `BENCH_OUT` names.

```bash
cd tools/quality-bench
uv venv -q venv && uv pip install -q --python venv/bin/python numpy pillow scikit-image matplotlib
swift make_pattern.swift pattern.png
python3 -m http.server 8765 --bind <this Mac's LAN IP> &        # serves index.html + pattern.png
python3 kvmd.py ../../macos/build/blitzkvm-engine <device> 8799 --h265 &
```

On the target, open `http://<this Mac>:8765/` in a browser on the JetKVM display and press `f`. The page must fill exactly 1920×1080 at 1×.

```bash
venv/bin/python bench.py max '{"minQp":10,"maxFps":0,"bitrateKbps":10976,"maxBitrateKbps":16464,"stillQp":1}' --speeds 1 9
venv/bin/python sweep.py h265_q3 '{"factor": 3, "h265": true}' 1 4 9
venv/bin/python plot.py
./replay.sh out/bench/max_idle.bin /tmp/r.png 2x && venv/bin/python score_render.py 2x /tmp/r.png   # renderer, offline
```

- **App restarts can re-plug HDMI:** on JetKVM's own firmware, restarting the JetKVM app re-plugs HDMI, and the target leaves full screen. The BlitzKVM firmware keeps HDMI plugged while the EDID stays the same. Quality-factor and encoder-parameter changes don't.
- **Ground truth on a Mac target:** set the JetKVM display's color profile to sRGB, so the pattern isn't converted into the EDID's color profile.
