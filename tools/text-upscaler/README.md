# Text upscaler (earlier 2× trainer)

**Don't put this trainer's output into the app.** These scripts train the earlier network, which enlarged text exactly 2× (2×2 sub-pixels per remote pixel). The app's current one (`macos/Sources/BlitzKVM/TextUpscaler.swift`, weights in `TextUpscalerWeights.swift`) enlarges by any factor up to 3× with a 3×3 grid. Its trainer isn't in this repository yet, so its weights can't be made again from here.

The scripts stay as the record of the 2× results in [BENCHMARKS.md](../../BENCHMARKS.md#enlarged-text). With `TextUpscaler.Weights(n: 2, …)` the app's code reproduces that network bit for bit.

| File | Purpose |
|---|---|
| `gen.swift` | Draws random desktop-like scenes (fonts, sizes, light, dark and colored backgrounds, buttons, gradients) with CoreText, each at 1× and natively at 2× |
| `train.py` | Trains on those pairs (luma only, L1 loss on 64×64 crops), scores the result against the native 2× test pattern, and with `--swift` writes the weights as Swift |

Run it from this directory (needs [uv](https://docs.astral.sh/uv/) and Xcode; about 2.5 minutes of training on Apple silicon):

```sh
swiftc -O gen.swift -o /tmp/gen && /tmp/gen /tmp/pairs 3000 11     # 3000 pairs, seed 11
(cd ../quality-bench && swift make_pattern.swift pattern.png && swift make_pattern.swift pattern2x.png 2)
uv venv -q venv && uv pip install -q --python venv/bin/python torch numpy pillow scikit-image
venv/bin/python train.py /tmp/pairs --channels 8 --steps 30000 --swift /tmp/weights-2x.swift
```

Findings from the 2× round: 8 channels cost 1,640 multiply-adds per source pixel. 16 channels added 0.1 to 0.8 dB for 3.4× the work. FSR's sharpening strength changed its scores by 0.1 dB at most.
