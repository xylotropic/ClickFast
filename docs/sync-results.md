# Sync and protected-control experiments — November 16

ClickFast now answers status checks while a screen read is pending. The native runner can also return an image and its checked app/geometry context in one request. Neither change makes phone actions instant.

## Real-phone sync measurements

Ten repeats per condition on the same Home Screen, using the old host and the changed host with the updated runner:

| Check | Old host median | Changed host median |
| --- | ---: | ---: |
| Status during a screen read | 178.31 ms | 30.04 ms |
| Visual capture with local OCR | 226.83 ms | 220.29 ms |
| Requests per warm visual capture | 5 | 2 |

Status was about 5.9 times faster. Visual capture time was roughly unchanged. These are component measurements, **not app task timings or a new comparison with Mirroring**. Runs were sequential blocks, not randomized. Ten samples do not establish a broad latency distribution. The first changed-host capture needs a third request to discover support.

The old source was commit `aed61a35245de8b13ac800820a0bb425409f7035`. [Raw old-host results](../benchmarks/runs/2026-11-16-sync/baseline.json), [changed-host results](../benchmarks/runs/2026-11-16-sync/current.json), and [the old host with the original runner](../benchmarks/runs/2026-11-16-sync/baseline-original-runner.json) are retained. Exact changed-source hashes were not captured at measurement time; later prototype and test changes followed these measurements. The final source/deployment hashes are recorded separately and must not be presented as the measured build's hashes.

The fix separates health and capture connections from serialized commands, and lets MCP health requests bypass its command queue. Expired queued input now rejects promptly and is destroyed before it can run. The compound native capture checks lock state, app, dimensions and fresh orientation before issuing a snapshot. Local OCR still gets a fresh context check afterward; errors invalidate handles. No input is retried after uncertain delivery.

Reproduce on an unlocked USB phone with Mirroring closed, local OCR installed and an archived old source under `.state/sync-baseline/src`:

```sh
node scripts/benchmark-sync.mjs baseline 10
node scripts/benchmark-sync.mjs current 10
```

The harness saves timing data, not screen text or images. Archive the existing reports before rerunning because these filenames are reused.

## JEV and regular Drex

The same chooser contract ran ten synthetic navigation states twice per model. Candidate and model order rotated. No phone actions were sent.

| Model | Median API call | Correct choices | Correct choices admitted at the existing 0.9 gates |
| --- | ---: | ---: | ---: |
| JEV `jev-latest` → `jev-1.14.0` | 100.16 ms | 20/20 | 12/20 |
| Regular `drex-max-v1.1` | 339.93 ms | 20/20 | 15/20 |
| Regular `drex-v2.0` | 365.04 ms | 20/20 | 0/20 |

JEV remains the default because its measured calls were faster. This small, simple fixture set does not establish general accuracy, and confidence values are not calibrated across providers. The execution gates were not lowered. No finance model was used. [Raw calls](../benchmarks/runs/2026-11-16-sync/model-pilot.json), [reproduction script](../scripts/experiments/benchmark-chooser-models.mjs), [Drex model catalog](https://console.nace.ai/docs/drex/reference/models), [Drex request contract](https://console.nace.ai/docs/drex/api-reference/systemone).

## OCR speed experiment

Apple Vision's fast recognition mode reduced warm OCR time, but most candidate words did not meet ClickFast's existing 0.8 confidence requirement. The experiment compared ten saved real-phone frames against accurate OCR as a reference; that reference is not ground truth. Fast mode was rejected. Production still uses accurate recognition. [Per-frame timings and agreement](../benchmarks/runs/2026-11-16-sync/ocr-levels.json).

## Physical touch blocking

The native “Automation Running” notice failed a direct physical test: the user could still tap the app even after XCTest acknowledged enabling automation mode. The failed startup change was removed. The normal runner reports `physicalTouchBlocking:false`.

A separate experiment used Apple's locked-phone Mirroring session. Native screenshot display 1 showed the physical lock screen; native display 3 matched the app shown on the Mac. Explicit display-3 taps and in-app swipes worked without ending Mirroring. Ordinary app activation and physical volume buttons interrupted the session. Mirroring plays phone audio through the Mac, so the Mac was muted and its output mute state checked before each experimental input. [Apple documents the lock and audio behavior](https://support.apple.com/en-us/120421).

The recorded run verified ten app actions across Settings, Weather, Google Calendar, Reminders and Clock. Two other app actions did not verify: General was partly covered by the search bar, and Notes required the passcode. Folder setup also had one failed predicate: the directory folder opened, but the check incorrectly expected Clock inside it. All fourteen recorded checks remain in [the results](../benchmarks/runs/2026-11-16-sync/shared-actions.json).

**This is not a finished protected control mode.** Home used Mirroring's Mac shortcut between apps. Two native edge swipes, an explicit-display Home device event and an explicit-display Command-H event failed to reach Home; the failed Home code was removed. The new locked route still needs physical confirmation from the user. There is no new Mirroring speed baseline, autonomous JEV score or claim that the phone cannot be unlocked by its owner.

The display experiment is disabled unless the developer sets `IPU_DISPLAY_PROBE=1` when starting the native runner. It does not alter ordinary routing or appear in the MCP tools. Its snapshots allow one attempt, expire after five seconds, and reject a missing/main display, changed app, nonportrait orientation or off-screen point. Recording frames grant no input context. The diagnostic routes do not provide full overlay ownership checks. Do not enable them as a substitute for the normal controller.

For a deliberate development probe with Mirroring connected and the Mac muted:

```sh
swiftc -O scripts/experiments/output-mute.swift -o .state/output-mute
node scripts/experiments/shared-display.mjs observe
node scripts/experiments/record-shared-display.mjs .state/shared-recording
```

Stop the recorder with Ctrl+C. It samples PNG frames and records the actual capture timestamps, rather than assuming a steady frame rate. The saved run had 1,078 frames across 457.79 seconds, a median frame gap of 384 ms and a maximum gap of 996 ms. It is evidence of navigation, not smooth video or a precise measurement of display latency.

The recorded frames and video remain private under `.state/`; account details and screen content were not uploaded to GitHub. The checked fixes are covered by 130 host tests and 311 native checks, plus native input failure injection and a signed device build.

## Deployment and rollback

The final signed native runner was installed and its health, zero phone media volume and disabled display-probe route were read back. Mirroring was closed after recording; the physical phone was locked. The Mac's original mute setting was restored. A fresh MCP process loaded the changed host and correctly reported that the locked phone was not drivable. Existing attached MCP processes were not restarted, so they must not be described as running the new host code.

The original signed runner remains in the private `.state/sync-baseline/IPhoneUse-Runner.app`; both the original and final bundles passed strict signature verification. Restore that bundle through the existing developer install path after stopping the owned runner, or rebuild the baseline source. Revert the scoped source commit and restart the MCP server separately. The previous device configuration is preserved in `.state/config.before-launch-backend.json`. No layout reset, app uninstall, account change or force-push is required.
