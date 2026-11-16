// iphone-use native runner: a single long-running XCTest method that serves a small WDA-shaped
// HTTP API for the iphone-use daemon.
//
// The overall shape (one test method hosting an NWListener, blocking in XCTWaiter, swallowing
// recorded issues so the runner survives XCTest failures) is adapted from callstack/agent-device
// (MIT License, Copyright (c) 2026 Callstack), RunnerTests.swift. See runner/README.md.

import Network
import AVFAudio
import Photos
import UIKit
import XCTest

final class RunnerTests: XCTestCase {
  static let springBoardBundleID = "com.apple.springboard"
  /// WDA's ports, so existing relays and daemon config work unchanged.
  static let defaultPort: UInt16 = 8100
  static let defaultMJPEGPort: UInt16 = 9100
  static let defaultMaxDepth = 64
  static let defaultMaxNodes = 5000
  static let defaultExtensionCalls = 8

  var sprintSnapshot = ""
  var sprintCapturedAt: TimeInterval = 0
  var sprintPID: Int32 = 0
  var sprintIDs = Set<String>()
  var sprintMediaJobs: [String: [String: Any]] = [:]
  var sprintMediaAuthorizationRequested = false
  var sharedDisplayProbe: (snapshot: String, id: UInt64, pid: Int32, at: TimeInterval, size: CGSize)?
  let dashboard = SprintDashboard()

  var server: RunnerHTTPServer?
  /// This launch's request authentication (both ports).
  var auth: RunnerAuth?
  var mjpeg: RunnerMJPEGServer?
  var serveExpectation: XCTestExpectation?
  /// Why the command listener stopped, when it failed rather than being shut down.
  var listenFailure: Error?
  let busyLock = NSLock()
  var busySince: Date?
  /// Issues XCTest recorded while the current request ran (fallback XCUI paths report through here).
  var recordedIssues: [String] = []

  // WDA-compatible surface (RunnerWDA.swift).
  /// The one session id this runner hands out; any id is accepted in session paths.
  static let sessionID = UUID().uuidString
  static let systemVersion = UIDevice.current.systemVersion
  let elements = ElementRegistry()
  /// Holds off Auto-Lock while the daemon says the phone is in use (`POST /wda/keepawake`).
  let keepAwake = KeepAwake()
  /// Last alert scan and when it ran; reused for a second while nothing was POSTed (WdaClient asks
  /// /alert/text and /wda/alert/buttons back to back).
  var alertCache: (at: Date, alert: FoundAlert?)?
  /// Where a request's time went, by part (ms and call count), sent back as X-IPU-<Part>-Ms and
  /// X-IPU-<Part>-Calls. Reset per request.
  var requestTiming: [String: (ms: Double, calls: Int)] = [:]

  /// Times `body` as part `name` of the current request.
  func timed<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
    let started = Date()
    defer {
      let entry = requestTiming[name] ?? (0, 0)
      requestTiming[name] = (entry.ms + Date().timeIntervalSince(started) * 1000, entry.calls + 1)
    }
    return try body()
  }
  /// appium/settings values, accepted and echoed (the runner never waits for idle anyway).
  var wdaSettings: [String: Any] = ["waitForIdleTimeout": 0, "animationCoolOffTimeout": 0]

  override func setUp() {
    continueAfterFailure = true
    // Only enforced when xcodebuild runs with -test-timeouts-enabled YES; keep it out of reach
    // anyway so a timeout-enabled launch does not kill the server after the default 10 minutes.
    executionTimeAllowance = 365 * 24 * 60 * 60
  }

  /// The runner must outlive any XCTest failure: a recorded issue would otherwise end the serving
  /// test case. Issues are logged and attached to the request that caused them.
  override func record(_ issue: XCTIssue) {
    if !serveStarted || serveEnded {
      super.record(issue)
      return
    }
    NSLog("ipu-runner: xctest issue suppressed: %@", issue.compactDescription)
    recordedIssues.append(issue.compactDescription)
  }

  /// Set once the serve loop is over: from then on a failure is the test's own verdict (a listener
  /// that never came up), not a request's, and must reach xcodebuild.
  var serveEnded = false
  var serveStarted = false

  func testServe() throws {
    let patched = IPURBridge.installQuiescenceBypass()
    NSLog("ipu-runner: quiescence bypass installed on %@", patched.joined(separator: ", "))
    if let failure = IPURBridge.limitAccessibilityTimeout(2) {
      NSLog("ipu-runner: AX timeout configuration: %@", failure)
    }
    NSLog("ipu-runner: private AX client %@, event synthesis %@",
          IPURBridge.axClient() == nil ? "MISSING" : "available",
          IPURBridge.eventSynthesisAvailable() ? "available" : "MISSING")

    let environment = ProcessInfo.processInfo.environment
    let port = environment["IPU_RUNNER_PORT"].flatMap { UInt16($0) } ?? Self.defaultPort
    // Never logged: only whether there is one.
    let auth = RunnerAuth(token: environment["IPU_RUNNER_TOKEN"])
    self.auth = auth
    NSLog("ipu-runner: request signing %@", auth.configured
          ? "required (per-launch token)"
          : "required, but no IPU_RUNNER_TOKEN was given: every request will be refused")
    let expectation = XCTestExpectation(description: "ipu-runner serves until /shutdown")
    serveExpectation = expectation

    let server = try RunnerHTTPServer(
      port: port,
      auth: auth,
      inlineHandler: { [weak self] request in self?.inlineResponse(request) },
      captureHandler: { [weak self] request in self?.captureResponse(request) },
      mainHandler: { [weak self] request in
        guard let self else { return .error(503, "unknown error", "runner is shutting down") }
        return self.handleOnMain(request)
      }
    )
    server.onFailure = { [weak self] error in
      DispatchQueue.main.async {
        self?.listenFailure = error
        self?.serveExpectation?.fulfill()
      }
    }
    self.server = server
    server.start()
    serveStarted = true
    dashboard.start()

    // MJPEG stream; IPU_RUNNER_MJPEG_PORT=0 turns it off. A failure here must not take the
    // command API down with it.
    let mjpegPort = environment["IPU_RUNNER_MJPEG_PORT"].flatMap { UInt16($0) } ?? Self.defaultMJPEGPort
    if mjpegPort > 0 {
      do {
        let mjpeg = try RunnerMJPEGServer(port: mjpegPort, auth: auth)
        mjpeg.start()
        self.mjpeg = mjpeg
      } catch {
        NSLog("ipu-runner: MJPEG server not started: %@", String(describing: error))
      }
    }

    // Block this test (and keep the main run loop spinning for the request handlers) for a year,
    // or until POST /shutdown.
    let result = XCTWaiter.wait(for: [expectation], timeout: 365 * 24 * 60 * 60)
    NSLog("ipu-runner: serve loop ended (%@)", String(describing: result))
    server.stop()
    dashboard.stop()
    mjpeg?.stop()
    // A runner that never served must not end as a passing test: xcodebuild would print
    // "TEST EXECUTE SUCCEEDED" for a phone nobody can drive. The usual cause is another runner
    // still holding the port on the phone.
    if let failure = listenFailure {
      let busy = (failure as? NWError).map { error -> Bool in
        if case .posix(let code) = error { return code == .EADDRINUSE }
        return false
      } ?? false
      let message = busy
        ? "ipu-runner: port \(port) on the phone is already in use — another runner (or a previous one still exiting) holds it"
        : "ipu-runner: could not listen on port \(port): \(failure)"
      NSLog("%@", message)
      serveEnded = true
      XCTFail(message)
    }
  }

  // MARK: - Dispatch

  /// Answered on the transport queue: liveness must not wait behind a slow command on main.
  func inlineResponse(_ request: HTTPRequest) -> HTTPResponse? {
    // A keep-awake renewal only moves a deadline; it must not wait behind a slow tree read.
    if request.path == "/wda/keepawake"
      || (request.path.hasPrefix("/session/") && request.path.hasSuffix("/wda/keepawake")) {
      return keepAwakeResponse(request)
    }
    guard request.method == "GET" else { return nil }
    if request.path == "/sprint/audio" {
      // AVAudioSession.outputVolume can stay cached while this test host is
      // backgrounded. Read the system media category without activating audio.
      guard let volume = IPURBridge.systemMediaVolume() else {
        return .error(503, "audio unavailable", "Current system media volume is unavailable")
      }
      return .value(["media_volume": volume, "source": "system_media_category"])
    }
    if request.path == "/status" {
      return .value(statusValue(), sessionId: Self.sessionID)
    }
    // WDA serves the lock state without a session; the daemon reads it first precisely because a
    // locked phone stalls everything else, so it must not queue behind main either.
    if request.path == "/wda/locked"
      || (request.path.hasPrefix("/session/") && request.path.hasSuffix("/wda/locked")) {
      var known = ObjCBool(false)
      let locked = IPURBridge.isScreenLocked(&known)
      if known.boolValue { return .value(locked) }
      return nil  // unknown: answered on main (see RunnerWDA.locked)
    }
    return nil
  }

  /// Answered on the capture queue (see CaptureLane). nil hands the request to main.
  func captureResponse(_ request: HTTPRequest) -> HTTPResponse? {
    let started = Date()
    var response: HTTPResponse
    switch CaptureLane.route(request.path) {
    case "/screenshot":
      let options: ScreenshotOptions?
      do {
        options = try ScreenshotOptions.parse(request.query)
      } catch {
        return .from(error)
      }
      var failure: NSString?
      if let options {
        var info: NSDictionary?
        guard let image = autoreleasepool(invoking: {
          IPURBridge.sizedScreenshot(
            withMaxSide: UInt(options.maxSide ?? 0), png: options.png, quality: options.quality,
            info: &info, error: &failure)
        }) else {
          NSLog("ipu-runner: off-main sized screenshot failed (%@); capturing on main", (failure as String?) ?? "-")
          return nil
        }
        response = .value(image.base64EncodedString())
        response.headers.merge(ScreenshotOptions.headers(info as? [String: NSNumber] ?? [:])) { $1 }
        break
      }
      guard let png = autoreleasepool(invoking: { IPURBridge.requestedPNGScreenshot(error: &failure) }) else {
        NSLog("ipu-runner: off-main screenshot failed (%@); capturing on main", (failure as String?) ?? "-")
        return nil
      }
      response = .value(png.base64EncodedString())
    case "/wda/settle":
      response = settleScreen(request)
    default:
      return nil
    }
    response.headers["X-IPU-Ms"] = String(Int(Date().timeIntervalSince(started) * 1000))
    return response
  }

  /// The phone's Wi-Fi (en0) IPv4 address, or NSNull off Wi-Fi: setup reads it to reach an
  /// iOS 15/16 runner directly over the LAN.
  static func lanAddress() -> Any {
    let address = RunnerHTTPServer.deviceAddress()
    return address == "127.0.0.1" ? NSNull() : address
  }

  func statusValue() -> [String: Any] {
    busyLock.lock()
    let busySince = self.busySince
    busyLock.unlock()
    let bundle = Bundle(for: RunnerTests.self)
    let bundleID = bundle.bundleIdentifier ?? "com.leeguoo.iphone-use.runner"
    let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    // Ready only when the screen can be read: without the AX client every tree read fails, so an
    // unconditional `ready: true` sent callers into commands that could not work.
    let axClient = IPURBridge.axClient() != nil
    let synthesis = IPURBridge.eventSynthesisAvailable()
    var value: [String: Any] = [
      "ready": axClient,
      "capabilities": ["axClient": axClient, "eventSynthesis": synthesis, "sprintProtocol": 1,
        "preciseScroll": true, "visualCapture": 1, "physicalTouchBlocking": false],
      "message": axClient
        ? "iphone-use native runner is ready to accept commands"
        : "iphone-use native runner is up but cannot read the screen (accessibility client unavailable)",
      "state": "success",
      "sessionId": Self.sessionID,
      "os": ["name": "iOS", "version": Self.systemVersion, "sdkVersion": Self.systemVersion],
      "ios": ["ip": Self.lanAddress() as Any],
      "build": ["productBundleIdentifier": bundleID, "version": version, "runner": "iphone-use-native"],
      "bundle": bundleID,
      "version": version,
      "busy": busySince != nil,
      // Only an authenticated caller ever reads this: setup takes it as proof that the runner
      // refuses unsigned requests, which is what makes a LAN relay safe to enable.
      "auth": ["required": true, "scheme": RunnerAuth.scheme],
    ]
    if let mjpeg {
      value["mjpeg"] = mjpeg.statusValue()
      value["h264"] = mjpeg.h264.statusValue()
    }
    if let busySince {
      value["busyMs"] = Int(Date().timeIntervalSince(busySince) * 1000)
    }
    value["keepAwake"] = keepAwake.statusValue()
    return value
  }

  func handleOnMain(_ request: HTTPRequest) -> HTTPResponse {
    let started = Date()
    if request.method == "POST", KeepAwake.isInput(request.path) {
      keepAwake.noteCommand()
    }
    busyLock.lock()
    busySince = started
    busyLock.unlock()
    recordedIssues.removeAll()
    requestTiming.removeAll()
    // One active-application list and SpringBoard element per request (each list is an AX round
    // trip of ~15 ms); anything that can change the foreground app drops them.
    IPURBridge.setRequestCacheEnabled(true)
    defer { IPURBridge.setRequestCacheEnabled(false) }
    if request.method != "GET", Self.mayChangeScreen(request.path) {
      alertCache = nil
      elements.prune()
    }
    defer {
      busyLock.lock()
      busySince = nil
      busyLock.unlock()
    }
    var response: HTTPResponse = .error(500, "unknown error", "handler did not run")
    let exception = IPURBridge.catchException {
      do {
        response = try self.route(request)
      } catch {
        response = .from(error)
      }
    }
    if let exception {
      response = .error(500, "unknown error", exception)
    }
    if !recordedIssues.isEmpty {
      response.headers["X-IPU-XCTest-Issues"] = String(recordedIssues.count)
    }
    // Where synthesized touches spent their time: X-IPU-Synth-{Orientation,Build,Wait,Hold}-Ms.
    for (part, value) in IPURBridge.takeSynthesisTiming() {
      response.headers[part == "Calls" ? "X-IPU-Synth-Calls" : "X-IPU-Synth-\(part)-Ms"] =
        part == "Calls" ? value.stringValue : String(format: "%.1f", value.doubleValue)
    }
    response.headers["X-IPU-Ms"] = String(Int(Date().timeIntervalSince(started) * 1000))
    for (name, entry) in requestTiming {
      response.headers["X-IPU-\(name)-Ms"] = String(format: "%.1f", entry.ms)
      response.headers["X-IPU-\(name)-Calls"] = String(entry.calls)
    }
    return response
  }

  func route(_ request: HTTPRequest) throws -> HTTPResponse {
    if request.path == "/sprint/activation-probe", request.method == "GET",
      ProcessInfo.processInfo.environment["IPU_SEMANTIC_PROBE"] == "1" {
      return .value(["development": true, "os": Self.systemVersion, "scope": "Clock tabs only",
        "action_number": 2010, "mapping": "simulator-derived; physical support unproven"])
    }
    // Development-only shared-display experiment. Normal actions and captures
    // remain on their existing display; a probe never changes their routing.
    if request.path == "/sprint/display-probe", ["GET", "POST"].contains(request.method),
      ProcessInfo.processInfo.environment["IPU_DISPLAY_PROBE"] == "1" {
      if request.method == "POST" { return try sharedDisplayInput(request) }
      if request.query["capture_only"] == "1" {
        guard let raw = request.query["id"], let id = UInt64(raw), id > 0,
          IPURBridge.screenDisplayIDs().contains(where: { $0.uint64Value == id }) else {
          throw RunnerError.invalidArgument("Selected recording display is not active")
        }
        var failure: NSString?
        guard let image = IPURBridge.probePNG(displayID: id, error: &failure),
          IPURBridge.screenDisplayIDs().contains(where: { $0.uint64Value == id }) else {
          throw RunnerError.failed((failure as String?) ?? "Selected display recording ended")
        }
        // A recording frame grants no input context and cannot consume or replace one.
        return .value(["display_id": id, "image": image.base64EncodedString()])
      }
      sharedDisplayProbe = nil
      var value: [String: Any] = ["screens": IPURBridge.screenDisplayIDs()]
      if let raw = request.query["id"] {
        guard let id = UInt64(raw), id > 0 else { throw RunnerError.invalidArgument("invalid display ID") }
        let target = foreground()
        var failure: NSString?
        guard let image = IPURBridge.probePNG(displayID: id, error: &failure) else {
          throw RunnerError.failed((failure as String?) ?? "Selected display capture failed")
        }
        value["display_id"] = id; value["image"] = image.base64EncodedString()
        IPURBridge.invalidateRequestCache()
        if id != IPURBridge.mainDisplayID(), target.pid > 0, foreground().pid == target.pid,
          IPURBridge.freshInterfaceOrientation() == 1,
          IPURBridge.screenDisplayIDs().contains(where: { $0.uint64Value == id }) {
          let snapshot = UUID().uuidString, size = IPURBridge.screenSizePoints()
          sharedDisplayProbe = (snapshot, id, target.pid, ProcessInfo.processInfo.systemUptime, size)
          value["snapshot"] = snapshot; value["app"] = target.bundleID ?? ""
          value["width"] = size.width; value["height"] = size.height
        }
      }
      return .value(value)
    }
    if request.path == "/sprint/observe", request.method == "GET" { return try sprintObserve() }
    if request.path == "/sprint/frame", request.method == "GET" { return try sprintFrame() }
    if request.path == "/sprint/capture", request.method == "GET" { return try sprintCapture() }
    if request.path == "/sprint/act", request.method == "POST" { return try sprintAct(request) }
    if request.path == "/sprint/media" { return try sprintMedia(request) }
    if let response = try routeWDA(request) { return response }
    switch (request.method, request.path) {
    case ("GET", "/source"): return try source(request)
    case ("POST", "/tap"): return try tap(request)
    case ("POST", "/swipe"): return try swipe(request)
    case ("POST", "/scroll"): return try preciseScroll(request)
    case ("POST", "/longpress"): return try longPress(request)
    case ("POST", "/type"): return try typeText(request)
    case ("POST", "/home"): return try home()
    case ("POST", "/launch"): return try launch(request)
    case ("GET", "/apps/active"): return try activeApp()
    case ("GET", "/screenshot"): return try screenshot(request)
    case ("GET", "/alert"): return try alert()
    case ("POST", "/alert"): return try alertTap(request)
    case ("GET", "/window/size"): return windowSize()
    case ("POST", "/shutdown"):
      DispatchQueue.main.async { [weak self] in self?.serveExpectation?.fulfill() }
      return .value(["shutdown": true])
    default:
      return .error(404, "unknown command", "\(request.method) \(request.path) is not a runner endpoint")
    }
  }

  private func sharedDisplayInput(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    guard let context = sharedDisplayProbe else { throw RunnerError.failed("No current shared-display probe; no input sent") }
    sharedDisplayProbe = nil // a probe authorizes one attempt, never a replay
    let id = UInt64(try requiredString(body, "display_id")) ?? 0
    let snapshot = try requiredString(body, "snapshot")
    let action = body["action"] as? String ?? "tap"
    guard ["tap", "swipe"].contains(action) else { throw RunnerError.invalidArgument("Unsupported shared-display probe action; no input sent") }
    let point = CGPoint(x: try requiredNumber(body, "x"), y: try requiredNumber(body, "y"))
    let end = action == "swipe" ? CGPoint(x: try requiredNumber(body, "end_x"), y: try requiredNumber(body, "end_y")) : point
    let duration = action == "swipe" ? try requiredNumber(body, "duration") : 0.05
    let refusal = SharedDisplayAdmission.refusal(displayID: id, mainDisplayID: IPURBridge.mainDisplayID(),
      activeIDs: IPURBridge.screenDisplayIDs().map { $0.uint64Value },
      sameSnapshot: snapshot == context.snapshot && id == context.id,
      age: ProcessInfo.processInfo.systemUptime - context.at,
      samePID: context.pid > 0 && foreground().pid == context.pid,
      orientation: IPURBridge.freshInterfaceOrientation(), point: point, screen: context.size)
      ?? (action == "swipe" ? SharedDisplayAdmission.movementRefusal(end: end, duration: duration, screen: context.size) : nil)
    if let refusal {
      var response = HTTPResponse.error(409, "shared display changed", refusal)
      response.headers["X-Sprint-Delivery"] = "not_sent"; response.headers["X-Sprint-Input-Count"] = "0"
      return response
    }
    let failure = IPURBridge.probeSwipe(from: point, to: end, duration: duration, displayID: id)
    if let failure {
      var response = HTTPResponse.error(500, "input uncertain", failure)
      response.headers["X-Sprint-Delivery"] = "unknown"; response.headers["X-Sprint-Input-Count"] = "1"
      return response
    }
    return .value(["outcome": "applied", "display_id": id], headers: ["X-Sprint-Delivery": "applied", "X-Sprint-Input-Count": "1"])
  }

  // MARK: - Foreground application

  struct Foreground {
    let element: AnyObject?
    let pid: Int32
    var bundleID: String? { IPURBridge.bundleID(forPID: pid) }

    /// An XCUIApplication for public-API fallbacks: the monitored instance for the pid, else one
    /// built from the bundle id, else SpringBoard.
    var application: XCUIApplication {
      if let app = IPURBridge.application(forPID: pid) { return app }
      return XCUIApplication(bundleIdentifier: bundleID ?? RunnerTests.springBoardBundleID)
    }
  }

  func screenCenter() -> CGPoint {
    let size = windowSizePoints()
    return CGPoint(x: size.width / 2, y: size.height / 2)
  }

  func foreground() -> Foreground {
    timed("Foreground") { resolveForeground() }
  }

  private func resolveForeground() -> Foreground {
    var pid: Int32 = 0
    // The probe point (screen size, so an orientation read) only matters when several apps are
    // active; the bridge asks for it then.
    let element = timed("ActiveApps") {
      IPURBridge.foregroundApplicationElement(probePoint: { self.timed("Orientation") { self.screenCenter() } }, pid: &pid)
    }
    if let sheet = timed("ViewService", { viewServiceOverlay(foregroundPID: pid) }) { return sheet }
    return Foreground(element: element as AnyObject?, pid: pid)
  }

  /// A system view service presenting over the foreground app (the in-app Safari or web sign-in
  /// sheet): reads, finds and taps go to it, since the app beneath only hosts a remote view.
  func viewServiceOverlay(foregroundPID: Int32) -> Foreground? {
    let foregroundBundle = IPURBridge.bundleID(forPID: foregroundPID)
    guard let bundle = ViewService.overlay(foregroundBundle: foregroundBundle, isPresenting: { id in
      XCUIApplication(bundleIdentifier: id).state == .runningForeground
    }) else { return nil }
    let pid = IPURBridge.pid(for: XCUIApplication(bundleIdentifier: bundle))
    guard pid > 0 else { return nil }
    return Foreground(element: IPURBridge.activeApplicationElement(forPID: pid) as AnyObject?, pid: pid)
  }

  // MARK: - Arguments

  func number(_ object: [String: Any], _ key: String) -> Double? {
    if let value = object[key] as? NSNumber { return value.doubleValue }
    if let value = object[key] as? String { return Double(value) }
    return nil
  }

  func requiredNumber(_ object: [String: Any], _ key: String) throws -> Double {
    guard let value = number(object, key), value.isFinite else {
      throw RunnerError.invalidArgument("'\(key)' must be a number")
    }
    return value
  }

  func requiredString(_ object: [String: Any], _ keys: String...) throws -> String {
    for key in keys {
      if let value = object[key] as? String, !value.isEmpty { return value }
    }
    throw RunnerError.invalidArgument("'\(keys[0])' must be a non-empty string")
  }

  // MARK: - /source

  func source(_ request: HTTPRequest) throws -> HTTPResponse {
    let explicitDepth = request.query["max_depth"].flatMap { Int($0) }
    let maxDepth = max(1, explicitDepth ?? Self.defaultMaxDepth)
    let maxNodes = max(1, request.query["max_nodes"].flatMap { Int($0) } ?? Self.defaultMaxNodes)
    // An explicit depth is honoured as asked: no frontier re-rooting past it.
    let extensionCalls = request.query["extension_calls"].flatMap { Int($0) }
      ?? (explicitDepth == nil ? Self.defaultExtensionCalls : 0)
    let forceXCUI = request.query["backend"] == "xcui"
    let target = foreground()

    var privateError: String?
    if !forceXCUI, let element = target.element {
      let tree = IPURBridge.wdaTree(
        forAXElement: element,
        maxDepth: maxDepth,
        maxNodes: maxNodes,
        extensionCallLimit: extensionCalls,
        rememberKey: target.pid > 0 ? String(target.pid) : nil
      )
      if (tree[IPURTreeOkKey] as? Bool) == true, let root = tree[IPURTreeRootKey] {
        var headers = treeHeaders(tree, backend: "private-ax", pid: target.pid)
        let scanStarted = Date()
        if let alert = alertBesideTree(
          root as? [String: Any], pid: target.pid, scanSpringBoard: request.query["alert_scan"] == "1") {
          headers["X-IPU-Alert"] = alert
          headers["X-IPU-Alert-Ms"] = String(Int(Date().timeIntervalSince(scanStarted) * 1000))
        }
        return .value(root, headers: headers)
      }
      privateError = tree[IPURTreeErrorKey] as? String ?? "private AX snapshot failed"
      NSLog("ipu-runner: private AX snapshot failed, falling back to XCUI snapshot: %@", privateError!)
    }

    let application = target.application
    var snapshot: XCUIElementSnapshot?
    var snapshotError: Error?
    IPURBridge.performWithoutQuiescence(application) {
      do {
        snapshot = try application.snapshot()
      } catch {
        snapshotError = error
      }
    }
    guard let snapshot else {
      let reason = snapshotError.map { String(describing: $0) } ?? recordedIssues.last ?? "snapshot unavailable"
      throw RunnerError.failed("source failed (private AX: \(privateError ?? "skipped"); XCUI: \(reason))")
    }
    let tree = IPURBridge.wdaTree(forSnapshot: snapshot as AnyObject, maxNodes: maxNodes)
    guard (tree[IPURTreeOkKey] as? Bool) == true, let root = tree[IPURTreeRootKey] else {
      throw RunnerError.failed(tree[IPURTreeErrorKey] as? String ?? "snapshot serialization failed")
    }
    return .value(root, headers: treeHeaders(tree, backend: "xcui-snapshot", pid: target.pid))
  }

  /// The system-alert answer for the screen a tree read just described, so the daemon need not
  /// ask `/alert/text` separately (≈0.15–0.2 s: two more snapshots). `"1"`/`"0"`, priming
  /// `alertCache` for an `/alert/text` right after; `nil` when this read cannot tell.
  ///
  /// Free when the answer is in the tree already: an alert in the front app, or SpringBoard in
  /// front (hardware: with SpringBoard's tel: prompt up, the centre probe resolves SpringBoard,
  /// so the prompt is in the tree just read). With an app in front and no alert in it, only a
  /// SpringBoard snapshot can rule one out (≈70 ms, more than half of a tree read), so that
  /// runs only when asked (`alert_scan=1`: the daemon's own "no alert" answer went stale).
  func alertBesideTree(_ root: [String: Any]?, pid: Int32, scanSpringBoard: Bool) -> String? {
    var found: FoundAlert?
    if let root, let alert = AlertScan.firstAlert(in: root, maxDepth: Int.max) {
      found = describeAlert(alert.alert, pid: pid)
    } else {
      // Every other active process can hold the alert (SpringBoard, the app under a web sheet,
      // another view service). Answering "0" without looking there would prime `alertCache` with
      // a wrong "no alert" that the next `/alert/text` reuses.
      let others = AlertScan.othersThan(target: pid, in: alertCandidatePIDs(target: pid))
      if !others.isEmpty {
        guard scanSpringBoard else { return nil }
        var unreadable = false
        for other in others {
          switch alertInProcess(pid: other) {
          case .some(.some(let alert)):
            found = alert
          case .some(.none):
            continue
          case .none:
            unreadable = true
            continue
          }
          break
        }
        // An unread process can still hold the alert: say "cannot tell", not "no alert".
        if found == nil && unreadable { return nil }
      }
    }
    alertCache = (Date(), found)
    return found == nil ? "0" : "1"
  }

  /// SpringBoard, the target, then every other active process, by pid.
  func alertCandidatePIDs(target: Int32) -> [Int32] {
    let springBoard = IPURBridge.systemApplicationElement().map { IPURBridge.pid(forAXElement: $0) }
    return AlertScan.candidatePIDs(
      springBoard: springBoard, target: target,
      active: IPURBridge.activeApplicationPIDs().map(\.int32Value))
  }

  /// The alert in one process's private-AX tree: `.some(alert)` or `.some(nil)` when the tree was
  /// read, `nil` when it could not be read.
  func alertInProcess(pid: Int32) -> FoundAlert?? {
    let element: AnyObject?
    if let springBoard = IPURBridge.systemApplicationElement(), IPURBridge.pid(forAXElement: springBoard) == pid {
      element = springBoard as AnyObject
    } else {
      element = IPURBridge.activeApplicationElement(forPID: pid) as AnyObject?
    }
    guard let element else { return nil }
    return alertInTree(element, pid: pid)
  }

  /// The alert in one process's AX tree, read shallow first (AlertScan.shallowDepth); the full
  /// depth is read only when that read failed or the alert's own subtree reached its cap.
  /// `.some(nil)`: read, no alert; `nil`: unreadable.
  func alertInTree(_ element: AnyObject, pid: Int32) -> FoundAlert?? {
    func read(_ depth: Int) -> [String: Any]? {
      let tree = IPURBridge.wdaTree(
        forAXElement: element, maxDepth: depth, maxNodes: Self.defaultMaxNodes,
        extensionCallLimit: 0, rememberKey: pid > 0 ? String(pid) : nil)
      guard (tree[IPURTreeOkKey] as? Bool) == true else { return nil }
      return tree[IPURTreeRootKey] as? [String: Any]
    }
    func full() -> FoundAlert?? {
      guard let root = timed("AlertFullRead", { read(Self.defaultMaxDepth) }) else { return nil }
      return .some(AlertScan.firstAlert(in: root, maxDepth: Self.defaultMaxDepth).map { describeAlert($0.alert, pid: pid) })
    }
    guard let shallow = timed("AlertRead", { read(AlertScan.shallowDepth) }) else { return full() }
    guard let found = AlertScan.firstAlert(in: shallow, maxDepth: AlertScan.shallowDepth) else { return .some(nil) }
    if found.maybeCut, let deep = full(), let alert = deep { return .some(alert) }
    return .some(describeAlert(found.alert, pid: pid))
  }

  func treeHeaders(_ tree: [String: Any], backend: String, pid: Int32) -> [String: String] {
    [
      "X-IPU-Backend": backend,
      "X-IPU-Node-Count": "\(tree[IPURTreeNodeCountKey] ?? 0)",
      "X-IPU-Depth": "\(tree[IPURTreeDepthKey] ?? 0)",
      "X-IPU-Truncated": ((tree[IPURTreeTruncatedKey] as? Bool) == true) ? "1" : "0",
      "X-IPU-Extension-Calls": "\(tree[IPURTreeExtensionCallsKey] ?? 0)",
      "X-IPU-Pid": "\(pid)",
    ]
  }

  // MARK: - Gestures

  /// Selects synthesis or the public coordinate API before dispatch. A failure
  /// after dispatch stops; it never authorizes a second backend to repeat input.
  func gesture(
    _ name: String,
    synthesized: () -> String?,
    fallback: (XCUIApplication) -> Void
  ) throws -> HTTPResponse {
    let backend = try InputDispatch.once(name,
      synthesisAvailable: IPURBridge.eventSynthesisAvailable(),
      synthesized: { timed("Synthesize", synthesized) }, fallback: {
      let application = foreground().application
      let issuesBefore = recordedIssues.count
      var exception: String?
      IPURBridge.performWithoutQuiescence(application) {
        exception = IPURBridge.catchException { fallback(application) }
        IPURBridge.invalidateRequestCache()
      }
      if let exception {
        return exception
      }
      if recordedIssues.count > issuesBefore {
        return recordedIssues.last
      }
      return nil
    })
    return .value(NSNull(), headers: ["X-IPU-Gesture": backend == .synthesized ? "synthesized" : "xcui-coordinate"])
  }

  func coordinate(_ application: XCUIApplication, _ point: CGPoint) -> XCUICoordinate {
    application.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
      .withOffset(CGVector(dx: point.x, dy: point.y))
  }

  func tap(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let point = CGPoint(x: try requiredNumber(body, "x"), y: try requiredNumber(body, "y"))
    return try gesture("tap", synthesized: { IPURBridge.synthesizeTap(at: point, pid: 0) }) { app in
      coordinate(app, point).tap()
    }
  }

  func swipe(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let start = CGPoint(x: try requiredNumber(body, "x1"), y: try requiredNumber(body, "y1"))
    let end = CGPoint(x: try requiredNumber(body, "x2"), y: try requiredNumber(body, "y2"))
    let duration = max(0.05, (number(body, "duration_ms") ?? 300) / 1000)
    return try gesture("swipe", synthesized: {
      IPURBridge.synthesizeDrag(from: start, to: end, duration: duration, pid: 0)
    }) { app in
      coordinate(app, start).press(forDuration: 0.05, thenDragTo: coordinate(app, end))
    }
  }

  func longPress(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let point = CGPoint(x: try requiredNumber(body, "x"), y: try requiredNumber(body, "y"))
    let duration = max(0.05, (number(body, "duration_ms") ?? 1000) / 1000)
    return try gesture("longpress", synthesized: {
      IPURBridge.synthesizeLongPress(at: point, duration: duration, pid: 0)
    }) { app in
      coordinate(app, point).press(forDuration: duration)
    }
  }

  /// A short drag with a slow release, for moving a list without a long fling.
  /// Use the same current-app admission as other Sprint touch input. Never fall
  /// back to a second gesture after an uncertain delivery.
  func preciseScroll(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let start = CGPoint(x: try requiredNumber(body, "x1"), y: try requiredNumber(body, "y1"))
    let end = CGPoint(x: try requiredNumber(body, "x2"), y: try requiredNumber(body, "y2"))
    let screen = windowSizePoints()
    let bounds = CGRect(origin: .zero, size: screen)
    guard bounds.contains(start), bounds.contains(end) else {
      throw RunnerError.invalidArgument("scroll points must be inside the current screen")
    }
    let paths = try W3CActions.pointerPaths(ScrollDrag.actions(from: start, to: end)) { _ in .zero }
    if let error = timed("Synthesize", { IPURBridge.synthesizeTouchPaths(paths, name: "ipu-scroll") }) {
      throw RunnerError.failed("scroll delivery is uncertain: \(error)")
    }
    IPURBridge.invalidateRequestCache()
    return .value(NSNull(), headers: ["X-IPU-Gesture": "synthesized-precise-scroll"])
  }

  // MARK: - Text, buttons, apps

  func typeText(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    guard let text = body["text"] as? String else {
      throw RunnerError.invalidArgument("'text' must be a string")
    }
    if text.isEmpty { return .value(NSNull()) }
    let frequency = UInt(max(1, min(1000, number(body, "frequency") ?? 60)))
    return .value(NSNull(), headers: ["X-IPU-Gesture": try dispatchText(text, frequency: frequency)])
  }

  /// Shared by raw text and WebDriver keys. Fallback is chosen only when the
  /// synthesis selectors are absent, before either backend receives text.
  func dispatchText(_ text: String, frequency: UInt) throws -> String {
    let backend = try InputDispatch.once("text",
      synthesisAvailable: IPURBridge.textSynthesisAvailable(),
      synthesized: { IPURBridge.synthesizeText(text, charactersPerSecond: frequency, pid: 0) }, fallback: {
      let application = foreground().application
      let issuesBefore = recordedIssues.count
      var exception: String?
      IPURBridge.performWithoutQuiescence(application) {
        exception = IPURBridge.catchException { application.typeText(text) }
      }
      if let failure = exception ?? (recordedIssues.count > issuesBefore ? recordedIssues.last : nil) {
        return failure
      }
      return nil
    })
    return backend == .synthesized ? "synthesized" : "xcui-typetext"
  }

  func home() throws -> HTTPResponse {
    defer { IPURBridge.invalidateRequestCache() }
    if let exception = IPURBridge.catchException({ XCUIDevice.shared.press(.home) }) {
      throw RunnerError.failed("home failed: \(exception)")
    }
    return .value(NSNull())
  }

  func launch(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let bundle = try requiredString(body, "bundle", "bundleId")
    let application = XCUIApplication(bundleIdentifier: bundle)
    let issuesBefore = recordedIssues.count
    var exception: String?
    IPURBridge.performWithoutQuiescence(application) {
      exception = IPURBridge.catchException { application.activate() }
      IPURBridge.invalidateRequestCache()
    }
    if let failure = exception ?? (recordedIssues.count > issuesBefore ? recordedIssues.last : nil) {
      throw RunnerError.failed("launch \(bundle) failed: \(failure)")
    }
    return .value(["bundle": bundle, "pid": Int(IPURBridge.pid(for: application))])
  }

  func activeApp() throws -> HTTPResponse {
    let target = foreground()
    guard target.pid > 0 else {
      throw RunnerError.notFound("no active application", code: "unknown error")
    }
    return .value([
      "bundleId": target.bundleID.map { $0 as Any } ?? NSNull(),
      "pid": Int(target.pid),
      "activePids": IPURBridge.activeApplicationPIDs(),
    ])
  }

  // MARK: - Screen

  func screenshot(_ request: HTTPRequest) throws -> HTTPResponse {
    let options = try ScreenshotOptions.parse(request.query)
    var png = Data()
    if let exception = IPURBridge.catchException({ png = XCUIScreen.main.screenshot().pngRepresentation }) {
      throw RunnerError.failed("screenshot failed: \(exception)")
    }
    guard !png.isEmpty else { throw RunnerError.failed("screenshot returned no data") }
    guard let options else { return .value(png.base64EncodedString()) }
    var info: NSDictionary?
    guard let image = IPURBridge.fitImage(
      png, maxSide: UInt(options.maxSide ?? 0), png: options.png, quality: options.quality, info: &info)
    else {
      throw RunnerError.failed("the screenshot could not be resized")
    }
    return .value(image.base64EncodedString(),
                  headers: ScreenshotOptions.headers(info as? [String: NSNumber] ?? [:]))
  }

  /// The screen in points as the UI on it is oriented: the interface orientation, never the
  /// physical one (a phone lying on its side reads landscape while its UI stays portrait, and
  /// every tap below y = 390 was refused as off screen).
  func windowSizePoints() -> CGSize {
    ScreenOrientation.size(natural: IPURBridge.screenSizePoints(), interfaceOrientation: IPURBridge.interfaceOrientation())
  }

  func windowSize() -> HTTPResponse {
    let size = windowSizePoints()
    return .value(["width": size.width, "height": size.height])
  }

  // MARK: - Alerts

  struct FoundAlert {
    let node: [String: Any]
    let pid: Int32
    let text: String
    let buttons: [(label: String, rect: CGRect)]
  }

  /// Looks for an XCUIElementTypeAlert in SpringBoard first (system prompts) and then in the
  /// foreground app, using the private AX snapshot. Falls back to XCUI queries when the private
  /// client is unavailable.
  func findAlert() -> FoundAlert? {
    let target = foreground()
    var privateWorked = false
    for pid in alertCandidatePIDs(target: target.pid) {
      let result: FoundAlert??
      if pid == target.pid, let element = target.element {
        // The target's element is already resolved (a view-service sheet is not always in
        // `activeApplications` under its own pid lookup).
        result = alertInTree(element, pid: pid)
      } else {
        result = alertInProcess(pid: pid)
      }
      guard let readable = result else { continue }
      privateWorked = true
      if let alert = readable { return alert }
    }
    if privateWorked {
      // Only the alert routes get here, never plain reads: one full-depth look for a Safari dialog
      // the 12-level scan cannot reach, so a dialog a /source read reported is always answerable.
      if let element = target.element, AlertScan.mayHoldWebDialog(bundleID: target.bundleID) {
        return webDialogAtFullDepth(element, pid: target.pid)
      }
      return nil
    }
    return findAlertWithQueries()
  }

  /// A Safari dialog anywhere in the target's tree (AlertScan.webDialog), read at full depth.
  func webDialogAtFullDepth(_ element: AnyObject, pid: Int32) -> FoundAlert? {
    let tree = timed("AlertWebDialogRead") {
      IPURBridge.wdaTree(
        forAXElement: element, maxDepth: Self.defaultMaxDepth, maxNodes: Self.defaultMaxNodes,
        extensionCallLimit: 0, rememberKey: pid > 0 ? String(pid) : nil)
    }
    guard (tree[IPURTreeOkKey] as? Bool) == true, let root = tree[IPURTreeRootKey] as? [String: Any],
          let dialog = AlertScan.webDialog(in: root) else { return nil }
    return describeAlert(dialog.node, pid: pid)
  }

  /// An alert node (XCUIElementTypeAlert, or a Safari dialog's container: AlertScan) as text
  /// and buttons.
  func describeAlert(_ alert: [String: Any], pid: Int32) -> FoundAlert {
    let described = AlertScan.describe(alert)
    return FoundAlert(node: alert, pid: pid, text: described.text, buttons: described.buttons)
  }

  func findAlertWithQueries() -> FoundAlert? {
    var found: FoundAlert?
    _ = IPURBridge.catchException {
      for application in [XCUIApplication(bundleIdentifier: Self.springBoardBundleID), foreground().application] {
        let alert = application.alerts.firstMatch
        guard alert.exists else { continue }
        let texts = alert.staticTexts.allElementsBoundByIndex.map(\.label).filter { !$0.isEmpty }
        let buttons = alert.buttons.allElementsBoundByIndex.map { ($0.label, $0.frame) }
        found = FoundAlert(
          node: [:], pid: IPURBridge.pid(for: application), text: texts.joined(separator: "\n"),
          buttons: buttons.map { (label: $0.0, rect: $0.1) })
        return
      }
    }
    return found
  }

  func alert() throws -> HTTPResponse {
    guard let alert = findAlert() else {
      throw RunnerError.notFound("no alert is open", code: "no such alert")
    }
    return .value([
      "text": alert.text,
      "buttons": alert.buttons.map(\.label),
      "pid": Int(alert.pid),
    ])
  }

  func alertTap(_ request: HTTPRequest) throws -> HTTPResponse {
    let body = try request.jsonObject()
    let wanted = try requiredString(body, "button", "name")
    guard let alert = findAlert() else {
      throw RunnerError.notFound("no alert is open", code: "no such alert")
    }
    let match = alert.buttons.first { $0.label == wanted }
      ?? alert.buttons.first { $0.label.localizedCaseInsensitiveCompare(wanted) == .orderedSame }
      ?? alert.buttons.first { $0.label.localizedCaseInsensitiveContains(wanted) }
    guard let button = match else {
      throw RunnerError.notFound(
        "alert has no button '\(wanted)' (buttons: \(alert.buttons.map(\.label).joined(separator: ", ")))")
    }
    let point = CGPoint(x: button.rect.midX, y: button.rect.midY)
    _ = try gesture("alert tap", synthesized: { IPURBridge.synthesizeTap(at: point, pid: 0) }) { app in
      coordinate(app, point).tap()
    }
    return .value(["tapped": button.label])
  }
}

// MARK: - Keep awake

extension RunnerTests {
  /// `POST /wda/keepawake {"secs": N}` keeps the phone from auto-locking for the next N seconds
  /// (0 stops at once, at most 900); the daemon renews it while someone is driving the phone, so
  /// a daemon that dies or goes idle lets Auto-Lock take over again on its own.
  /// `GET /wda/keepawake` reports the state. Both also report the lock state, whether a passcode
  /// is set, so the daemon knows whether an unlock can work, and the Auto-Lock setting
  /// (`autoLockSecs`, `autoLockNever`) when ManagedConfiguration answers.
  func keepAwakeResponse(_ request: HTTPRequest) -> HTTPResponse {
    switch request.method {
    case "GET":
      break
    case "POST":
      let body: [String: Any]
      do {
        body = try request.jsonObject()
      } catch {
        return .from(error)
      }
      guard let secs = (body["secs"] as? NSNumber)?.doubleValue, secs.isFinite, secs >= 0 else {
        return .from(RunnerError.invalidArgument("keepawake needs \"secs\": a number of seconds (0 stops)"))
      }
      keepAwake.extend(seconds: min(secs, KeepAwake.maxSeconds))
    default:
      return .error(404, "unknown command", "\(request.method) \(request.path) is not a runner endpoint")
    }
    var value = keepAwake.statusValue()
    if let lock = IPURBridge.screenLockStatus() {
      value["locked"] = lock["locked"]
      value["passcodeEnabled"] = lock["passcodeEnabled"]
    }
    if let autoLock = IPURBridge.autoLockSetting() {
      value["autoLockSecs"] = autoLock["secs"]
      value["autoLockNever"] = autoLock["never"]
    }
    return .value(value)
  }
}

/// Resets the idle timer every `interval` seconds until a deadline. Never acts on a locked phone
/// (a phone its owner just locked must stay locked), and skips a beat when a command ran in the
/// last interval: a tap or a swipe resets the idle timer by itself.
final class KeepAwake {
  static let maxSeconds: TimeInterval = 900
  /// Auto-Lock's shortest setting is 30 s and the screen dims before that; 10 s stays clear of both.
  static let interval: TimeInterval = 10
  /// A beat runs on main between commands; one that takes this long would stall them, so beats
  /// stop for the rest of this runner's life.
  static let slowBeat: TimeInterval = 2

  private let queue = DispatchQueue(label: "ipu.keepawake", qos: .utility)
  private let lock = NSLock()
  private var until: Date?
  private var timer: DispatchSourceTimer?
  private var lastCommand = Date.distantPast
  private var beatQueued = false
  private var disabled: String?
  private var beats = 0
  private var skippedLocked = 0
  private var lastBeat: Date?
  private var lastBeatMs: Int?
  private var lastError: String?

  /// Commands that deliver touches, keys or button presses, which reset the idle timer by
  /// themselves. A tree read, a screenshot or an app launch does not.
  static func isInput(_ path: String) -> Bool {
    let inputSuffixes = [
      "/tap", "/swipe", "/scroll", "/longpress", "/type", "/home", "/actions", "/click", "/value", "/clear",
      "/wda/pressButton", "/wda/homescreen", "/wda/keys", "/wda/unlock", "/alert", "/alert/accept",
      "/alert/dismiss", "/wda/keyboard/dismiss",
    ]
    return inputSuffixes.contains { path.hasSuffix($0) } || path.contains("/wda/element/")
  }

  /// An input command is running: it resets the idle timer itself.
  func noteCommand() {
    lock.lock()
    lastCommand = Date()
    lock.unlock()
  }

  func extend(seconds: TimeInterval) {
    lock.lock()
    defer { lock.unlock() }
    guard seconds > 0 else {
      until = nil
      timer?.cancel()
      timer = nil
      return
    }
    until = Date().addingTimeInterval(seconds)
    guard timer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    // Do not put an idle-reset event ahead of the agent's first command during app launch.
    timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .seconds(1))
    timer.setEventHandler { [weak self] in self?.tick() }
    self.timer = timer
    timer.resume()
  }

  private func tick() {
    lock.lock()
    guard let until, until > Date(), disabled == nil else {
      self.until = nil
      timer?.cancel()
      timer = nil
      lock.unlock()
      return
    }
    let recentCommand = Date().timeIntervalSince(lastCommand) < Self.interval
    let queued = beatQueued
    lock.unlock()
    if recentCommand || queued { return }
    var known = ObjCBool(false)
    let locked = IPURBridge.isScreenLocked(&known)
    if !known.boolValue || locked {
      lock.lock()
      skippedLocked += 1
      lock.unlock()
      return
    }
    lock.lock()
    beatQueued = true
    lock.unlock()
    // On main, between commands: the key press shares XCTest's event channel with taps, and
    // two events at once fail with "only one gesture can be performed at a time".
    DispatchQueue.main.async { [weak self] in self?.beat() }
  }

  private func beat() {
    let started = Date()
    // Re-check on main: the phone may have locked while this beat waited behind a command.
    var known = ObjCBool(false)
    let locked = IPURBridge.isScreenLocked(&known)
    let error = (!known.boolValue || locked) ? nil : IPURBridge.resetIdleTimer()
    let took = Date().timeIntervalSince(started)
    lock.lock()
    defer { lock.unlock() }
    beatQueued = false
    if !known.boolValue || locked {
      skippedLocked += 1
      return
    }
    lastBeatMs = Int(took * 1000)
    if let error {
      lastError = error
    } else {
      beats += 1
      lastBeat = Date()
    }
    if took > Self.slowBeat {
      disabled = String(format: "a keep-awake key press took %.1f s; stopped so it cannot stall commands", took)
      NSLog("ipu-runner: %@", disabled!)
    }
  }

  func statusValue() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let remaining = until.map { max(0, $0.timeIntervalSinceNow) } ?? 0
    var value: [String: Any] = [
      "active": remaining > 0 && disabled == nil,
      "remainingMs": Int(remaining * 1000),
      "intervalMs": Int(Self.interval * 1000),
      "beats": beats,
      "skippedLocked": skippedLocked,
    ]
    if let lastBeat { value["lastBeatAgoMs"] = Int(-lastBeat.timeIntervalSinceNow * 1000) }
    if let lastBeatMs { value["lastBeatMs"] = lastBeatMs }
    if let lastError { value["lastError"] = lastError }
    if let disabled { value["disabled"] = disabled }
    return value
  }
}


// iPhone Sprint additions, Copyright (c) 2026 Floyd Korzan II, MIT.
// Capture and register element handles in one AX traversal. No global idle wait or video stream.
extension RunnerTests {
  /// Optional fixture provisioning, separate from UI control and disabled by default.
  /// Only add-only Photos access is requested. No existing library assets are read or changed.
  func sprintMedia(_ request: HTTPRequest) throws -> HTTPResponse {
    guard ProcessInfo.processInfo.environment["IPU_SPRINT_MEDIA_IMPORT"] == "1" else {
      return .error(403, "disabled", "Media fixture import is disabled; enable it explicitly during setup")
    }
    let authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    if request.method == "GET" {
      return .value(["authorization": authorization.rawValue,
        "job": request.query["id"].flatMap { sprintMediaJobs[$0] } as Any? ?? NSNull()])
    }
    guard request.method == "POST", lockedOnMain() == false else {
      throw RunnerError.failed("Import requires an unlocked phone and POST request")
    }
    let body = try request.jsonObject()
    if body["authorize"] as? Bool == true {
      guard Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") != nil else {
        throw RunnerError.failed("Runner Info.plist is missing the add-only Photos purpose string")
      }
      if authorization == .notDetermined && !sprintMediaAuthorizationRequested {
        sprintMediaAuthorizationRequested = true
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
      }
      return .value(["authorization": authorization.rawValue, "requested": true])
    }
    guard authorization == .authorized || authorization == .limited else {
      throw RunnerError.failed("Add-only Photos authorization is required before import")
    }
    let id = try requiredString(body, "id")
    guard UUID(uuidString: id) != nil else { throw RunnerError.invalidArgument("Invalid import ID") }
    if let existing = sprintMediaJobs[id] { return .value(existing) }
    guard sprintMediaJobs.count < 16 else { throw RunnerError.failed("Fixture import job limit reached") }
    guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded),
      !data.isEmpty, data.count <= 1_000_000 else {
      throw RunnerError.invalidArgument("Fixture must be a base64 video of at most 1 MB")
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sprint-\(id).mp4")
    try data.write(to: url, options: .atomic)
    sprintMediaJobs[id] = ["id": id, "status": "pending"]
    PHPhotoLibrary.shared().performChanges({
      let asset = PHAssetCreationRequest.forAsset()
      asset.creationDate = Date()
      asset.addResource(with: .video, fileURL: url, options: nil)
    }, completionHandler: { success, error in
      DispatchQueue.main.async { [weak self] in
        var job: [String: Any] = ["id": id, "status": success ? "complete" : "failed"]
        if let error = error as NSError? { job["error_domain"] = error.domain; job["error_code"] = error.code }
        self?.sprintMediaJobs[id] = job
        try? FileManager.default.removeItem(at: url)
      }
    })
    return .value(sprintMediaJobs[id]!)
  }

  func sprintObserve() throws -> HTTPResponse {
    guard lockedOnMain() == false else { throw RunnerError.failed("Device is locked or lock state is unknown; unlock it on the phone") }
    let target = foreground()
    let root = try foregroundTree(target, publicFallback: false)
    let screen = windowSizePoints()
    sprintSnapshot = UUID().uuidString
    sprintCapturedAt = ProcessInfo.processInfo.systemUptime
    sprintPID = target.pid
    sprintIDs.removeAll()
    var rows: [[String: Any]] = []
    var canonicalHandles: [NSObject: String] = [:]
    let actionable: Set<String> = ["Button", "Cell", "Link", "Key", "Switch", "TextField", "SecureTextField", "SearchField", "TextView", "Tab", "Icon", "MenuItem", "SegmentedControl"]
    for node in [root] + root.descendants() {
      let kind = node.type.replacingOccurrences(of: "XCUIElementType", with: "")
      guard node.isVisible(screen: screen), rows.count < 600 else { continue }
      let label = node.label ?? node.identifier ?? node.placeholder ?? ""
      guard !label.isEmpty || actionable.contains(kind) else { continue }
      var row: [String: Any] = ["kind": kind, "label": label,
        "rect": ["x": node.rect.origin.x, "y": node.rect.origin.y,
                 "width": node.rect.width, "height": node.rect.height],
        "enabled": node.isEnabled, "focused": node.isFocused]
      if let identifier = node.identifier { row["identifier"] = identifier }
      if let selected = node.isSelected { row["selected"] = selected }
      if let placeholder = node.placeholder, kind != "SecureTextField" { row["placeholder"] = placeholder }
      if let value = node.value, kind != "SecureTextField" { row["value"] = value }
      if actionable.contains(kind), node.isEnabled, node.axElement != nil, sprintIDs.count < 250 {
        let object = node.axElement as? NSObject
        let id = object.flatMap { canonicalHandles[$0] } ?? elements.register(node)
        if let object { canonicalHandles[object] = id }
        sprintIDs.insert(id)
        row["ref"] = id
      }
      rows.append(row)
    }
    return .value(["snapshot": sprintSnapshot, "app": target.bundleID ?? "",
      "width": screen.width, "height": screen.height, "elements": rows,
      "truncated": rows.count >= 600 || sprintIDs.count >= 250, "key_burst": 1, "bound_text": 1, "visual_capture": 1])
  }

  func sprintAct(_ request: HTTPRequest) throws -> HTTPResponse {
    var delivery = "not_sent"
    var inputCount = 0
    do {
    guard lockedOnMain() == false else { throw RunnerError.failed("Device is locked or lock state is unknown; no input dispatched") }
    let body = try request.jsonObject()
    let path = try requiredString(body, "path")
    let allowed: Set<String> = ["/tap", "/type", "/swipe", "/scroll", "/longpress", "/home",
      "/launch", "/wda/keys", "/wda/keyboard/dismiss", "/alert", "/sprint/key-burst", "/sprint/enter-text"]
    let elementClick = path.hasPrefix("/element/") && path.hasSuffix("/click")
    let semanticProbe = path == "/sprint/activation-probe" &&
      ProcessInfo.processInfo.environment["IPU_SEMANTIC_PROBE"] == "1"
    guard allowed.contains(path) || elementClick || semanticProbe else {
      throw RunnerError.invalidArgument("unsupported Sprint action path")
    }
    if path != "/home" && path != "/launch" {
      guard !sprintSnapshot.isEmpty, body["snapshot"] as? String == sprintSnapshot,
        ProcessInfo.processInfo.systemUptime - sprintCapturedAt < 30,
        foreground().pid == sprintPID else {
        throw RunnerError.failed("Screen snapshot is stale; no input dispatched")
      }
    }
    var clickPoint: CGPoint?
    var keyPoints: [NSValue]?
    var textTarget: (String, UINode, String)?
    var semanticTarget: (AnyObject, CGPoint)?
    if semanticProbe {
      guard Self.systemVersion == "26.5", IPURBridge.freshInterfaceOrientation() == 1,
        body["observe"] as? Bool != true,
        let payload = body["body"] as? [String: Any], let id = payload["id"] as? String,
        sprintIDs.contains(id), let stored = elements.node(id), stored.axElement != nil else {
        throw RunnerError.invalidArgument("Activation probe requires the measured OS, portrait and a current tab ref")
      }
      let current = try freshNode(id)
      if let refusal = SemanticActivationAdmission.refusal(bundle: foreground().bundleID,
        age: ProcessInfo.processInfo.systemUptime - sprintCapturedAt,
        stored: stored, current: current, screen: windowSizePoints()) { throw RunnerError.failed(refusal) }
      guard let element = current.axElement else { throw RunnerError.staleElement(id) }
      IPURBridge.invalidateRequestCache()
      guard lockedOnMain() == false, foreground().pid == sprintPID else {
        throw RunnerError.failed("App or lock changed before activation probe; no input sent")
      }
      semanticTarget = (element, current.center)
    }
    if path == "/sprint/enter-text" {
      let payload = body["body"] as? [String: Any] ?? [:]
      guard let id = payload["id"] as? String, sprintIDs.contains(id), let stored = elements.node(id), stored.axElement != nil,
        let text = payload["text"] as? String, !text.isEmpty, text.count <= 2000 else { throw RunnerError.invalidArgument("Bound text requires a current nonsecure field and literal") }
      let current = try freshNode(id)
      if let refusal = SprintTargetAdmission.refusal(stored: stored, current: current, screen: windowSizePoints()) { throw RunnerError.failed(refusal) }
      if let refusal = SprintTargetAdmission.textRefusal(stored: stored, current: current, screen: windowSizePoints(), requireFocus: false) { throw RunnerError.failed(refusal) }
      textTarget = (id, stored, text)
    }
    if path == "/sprint/key-burst" {
      let payload = body["body"] as? [String: Any] ?? [:]
      guard let ids = payload["ids"] as? [String], (2...8).contains(ids.count), sprintPID > 0 else {
        throw RunnerError.invalidArgument("Numeric key bursts require 2–8 current keys")
      }
      var points: [NSValue] = []
      for id in ids {
        guard sprintIDs.contains(id), let stored = elements.node(id), stored.axElement != nil else { throw RunnerError.staleElement(id) }
        let current = try freshNode(id)
        guard SprintTargetAdmission.numericKey(current) else {
          throw RunnerError.invalidArgument("Only numeric/operator Key controls can be grouped")
        }
        if let refusal = SprintTargetAdmission.refusal(stored: stored, current: current, screen: windowSizePoints()) { throw RunnerError.failed(refusal) }
        points.append(NSValue(cgPoint: current.center))
      }
      guard lockedOnMain() == false, foreground().pid == sprintPID else { throw RunnerError.failed("App or lock state changed before numeric keys; no input dispatched") }
      keyPoints = points
    }
    if elementClick {
      let id = String(path.dropFirst("/element/".count).dropLast("/click".count))
      guard !sprintSnapshot.isEmpty, body["snapshot"] as? String == sprintSnapshot,
        sprintIDs.contains(id), foreground().pid == sprintPID else {
        throw RunnerError.staleElement(id)
      }
      guard let stored = elements.node(id), stored.axElement != nil else { throw RunnerError.staleElement(id) }
      let current = try freshNode(id)
      if let refusal = SprintTargetAdmission.refusal(stored: stored, current: current, screen: windowSizePoints()) {
        throw RunnerError.failed(refusal)
      }
      clickPoint = current.center
    }
    // Consume old targets before dispatch. A timeout must never authorize replay.
    sprintSnapshot = ""
    sprintIDs.removeAll()
    let payload = body["body"] as? [String: Any] ?? [:]
    let forwarded = HTTPRequest(method: "POST", path: path, query: [:], headers: [:],
      body: try JSONSerialization.data(withJSONObject: payload))
    if KeepAwake.isInput(path) || semanticProbe { keepAwake.noteCommand() }
    delivery = "unknown"
    let action: HTTPResponse
    if let (element, point) = semanticTarget {
      let report = IPURBridge.semanticActivationProbe(element: element, pid: sprintPID, point: point)
      // Acknowledgement grants no completion verdict. The experiment must read the UI again.
      let attempted = report["attempted"] as? Bool == true
      return .value(report, headers: ["X-Sprint-Delivery": attempted ? "unknown" : "not_sent",
        "X-Sprint-Input-Count": attempted ? "1" : "0"])
    } else if let (id, stored, text) = textTarget {
      var current = try freshNode(id)
      if !current.isFocused {
        inputCount += 1
        try tapPoint(current.center)
        delivery = "applied"
      }
      let deadline = ProcessInfo.processInfo.systemUptime + 1
      while !current.isFocused && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.025)
        current = try freshNode(id)
      }
      guard lockedOnMain() == false, foreground().pid == sprintPID else { throw RunnerError.failed("App or lock changed during focus; no text sent") }
      if let refusal = SprintTargetAdmission.textRefusal(stored: stored, current: current, screen: windowSizePoints(), requireFocus: true) { throw RunnerError.failed(refusal) }
      inputCount += 1
      delivery = "unknown"
      if let failure = IPURBridge.synthesizeText(text, charactersPerSecond: 250, pid: sprintPID) { throw RunnerError.failed(failure) }
      action = .value(NSNull())
    } else if let clickPoint {
      inputCount += 1
      try tapPoint(clickPoint)
      action = .value(NSNull())
    } else if let keyPoints {
      inputCount += keyPoints.count
      if let failure = IPURBridge.synthesizeKeyTaps(keyPoints, pid: sprintPID) { throw RunnerError.failed(failure) }
      action = .value(NSNull())
    } else { inputCount += 1; action = try route(forwarded) }
    guard action.status < 400 else { return action }
    delivery = "applied"
    var response = body["observe"] as? Bool == true ? try sprintObserve() : action
    response.headers["X-Sprint-Input-Count"] = String(inputCount)
    return response
    } catch {
      var response = HTTPResponse.from(error)
      // A failed read AFTER successful input must never erase the delivery receipt.
      response.headers["X-Sprint-Delivery"] = delivery
      response.headers["X-Sprint-Input-Count"] = String(inputCount)
      return response
    }
  }

  /// Register a screen context without querying the AX tree. Screenshot capture
  /// runs on its existing independent lane; pixel-only controls need no AX refs.
  func sprintFrame() throws -> HTTPResponse {
    guard lockedOnMain() == false else { throw RunnerError.failed("Device is locked; no screen context created") }
    let target = foreground()
    let orientation = IPURBridge.freshInterfaceOrientation()
    let screen = ScreenOrientation.size(natural: IPURBridge.screenSizePoints(), interfaceOrientation: orientation)
    return .value(sprintFrameValue(target: target, screen: screen, orientation: orientation))
  }

  private func sprintFrameValue(target: Foreground, screen: CGSize, orientation: Int) -> [String: Any] {
    sprintSnapshot = UUID().uuidString
    sprintCapturedAt = ProcessInfo.processInfo.systemUptime
    sprintPID = target.pid
    sprintIDs.removeAll()
    return ["snapshot": sprintSnapshot, "app": target.bundleID ?? "",
      "width": screen.width, "height": screen.height, "elements": [], "mode": "pixels",
      "orientation": orientation, "visual_capture": 1]
  }

  /// One read replaces the separate frame/lock/image/lock round trips. The
  /// snapshot is issued only after capture passes the live context checks.
  func sprintCapture() throws -> HTTPResponse {
    guard lockedOnMain() == false else { throw RunnerError.failed("Phone locked; no visual capture") }
    let before = foreground()
    let orientation = IPURBridge.freshInterfaceOrientation()
    let screen = ScreenOrientation.size(natural: IPURBridge.screenSizePoints(), interfaceOrientation: orientation)
    var failure: NSString?
    var info: NSDictionary?
    guard let image = autoreleasepool(invoking: {
      IPURBridge.sizedScreenshot(withMaxSide: 1200, png: false, quality: 0.85, info: &info, error: &failure)
    }) else { throw RunnerError.failed("Visual capture unavailable; no screen context created") }
    let lockedAfter = lockedOnMain()
    IPURBridge.invalidateRequestCache()
    let after = foreground()
    let afterOrientation = IPURBridge.freshInterfaceOrientation()
    let afterScreen = ScreenOrientation.size(natural: IPURBridge.screenSizePoints(), interfaceOrientation: afterOrientation)
    if let refusal = SprintCaptureAdmission.refusal(lockedAfter: lockedAfter, beforePID: before.pid, afterPID: after.pid,
      beforeSize: screen, afterSize: afterScreen, beforeOrientation: orientation, afterOrientation: afterOrientation) {
      throw RunnerError.failed(refusal)
    }
    var value = sprintFrameValue(target: after, screen: afterScreen, orientation: afterOrientation)
    value["image"] = image.base64EncodedString()
    return .value(value)
  }
}
