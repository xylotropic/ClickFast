# Skip repeated OCR on identical fresh images

ClickFast still captures the phone and checks its current app and geometry on every visual read. When the new image is byte-for-byte identical to the last image, it can reuse the recognized text. It does not reuse a screenshot, native element handle, model choice or completion verdict.

The cache holds one recognition, keyed by the image SHA-256, app, dimensions and orientation. Changed pixels or context require recognition again. Errors, cancellation and close discard the cache. Returned rows are copied so callers cannot change a later result. Accurate OCR and the existing input checks remain in place.

## Recorded-frame replay

The November 16 shared-display recording contains 1,078 PNG frames. Every frame ran through production `PhoneVision` with reuse disabled and enabled; mode order alternated per frame. Both modes used the same accurate OCR implementation. All text, confidence and word-box results matched exactly.

| Check | Reuse off | Reuse on |
| --- | ---: | ---: |
| OCR calls | 1,078 | 396 |
| Simulated native reads | 2,156 | 2,156 |
| Total measured processing | 89.65 s | 34.59 s |
| Median measured processing per frame | 83.15 ms | 0.40 ms |

There were 682 cache hits, with a median processing time of 0.22 ms. On misses, the median paired overhead was 0.40 ms. First worker starts are included. [Results](../benchmarks/runs/2026-11-16-ocr-reuse/results.json), [every sample](../benchmarks/runs/2026-11-16-ocr-reuse/samples.csv).

**This is an offline OCR comparison, not phone-task latency.** Native capture and context routes were simulated with a fixed app and geometry. The real recording includes idle periods, and its PNG frames differ from ordinary control's JPEG capture. The 63.3% hit rate cannot be assumed for active navigation. No phone input, app tasks or Mirroring baseline ran in this replay.

The result records the Git base revision and exact measured source hashes, including the then-uncommitted change. Source images and recognized text remain private; the public samples contain image hashes, times, counts and agreement only.

## Reproduce

With the private recording available and local OCR built:

```sh
node scripts/experiments/benchmark-ocr-reuse.mjs /absolute/path/to/recording /new/output/directory
```

For a separate live component measurement, unlock the USB phone and close Mirroring:

```sh
node scripts/experiments/benchmark-live-ocr-reuse.mjs 20 /new/output/directory
```

The live harness alternates reuse off/on, obtains fresh native captures and context checks, and independently recognizes each image outside the timed interval. It refuses a locked phone, changed app or geometry, recognition mismatch, or nonzero final media volume. It records no screen text or images. A successful capture comparison still does not establish faster app tasks.

Seven regression cases cover fresh contexts on a hit, changed image/app/geometry, caller mutation, failed capture, cancellation, close and the reuse-off control. The full host suite passes 137 checks. Revert the `src/local-vision.mjs` change and restart the host to roll back; no native rebuild or phone layout change is involved. Existing attached MCP processes must be restarted to load changed JavaScript.
