# Semantic accessibility activation: static findings

Checked November 16, 2026 against ClickFast `4511cfe2ca1bd651dc433ddfa1d18992b53aeaa2`, Xcode 26.5 (17F42), current WebDriverAgent `3d6a4e03cdd673e540289c610f7e189f8ffea434`, and current agent-device `189570486a11ae3e637abdd55fcaff2cebb26362`. Research only: no phone commands, input, service changes, builds, or implementation changes.

**The object representation is resolved; physical-phone activation and any latency advantage remain unproven.** An ABI-correct candidate is an `XCUIAccessibilityAction` initialized with the integer activation identifier, passed to the existing `XCAXClient_iOS` with the retained `XCAccessibilityElement` and `value:nil`. Apple’s installed iOS **simulator** runtime identifies activation as `0x7da` / `2010`. This is a source-derived identifier, not a guessed press number; transferring that meaning and capability to this phone remains an inference. [A], [B]

## What the primary evidence establishes

| Finding | Evidence and limit |
| --- | --- |
| The client takes an object action. | Current WDA’s SDK 26.4 headers declare `BOOL performAction:(id)action onElement:(id)element value:(id)value error:(id *)error`; the remote wrapper also takes an object, while the daemon protocol takes an `int`. The local iPhoneOS framework confirms this split. [A], [C], [D] |
| The intended wrapper is `XCUIAccessibilityAction`. | Local Objective-C metadata: `initWithAXAction:` has encoding `@20@0:8i16`; `actionNumber` has `i16@0:8`. Its initializer stores a 32-bit action number. `XCAXClient_iOS` calls `actionNumber` at `0x9da4`; the runner’s remote adapter extracts it again at `0x7b8f8` before `_XCT_performAccessibilityAction:onElement:withValue:reply:`. Neither a raw integer, `NSNumber`, nor `@"AXPress"` is an established substitute. [A] |
| There is no activation factory in this installed class. | Its five factory methods are idle monitoring, animation detection, scroll-to-visible, increment, and decrement. Thus `pressAction` / `activateAction` must not be assumed to exist. [A] |
| `2010` means activation in Apple’s iOS 26.5 simulator AX runtime. | `-[AXElement _performActivate]` passes `0x7da` to `performAXAction:` at `0x32f58`; `supportsAction:` branches for the same number to `canPerformActivate` at `0x32708–0x32720`. `press` first attempts activation, then can synthesize a touch; calling that whole method would not isolate semantic activation. This is simulator evidence, not a physical-device test. [B] |
| Success is a service acknowledgement, not a task result. | The local client’s reply block fulfills true when its error argument is nil (`0xa00c–0xa060`); its caller returns that Boolean. Simulator `testmanagerd` forwards the integer and value to `AXUIElementPerformActionWithValue`, subject to UI-testing readiness and AX-server retry handling. Neither demonstrates that the requested UI transition occurred. [A], [E] |
| Existing upstream “click/press” is not evidence for this candidate. | WDA’s iOS click handler calls `[element tap]`. agent-device’s coordinate path uses XCTest taps or synthesized touch. Its custom-action reader explicitly reports runner invocation failures (`kAXErrorCannotComplete`); that is negative evidence for **custom actions**, not a conclusive failure of standard activation `2010`. [F], [G], [H] |

## Capability and target checks for a future experiment

Before dispatch, inspect the **loaded phone runner’s** class/method signatures, rather than assuming the local SDK equals its runtime: class present; `initWithAXAction:` returns object and takes `int`; `actionNumber` returns `int`; the client action selector returns `BOOL` with three object arguments and an error pointer. Selector presence alone cannot distinguish an old integer ABI. Use the class’s actual initializer and verify the returned object reports the intended action number. No guessed alternative numbers or factory selectors. [A], [C]

`isAccessibilitySupported` is available, but the installed adapter implements it as `hasCapability:@"load accessibility capability"`. It establishes the AX channel, **not** activation support for a target. No per-element standard-action enumeration or activation-specific capability is declared on the examined XCUI accessibility interface. `isValidElement:` performs a fresh `IsValid` attribute request, but the local implementation tests whether a response exists; it does not replace a fresh target snapshot. [A], [I]

Use the existing retained element, matching foreground bundle, current PID, fresh element PID, exact identifier/type/label, enabled status, visible geometry, and absence of an intercepting overlay. Require a unique harmless target and a newly acquired reference after navigation. ClickFast already retains the AX object and exposes PID accessors. Reject missing/ambiguous/stale targets before input. A simulator `AXElement` and the runner’s `XCAccessibilityElement` are different types; do not pass one to the other’s API. [B], [J]

The ABI-correct **candidate**, after those gates, is conceptually:

```objc
id action = [[NSClassFromString(@"XCUIAccessibilityAction") alloc] initWithAXAction:2010];
BOOL acknowledged = [axClient performAction:action onElement:retainedAXElement value:nil error:&error];
```

At the audited revision this sketch was not implemented. The later candidate below compiles, but remains untested on the phone. Ordinary App Store app coverage, entitlement restrictions, `nil` value acceptance on the phone, precise cancellation behavior, and speed are unresolved. The examined sources justify no claim that this bypasses the measured synthesized-touch service overhead. [A], [B], [C], [D], [E]

## Prepared candidate, disabled by default

The dispatcher in [IPURSemanticActivation.h](../vendor/iphone-use/runner/IPhoneUseRunner/IPhoneUseRunnerUITests/IPURSemanticActivation.h) now checks the loaded initializer, action getter, client, hit-test and PID method signatures before dispatch. It requires the exact current hit-tested element and matching process. An error or exception after invocation stays `unknown`; an acknowledgement does not become a completion receipt. There is no touch fallback.

The native development route requires `IPU_SEMANTIC_PROBE=1`. Ordinary setup does not set it, ordinary taps do not select it, and MCP exposes no semantic action. The first trial accepts only portrait iOS 26.5, refs younger than five seconds, and the reversible World Clock / Stopwatch tabs in Clock. Disabled routes and unknown action paths are refused. The phone's installed runner has not been replaced for this experiment.

Fresh Sprint observations can include `selected` from the already-requested AX attribute. Missing or invalid selection data stays unknown. The trial requires the selected tab **and unique page content** in fresh AX, then fresh accurate OCR with reuse disabled, then another AX check. It does not infer success from a receipt, a persistent tab label, or unchanged app identity.

After archiving the current signed runner, installing and verifying the candidate on an unlocked phone, and launching a dedicated development session with the flag:

```sh
node scripts/experiments/benchmark-semantic-activation.mjs capability
node scripts/experiments/benchmark-semantic-activation.mjs compare 30
```

The second command first repeats the single capability trial, then allows thirty balanced semantic/touch pairs only if it passes. Both modes use the same recorder and independent verifiers. Reset and launch times are separate. Every attempt remains in the report; any uncertain delivery or failed verification stops later trials. Recordings and screen text stay private. Local source hashes alone do not prove installed-build identity.

Mac checks exercise eleven actual-dispatcher mock cases, including wrong integer/object ABI, missing support, changed PID, a covered target and uncertain replies. The Swift checks cover admission, selection truth/false/unknown and existing control logic. These are software checks, not device support or performance results. See [preparation evidence](../benchmarks/runs/2026-11-16-semantic-preparation/results.json).

## Falsifiable physical experiment (not performed)

1. First confirm the phone runtime’s ABI and activation mapping, preferably from matching Apple device binaries. If only the simulator mapping is available, explicitly classify a single harmless activation trial as a capability experiment. Do not claim general support from static inspection or from a custom-action name read.
2. Use a reversible built-in-app tab transition, with two distinct pages and unique page-specific content. Start every trial on the same opposite tab; establish that the destination marker is absent. No permissions, messages, purchases, toggles, or user-content changes. Keep the signed runner, existing connection, quiescence settings, and observer unchanged.
3. Dispatch exactly one semantic activation. Record class/signature/mapping evidence, target identity, monotonic invocation and return times, Boolean, error domain/code, exceptions, and timeout state. A nil error plus true is only an acknowledgement. An error or lost reply means “completion unknown” until observation; never automatically repeat or tap as a fallback.
4. Independently obtain a fresh post-dispatch AX read, checking the destination’s selected tab **and unique page content**, correct foreground/PID, and disappearance of the source page marker. Also capture a newly acquired screenshot and check the visible destination. Neither verifier may reuse the action’s retained snapshot or use the receipt as its oracle. Where available, a test-owned app’s independent activation counter gives a stronger first probe than a tab alone.
5. Only after a verified single success, alternate/randomize at least 30 matched semantic/touch pairs. Use identical initial state and independent postconditions. Report dispatch-to-receipt and dispatch-to-verified-completion separately, full task wall time including target checks, p50/p95, failures, and all first-use outliers. Log resets outside the measured transition; preserve failures in the denominator. Stop on unexpected behavior or uncertain completion.
6. Reject the speed hypothesis if semantic activation fails capability/identity checks, produces different behavior, reduces verification success, or has no repeatable improvement in complete-task time. Even a faster receipt would not establish a faster task. Retain touch as the existing default until physical evidence supports a narrowly scoped opt-in.

## Sources and reproducible static anchors

Local findings used read-only `xcrun nm -arch arm64 -m`, `xcrun otool -arch arm64 -ov/-tvV`, and SHA-256. No inspected framework was dynamically loaded for probing.

- **[A]** [Apple iPhoneOS XCUIAutomation binary](/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation), SHA-256 `207efb500eebb59538e864d1bc130f8d8b6425a6cc81fd2b2d27aec92bb1ee47`; arm64 UUID `C4E4BFEB-ADE2-30EC-9040-EA9CD50946DD`, SDK 26.4 / source version 24904.0. Anchors: `XCUIAccessibilityAction` metadata; initializer `0xaa60`, factories `0xab58–0xac90`, action call `0x9d4c`, adapter `0x7b898`, validity `0x4ed8`, AX capability `0x7cd88` (CFString `0xff6c8` points to `load accessibility capability`).
- **[B]** [Apple iOS 26.5 simulator AXRuntime binary](</Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime>), SHA-256 `aa3521dab6c3822c650040f26a1f4a6813cb083091ecdd9f5665c32c3d24ae27`, arm64 UUID `F6D7318C-6B74-3BE8-ACF6-44534DB4B388`, platform **iOS simulator**. Anchors: `supportsAction:` `0x325c8`, `canPerformActivate` `0x32e28`, `_performActivate` `0x32f34`, `press` `0x33030`.
- **[C]** [WDA XCAXClient_iOS header](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCAXClient_iOS.h#L78).
- **[D]** [WDA remote AX interface](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCUIRemoteAccessibilityInterface-Protocol.h#L28), [integer daemon protocol](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCTMessagingRole_CapabilityExchange-Protocol.h#L43).
- **[E]** [Apple iOS 26.5 simulator testmanagerd](</Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/testmanagerd>), SHA-256 `2666fb7e149b95d5b876e07feb1fad88ce25ebc54a878f75fc01f391575a1221`. Anchors: readiness `0x10002e6ec`, AX-manager action `0x10000b940`, C action forwarding `0x10000bbac–0x10000bbbc`.
- **[F]** [WDA click handler](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/WebDriverAgentLib/Commands/FBElementCommands.m#L242).
- **[G]** [agent-device interaction](https://github.com/callstack/agent-device/blob/189570486a11ae3e637abdd55fcaff2cebb26362/apple/runner/AgentDeviceRunner/AgentDeviceRunnerUITests/RunnerTests%2BInteraction.swift#L622).
- **[H]** [agent-device custom-action limitations](https://github.com/callstack/agent-device/blob/189570486a11ae3e637abdd55fcaff2cebb26362/apple/runner/AgentDeviceRunner/AgentDeviceRunnerUITests/RunnerAXSnapshotBridge.h#L58).
- **[I]** [WDA XCUI accessibility interface](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCUIAccessibilityInterface-Protocol.h), [capability API](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCTCapabilities.h).
- **[J]** ClickFast [AX client / PID access](../vendor/iphone-use/runner/IPhoneUseRunner/IPhoneUseRunnerUITests/IPURBridge.m#L167), [retained element](../vendor/iphone-use/runner/IPhoneUseRunner/IPhoneUseRunnerUITests/RunnerElements.swift#L9), audited at the revision above.

[A]: /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation
[B]: </Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime>
[C]: https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCAXClient_iOS.h#L78
[D]: https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCTMessagingRole_CapabilityExchange-Protocol.h#L43
[E]: </Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/testmanagerd>
[F]: https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/WebDriverAgentLib/Commands/FBElementCommands.m#L242
[G]: https://github.com/callstack/agent-device/blob/189570486a11ae3e637abdd55fcaff2cebb26362/apple/runner/AgentDeviceRunner/AgentDeviceRunnerUITests/RunnerTests%2BInteraction.swift#L622
[H]: https://github.com/callstack/agent-device/blob/189570486a11ae3e637abdd55fcaff2cebb26362/apple/runner/AgentDeviceRunner/AgentDeviceRunnerUITests/RunnerAXSnapshotBridge.h#L58
[I]: https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCUIAccessibilityInterface-Protocol.h
[J]: ../vendor/iphone-use/runner/IPhoneUseRunner/IPhoneUseRunnerUITests/RunnerElements.swift#L9
