# Physical touch blocking during XCTest automation

Research checked November 16, 2026. Inspected local Xcode 26.5 / iOS 26.5 simulator binaries, WebDriverAgent `3d6a4e03cdd673e540289c610f7e189f8ffea434`, agent-device `189570486a11ae3e637abdd55fcaff2cebb26362`, and Apple’s documentation. No phone operation, service change, private call, build, or implementation change was performed.

**No examined XCTest, WDA, or agent-device interface provides a supported physical-touch lock while retaining ordinary multi-app XCTest control.** This is a scoped negative finding, not proof that no private system mechanism exists. Apple documents actual touchscreen disabling in Guided Access and supervised Single App Mode; both restrict the device to one app, and neither examined contract promises that XCTest touches remain usable. iPhone Mirroring supplies a different protection model: the physical phone stays locked while an app runs on the remote display. [Guided Access](https://support.apple.com/en-ca/111795), [Apple App Lock schema](https://github.com/apple/device-management/blob/9e7fdbe23990b2551c4b29b39bc8b0de956805eb/mdm/profiles/com.apple.app.lock.yaml#L48), [Mirroring](https://support.apple.com/en-us/120421).

## Automation mode is not a touch-lock contract

The physical counterexample already recorded in [sync-results.md](sync-results.md#physical-touch-blocking) remains decisive for the tested runner: the user could operate the foreground app after the automation-mode call acknowledged success. Its `physicalTouchBlocking:false` report is therefore correct.

Two static findings strengthen that distinction:

- The current WDA private protocol exposes only `supportsAutomationMode` and `enableAutomationModeWithError:`; it offers no separate shield or physical-input-blocking option. In Apple’s installed **iPhoneOS** `XCUIAutomation` binary, `-[XCUIDevice enableAutomationMode:]` even returns `YES` when `supportsAutomationMode` returns false (`0x28e8c → 0x28ec0`). Therefore the returned Boolean cannot, by itself, prove that a mode was installed or that touch routing changed. [WDA protocol](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/PrivateHeaders/XCTest/XCUIDeviceAutomationModeInterface-Protocol.h), [local Apple binary][xcui].
- Apple’s local **simulator** `AutomationModeUI` binary contains an HID event monitor that distinguishes synthetic senders (`0x100002c34–0x100002c50`), announces non-synthetic activity (`0x100002f20`), and calls the handler whose log says the overlay fades when the user becomes active (`0x10000a1e8`). Its overlay uses a remote Core Animation context. These are evidence of activity monitoring and a visual indicator, not an event-filtering contract. The binary also says the overlay is normally omitted in Simulator, so it cannot establish physical-device behavior. The internal label “Automation Mode Disabling Interaction” is not a callable touch-lock API. [Apple AutomationModeUI][overlay]

agent-device’s similarly named `assertAutomationMode:` calls `AXSettings.setAutomationEnabled:` and reads `_AXSAutomationEnabled` in its **simulator snapshot reader**. It proves an accessibility setting was asserted for snapshot acquisition; it does not establish physical input exclusion. WDA’s lock/unlock commands change actual lock state and wait for its notification; they do not provide an unlocked-app shield. [agent-device reader](https://github.com/callstack/agent-device/blob/189570486a11ae3e637abdd55fcaff2cebb26362/apple/snapshot-bridge/SnapshotBridgeRuntime.m#L194), [WDA lock handling](https://github.com/appium/WebDriverAgent/blob/3d6a4e03cdd673e540289c610f7e189f8ffea434/WebDriverAgentLib/Categories/XCUIDevice%2BFBHelpers.m#L142).

## Concrete Apple mechanisms and their boundaries

| Mechanism | Established contract | Boundary for ClickFast |
| --- | --- | --- |
| User-configured Guided Access, **Touch off** | Apple explicitly says this ignores all screen touches. The user starts/ends a session for one app. [Guide](https://support.apple.com/en-ca/111795) | Genuine documented touch suppression, but XCTest injection compatibility is untested. It prevents a general multi-app workflow. |
| Supervised App Lock profile, `App.Options.DisableTouch = true` | Apple’s schema states that the touchscreen is disabled; the profile is supervised, targets one bundle ID, and remains in force until profile removal. [Pinned schema](https://github.com/apple/device-management/blob/9e7fdbe23990b2551c4b29b39bc8b0de956805eb/mdm/profiles/com.apple.app.lock.yaml#L1) | Requires device-management configuration; not a runner toggle. No examined contract exempts XCTest input. Do not enroll, supervise, or install a profile for this investigation. |
| `UIAccessibilityRequestGuidedAccessSession` | Requests Single App Mode **for the calling app**, only on supervised devices with that app authorized by MDM; entry and exit must balance. [Apple API](https://developer.apple.com/documentation/uikit/uiaccessibility/requestguidedaccesssession(enabled:completionhandler:)), [SDK header][axheader] | It neither targets an arbitrary foreground app nor selects Touch off. `UIGuidedAccessConfigureAccessibilityFeatures` exposes VoiceOver, Zoom, AssistiveTouch, invert colors, and grayscale—not a touch-disable bit. [SDK enum][guidedheader] |
| `UIApplication.beginIgnoringInteractionEvents` / view interaction settings | Suspends the receiving application’s touch handling; deprecated in favor of view interaction settings. [Apple API](https://developer.apple.com/documentation/uikit/uiapplication/beginignoringinteractionevents()), [SDK declaration][appheader] | A call in the test runner does not establish a global filter for other apps. No physical-versus-synthetic exemption is specified. |
| iPhone Mirroring | Phone must remain locked; unlocking it stops Mirroring. Mac input controls the remote app while the physical screen remains locked. [Apple contract](https://support.apple.com/en-us/120421) | This is a locked physical display plus remote session, not physical-touch filtering on the visible foreground app. Existing display-3 results and Home/app-activation limitations still apply; they do not prove a finished native protected mode. [Recorded limits](sync-results.md#physical-touch-blocking) |

Private BackBoardServices symbols exist for cancelling current touches, context-specific delivery policy, screen disabling, and proximity touch handling. Examples include `BKSHIDServicesCancelTouchesOnAllDisplays`, `BKSTouchDeliveryPolicy.policyCancelingTouchesDeliveredToContextId:withInitialTouchTimestamp:`, and `BKSHIDServicesSetObjectInProximityIgnoresTouches`. Names and presence establish neither caller entitlement nor a sustained physical-only filter that preserves XCTest events. No such safe calling contract was found in the examined SDK/upstream sources. They were not invoked. [Local simulator BackBoardServices][bks]

## One minimal controlled experiment, if separately authorized

Test **Guided Access Touch off versus the existing XCTest tap in one harmless app**, rather than trying another undocumented system call:

1. With Mirroring closed, choose one reversible tab transition with unique content on each page. Establish that one physical tap and one existing runner tap each reach the intended page; reset between trials. Record fresh AX and screenshot evidence.
2. The user manually starts Guided Access for that app with Touch off, retaining the known exit method. Change no runner signing, service, or private setting.
3. The user attempts the same physical tap. An independent fresh AX read and screenshot must still show the original tab/content. Then dispatch exactly one ordinary XCTest tap at that same verified control. Require its destination tab **and page-specific content** in a fresh AX read and screenshot, not merely an input receipt. If the result is uncertain, observe and stop; do not retry blindly.
4. The user ends Guided Access, then repeats the physical tap as the recovery/control check.

Physical taps failing while the XCTest tap succeeds would establish narrowly that user-configured Guided Access can distinguish those paths on this phone/app/OS. Both failing would establish that it is unsuitable for touch-driven control there. Any physical tap succeeding falsifies the proposed protection for that setup. Neither outcome establishes multi-app operation, arbitrary apps, persistence across reconnects, or permission to change device management. No experiment in this file has been performed.

## Local source anchors

Inspected read-only with `nm`, `otool`, `strings`, and SDK-header reads; no inspected binary was loaded for probing.

- [iPhoneOS XCUIAutomation][xcui]: SHA-256 `207efb500eebb59538e864d1bc130f8d8b6425a6cc81fd2b2d27aec92bb1ee47`, arm64 SDK 26.4, source version 24904.0. `enableAutomationMode:` begins at `0x28e54`; unsupported-success branch at `0x28ec0`.
- [iOS 26.5 simulator AutomationModeUI][overlay]: SHA-256 `4c18520a1e624b5f1d420ac59e11292dbb69d4be320d455189cae03dc411b328`. Platform identity is explicitly iPhoneSimulator in its adjacent `Info.plist`.
- [iOS 26.5 simulator AutomationMode][mode]: SHA-256 `1f914504a57206d3d68534aedf96c85222348c1c9679d911145e7952f2ecefbd`. Exposes enable/disable/state and notification entry points; none examined specify a physical-only input lock.
- SDK: `UIAccessibility.h:614–619` (supervision/MDM requirement), `UIGuidedAccess.h` (configurable feature enum), `UIApplication.h:91–93` (application interaction suspension).

[xcui]: /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation
[overlay]: </Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/AutomationMode.framework/AutomationModeUI.app/AutomationModeUI>
[mode]: </Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/AutomationMode.framework/AutomationMode>
[bks]: </Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices>
[axheader]: /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIAccessibility.h
[guidedheader]: /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIGuidedAccess.h
[appheader]: /Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIApplication.h
