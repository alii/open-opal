import CoreVideo
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "com.openopal", category: "device")

/// Owns the Opal C1: discovery, the XLink connection, the frame pump, and the
/// control queue.
///
/// Connecting **takes the camera over**. The C1 normally runs Opal's flashed
/// firmware, which presents an ordinary UVC webcam to macOS. Booting our own
/// pipeline replaces that firmware in RAM, so the system "Opal C1" camera
/// disappears for as long as we hold the device. Releasing it reboots back into
/// UVC within about five seconds. Nothing is written to flash — this is fully
/// reversible, and the camera is never at risk of being bricked.
@Observable
@MainActor
final class OpalDevice {

    enum State: Equatable {
        case searching
        case notFound
        case connecting
        case streaming
        case failed(String)

        var isLive: Bool { self == .streaming }
    }

    private(set) var state: State = .searching
    private(set) var sensorName = ""
    private(set) var resolution = (w: 0, h: 0)
    private(set) var usbSpeed = ""
    /// True when the camera came up on a USB 2 link. USB 2 carries about 40 MB
    /// a second, and 1080p at 30 fps is 93, so the camera can only send about
    /// 13 frames a second. A USB-C plug pushed in slowly, a USB 2 cable, or a
    /// hub will all do this.
    private(set) var usbIsSlow = false

    /// Live numbers straight from the device, so the UI never has to guess.
    private(set) var telemetry = Telemetry()

    struct Telemetry {
        var latencyMs: Double = 0
        var fps: Double = 0
        var exposureUs: Int = 0
        var iso: Int = 0
        var lensPosition: Int = 0
        var colorTempK: Int = 0
    }

    /// Handed a fresh NV12 frame, already wrapped in an IOSurface-backed
    /// CVPixelBuffer ready for Metal. **Called on the capture thread**, not the
    /// main actor — hop yourself if you need to.
    var onFrame: ((CVPixelBuffer, Double) -> Void)?

    /// Invalidates callbacks and tracking for manual and watchdog restarts.
    var onDisconnect: (() -> Void)?

    /// The frame path lives entirely off the main actor: depthai delivers frames
    /// on its own thread, and bouncing every one through the main actor just to
    /// copy bytes would put a 30Hz memcpy of 3MB behind whatever the UI is doing.
    private var sink = FrameSink(callback: nil)

    /// The takeover, narrated with real numbers — firmware size, USB
    /// re-enumeration states, pipeline graph, handshake, first frame. Shown in
    /// the connecting overlay, because a 4-second spinner that could instead say
    /// "uploading 15MB of firmware to a VPU" is a wasted 4 seconds.
    private(set) var bootLog: [String] = []

    private let bootSink = BootLogSink()
    private var handle: OpaquePointer?
    private(set) var isConnecting = false
    private var telemetryTimer: Timer?
    /// A close still in flight. Connecting waits for it, so two XLink sessions
    /// never fight over one camera.
    private var closing: Task<Void, Never>?

    init() {
        opal_set_boot_logger(opalBootLogTrampoline,
                             Unmanaged.passUnretained(bootSink).toOpaque())
        bootSink.onLine = { [weak self] line in
            // Kept on disk, so `log show` can say where a slow start went.
            log.notice("boot \(line, privacy: .public)")
            Task { @MainActor in self?.bootLog.append(line) }
        }
    }

    // MARK: - Discovery

    struct Discovered: Identifiable, Hashable {
        let mxid: String
        let name: String
        let usable: Bool
        var id: String { mxid }
    }

    /// Scans USB through XLink, which takes a while and can block behind a
    /// stuck close, so it never runs on the main actor.
    nonisolated static func discover() -> [Discovered] {
        var infos = [OpalDeviceInfo](repeating: OpalDeviceInfo(), count: 8)
        let n = infos.withUnsafeMutableBufferPointer { opal_list_devices($0.baseAddress, 8) }
        return (0..<Int(n)).map { i in
            var info = infos[i]
            let mxid = withUnsafeBytes(of: &info.mxid) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            let name = withUnsafeBytes(of: &info.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            return Discovered(mxid: mxid, name: name, usable: info.usable)
        }
    }

    // MARK: - Lifecycle

    /// Connects, retrying while the device settles.
    ///
    /// When we release the C1 it reboots back into its stock UVC firmware, and
    /// for a few seconds it sits in BOOTLOADER state — present on the bus, but
    /// not ready to be booted again. Quitting and relaunching (or hitting ⌘R)
    /// lands squarely in that window, and grabbing the device mid-reboot kills
    /// the XLink stream outright ("Couldn't read data from stream: __bootloader").
    /// So: wait for it, don't fail on it.
    func connect(settings: CameraSettings) async {
        guard handle == nil, !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        lastSettings = settings

        state = .searching
        bootLog.removeAll()
        let began = Date()

        if let closing {
            await closing.value
            self.closing = nil
        }

        // After 20 seconds, say the camera is missing, but keep looking. It used
        // to stop here for good, so a camera plugged back in a little later
        // stayed dark until the app was restarted.
        let missingAfter = Date().addingTimeInterval(20)
        var found: Discovered?

        while found == nil {
            let devices = await Task.detached(priority: .userInitiated) { Self.discover() }.value
            // A device still in BOOTLOADER is mid-reboot: it'll be ready shortly.
            if let ready = devices.first(where: { $0.usable }) {
                found = ready
                break
            }
            if state != .notFound, Date() >= missingAfter { state = .notFound }
            try? await Task.sleep(for: state == .notFound ? .seconds(2) : .milliseconds(700))
        }
        guard let target = found else { return }

        state = .connecting
        log.notice("camera found after \(Date().timeIntervalSince(began), format: .fixed(precision: 2)) s, booting pipeline onto \(target.mxid, privacy: .public)")

        let coldConfiguration = settings.coldConfiguration
        var cfg = OpalPipelineConfig()
        if let scale = coldConfiguration.outputMode.ispScale {
            cfg.ispNum = Int32(scale.num)
            cfg.ispDen = Int32(scale.den)
            cfg.keep4K = false
        } else {
            cfg.keep4K = true
        }
        cfg.fps = Int32(coldConfiguration.fps)
        cfg.orientation = coldConfiguration.rotate180 ? OPAL_ORIENT_ROTATE_180 : OPAL_ORIENT_NORMAL

        // opal_open boots the Myriad and blocks for a couple of seconds, so keep
        // it off the main actor or the whole UI stalls mid-connect.
        //
        // The callback context is the FrameSink, not self: frames arrive on the
        // capture thread, and handing a main-actor object to C would be a lie.
        sink = FrameSink(callback: onFrame)
        let mxid = target.mxid

        // The device can still slip into a reboot between discovery and open, so
        // a single attempt isn't enough — retry a few times before giving up.
        let args = OpenArgs(cfg: cfg, sink: sink)

        let tuningBlob = Self.discoverTuningBlob()
        if let tuningBlob { log.info("tuning blob: \(tuningBlob, privacy: .public)") }

        var opened: OpaquePointer?
        var lastError = ""
        for attempt in 1...4 {
            opened = await Task.detached(priority: .userInitiated) {
                // Both C strings must outlive the call, so the closures nest
                // rather than letting a withCString pointer escape.
                HandleBox(mxid.withCString { mx in
                    withOptionalCString(tuningBlob) { blob in
                        var cfg = args.cfg
                        cfg.tuningBlobPath = blob
                        return opal_open(mx, cfg, opalFrameTrampoline, args.ctx)
                    }
                })
            }.value.handle
            if opened != nil { break }

            lastError = String(cString: opal_last_error())
            log.warning("open attempt \(attempt) failed: \(lastError, privacy: .public)")
            try? await Task.sleep(for: .seconds(2))
        }

        settings.completeColdConfiguration(coldConfiguration, opened: opened != nil)

        guard let opened else {
            log.error("open failed: \(lastError, privacy: .public)")
            state = .failed(lastError.isEmpty ? "Could not open the camera." : lastError)
            return
        }

        handle = opened
        readInfo()
        // The previous session's last frame is long gone; without this the
        // watchdog sees a stale heartbeat and reboots the new stream at once.
        sink.stampFrame()
        state = .streaming
        apply(settings)
        if settings.statusLightEnabled {
            setLight(.green)
            playLightSignal(.ready)
        }
        startTelemetry()
        // Dimensions come from the first delivered frame, which has not arrived
        // yet at this point, so claiming "0x0" here is just wrong. The renderer
        // logs the real size when it allocates.
        log.notice("connected after \(Date().timeIntervalSince(began), format: .fixed(precision: 2)) s: \(self.sensorName, privacy: .public) over \(self.usbSpeed, privacy: .public), \(settings.fps) fps requested")
    }

    /// Release the camera without blocking the main actor.
    ///
    /// opal_close joins the capture thread and resets the Myriad. After an
    /// unplug, DepthAI can wait in there forever on a USB transfer that will
    /// never complete; on the main actor that froze the whole app. So close in
    /// the background, and stop waiting after a few seconds so a dead camera
    /// can't wedge the next connect. An abandoned close just leaks its handle.
    func disconnect() {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        state = .searching
        onDisconnect?()
        guard let handle else { return }
        self.handle = nil
        let box = HandleBox(handle, sink: sink)
        closing = Task { [weak self] in
            let closed = await Self.close(box, timeout: 5)
            if !closed {
                log.warning("camera did not close within 5s; continuing without it")
                self?.bootLog.append("[close] camera did not respond; continuing without it")
            }
        }
    }

    /// For app termination: try to close cleanly so the camera returns to its
    /// stock mode, but never hold up quitting for more than `timeout`.
    func shutdown(timeout: TimeInterval = 2) {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        state = .searching
        onDisconnect?()
        guard let handle else { return }
        self.handle = nil
        let box = HandleBox(handle, sink: sink)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            withExtendedLifetime(box) { opal_close(box.handle) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Runs opal_close off the main actor. Returns false if it was still
    /// blocked after `timeout`; the close keeps running and finishes or not.
    private nonisolated static func close(_ box: HandleBox, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                withExtendedLifetime(box) { opal_close(box.handle) }
                once.resume(true)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(false)
            }
        }
    }

    /// Cold settings (resolution/fps) live in the device pipeline, so changing
    /// them means rebooting the Myriad rather than sending a control message.
    func rebuildPipeline(settings: CameraSettings) async {
        disconnect()
        await connect(settings: settings)
    }

    /// An ISP tuning blob to load, or nil for DepthAI's defaults.
    ///
    /// The blob is the ISP's calibration for one sensor and lens — metering
    /// curves, colour matrices, noise handling — and it is where most of the
    /// difference in auto-exposure and auto-white-balance behaviour lives.
    ///
    /// Deliberately narrow. A blob fitted to one sensor is wrong for another,
    /// and the sensor is not known until after the pipeline boots, so there is
    /// no safe moment to guess. Rather than hunt for vendor files and pick by
    /// filename — which hands an IMX582 owner the IMX378 calibration — this
    /// reads only what you put here yourself:
    ///
    ///     ~/Library/Application Support/OpenOpal/tuning/
    ///
    /// One `.bin` is a clear instruction. Several is ambiguous, so the defaults
    /// are used and the ambiguity is logged rather than resolved by guesswork.
    static func discoverTuningBlob() -> String? {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }

        let dir = support.appendingPathComponent("OpenOpal/tuning", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }

        let blobs = names.filter { $0.hasSuffix(".bin") }.sorted()
            .map { dir.appendingPathComponent($0).path }
            .filter { fm.isReadableFile(atPath: $0) }

        switch blobs.count {
        case 0: return nil
        case 1: return blobs[0]
        default:
            Logger(subsystem: "com.openopal", category: "device").warning(
                "\(blobs.count) tuning blobs in \(dir.path, privacy: .public); cannot tell which matches this camera, so using DepthAI defaults. Leave one.")
            return nil
        }
    }

    // MARK: - Controls

    /// `holdingFocus` keeps the lens where a click put it, whatever mode is
    /// chosen, by asking for one-shot autofocus.
    /// `whiteBalanceK` replaces auto white balance with that setting, without
    /// touching what the user saved. See `LowLightAssist`. `exposureSteps` is
    /// added to the user's exposure compensation. See `FaceExposure`.
    func apply(_ s: CameraSettings, holdingFocus: Bool = false, whiteBalanceK: Int? = nil,
               exposureSteps: Int = 0) {
        guard let handle else { return }
        var c = OpalControls()

        c.autoExposure   = s.autoExposure
        c.exposureUs     = Int32(s.exposureUs)
        c.iso            = Int32(s.iso)
        c.evCompensation = Int32(min(max(s.evCompensation + exposureSteps, -9), 9))
        c.aeLock         = s.aeLock

        c.manualFocus  = s.manualFocus
        c.lensPosition = Int32(s.lensPosition)
        c.limitAfRange     = s.limitAfRange
        c.afRangeInfinity  = Int32(s.afRangeInfinity)
        c.afRangeMacro     = Int32(s.afRangeMacro)
        c.afMode = switch s.afMode {
        case .auto:            OPAL_AF_AUTO
        case .continuousVideo: OPAL_AF_CONTINUOUS_VIDEO
        case .macro:           OPAL_AF_MACRO
        case .edof:            OPAL_AF_EDOF
        }
        if holdingFocus { c.afMode = OPAL_AF_AUTO }

        c.manualWhiteBalance = s.manualWhiteBalance || whiteBalanceK != nil
        c.whiteBalanceK      = Int32(s.manualWhiteBalance ? s.whiteBalanceK : whiteBalanceK ?? s.whiteBalanceK)
        c.awbLock            = s.awbLock
        c.awbMode = switch s.awbMode {
        case .auto:            OPAL_AWB_AUTO
        case .incandescent:    OPAL_AWB_INCANDESCENT
        case .fluorescent:     OPAL_AWB_FLUORESCENT
        case .warmFluorescent: OPAL_AWB_WARM_FLUORESCENT
        case .daylight:        OPAL_AWB_DAYLIGHT
        case .cloudy:          OPAL_AWB_CLOUDY
        case .twilight:        OPAL_AWB_TWILIGHT
        case .shade:           OPAL_AWB_SHADE
        }

        c.antiBanding = switch s.antiBanding {
        case .off:  OPAL_AB_OFF
        case .hz50: OPAL_AB_50HZ
        case .hz60: OPAL_AB_60HZ
        case .auto: OPAL_AB_AUTO
        }

        c.sharpness     = Int32(s.sharpness)
        c.lumaDenoise   = Int32(s.lumaDenoise)
        c.chromaDenoise = Int32(s.chromaDenoise)
        c.brightness    = Int32(s.brightness)
        c.contrast      = Int32(s.contrast)
        c.saturation    = Int32(s.saturation)

        opal_set_controls(handle, c)
    }

    func triggerAutofocus() {
        guard let handle else { return }
        opal_trigger_autofocus(handle)
    }

    /// The camera's front light. Cheap to call often: the bridge sends only a change.
    func setLight(_ color: CameraSettings.StatusLightColor?) {
        guard let handle else { return }
        let colors: Int32 = switch color {
        case nil:             0
        case .some(.white):   OPAL_LIGHT_RED | OPAL_LIGHT_GREEN | OPAL_LIGHT_BLUE
        case .some(.red):     OPAL_LIGHT_RED
        case .some(.green):   OPAL_LIGHT_GREEN
        case .some(.blue):    OPAL_LIGHT_BLUE
        case .some(.yellow):  OPAL_LIGHT_RED | OPAL_LIGHT_GREEN
        case .some(.cyan):    OPAL_LIGHT_GREEN | OPAL_LIGHT_BLUE
        case .some(.magenta): OPAL_LIGHT_RED | OPAL_LIGHT_BLUE
        }
        opal_set_light(handle, UInt8(colors))
    }

    enum LightSignal {
        case ready
        case degraded
        case error
    }

    func playLightSignal(_ signal: LightSignal) {
        guard let handle else { return }
        let code: Int32 = switch signal {
        case .ready:    OPAL_LIGHT_ANIM_HEARTBEAT
        case .degraded: OPAL_LIGHT_ANIM_BREATHE
        case .error:    OPAL_LIGHT_ANIM_ERROR
        }
        opal_play_light_animation(handle, UInt8(code))
    }

    /// Meter the whole picture again, after a click pointed metering at a spot.
    /// The camera keeps a region until it is given another: one left behind in
    /// a dark corner was measured to make skin half as bright again.
    func meterWholePicture() {
        guard let handle else { return }
        opal_set_exposure_region(handle, 0, 0, 1, 1)
    }

    /// Tap-to-focus: point the AF and AE metering at a spot in the frame.
    func focus(at point: CGPoint, boxSize: CGFloat = 0.18) {
        guard let handle else { return }
        let half = boxSize / 2
        opal_set_focus_region(handle,
                              Float(max(0, min(1 - boxSize, point.x - half))),
                              Float(max(0, min(1 - boxSize, point.y - half))),
                              Float(boxSize), Float(boxSize))
    }

    // MARK: - Telemetry

    private func readInfo() {
        guard let handle else { return }
        var name = [CChar](repeating: 0, count: 64)
        var speed: Int32 = 0, w: Int32 = 0, h: Int32 = 0
        if opal_get_info(handle, &name, 64, &speed, &w, &h) {
            sensorName = String(cString: name)
            resolution = (Int(w), Int(h))
            usbIsSlow = speed > 0 && speed < 3
            if usbIsSlow {
                log.warning("the camera is on a USB 2 link, which is too slow for 1080p at 30 fps")
            }
            usbSpeed = switch speed {
            case 4: "SuperSpeed+"
            case 3: "SuperSpeed"
            case 2: "High Speed"
            default: "USB"
            }
        }
        // Show the part people recognise. "LCM48" is Luxonis's name for the
        // module carrying the 48MP IMX582; earlier cameras report their sensor
        // directly and carry the 12MP IMX378 instead.
        switch sensorName {
        case "LCM48":  sensorName = "Sony IMX582 (48MP)"
        case "IMX582": sensorName = "Sony IMX582 (48MP)"
        case "IMX378": sensorName = "Sony IMX378 (12MP)"
        case "IMX538": sensorName = "Sony IMX538"
        default: break
        }
    }

    private func startTelemetry() {
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollTelemetry() }
        }
    }

    private var lastSettings: CameraSettings?
    private var watchdogRebooting = false

    /// Reboot the camera if the stream has gone quiet while we believe we're
    /// live. Detects the silently-dead capture thread, USB power-downs, and
    /// firmware hangs alike — anything that stops frames without an error path.
    private func watchdog() {
        guard state == .streaming, !watchdogRebooting else { return }
        let last = sink.lastFrameAt
        guard last > 0, CFAbsoluteTimeGetCurrent() - last > 3.0 else { return }

        watchdogRebooting = true
        log.warning("watchdog: no frames for 3s — rebooting the camera")
        bootLog.append("[watch] stream stalled (no frames for 3 s) — rebooting camera")

        Task { @MainActor in
            defer { watchdogRebooting = false }
            guard let settings = lastSettings else { return }
            if settings.statusLightEnabled {
                playLightSignal(.error)
                try? await Task.sleep(for: .milliseconds(950))
            }
            disconnect()
            await connect(settings: settings)
        }
    }

    private var telemetryLoggedAt = Date.distantPast

    private func pollTelemetry() {
        watchdog()
        guard let handle else { return }
        var t = OpalTelemetry()
        guard opal_get_telemetry(handle, &t) else { return }
        telemetry = Telemetry(latencyMs: t.latencyMsP50,
                              fps: t.fps,
                              exposureUs: Int(t.reportedExposureUs),
                              iso: Int(t.reportedIso),
                              lensPosition: Int(t.reportedLensPosition),
                              colorTempK: Int(t.reportedColorTempK))
        // What the camera's own auto exposure and white balance settled on.
        // Without this a dark or tinted picture cannot be told apart from a
        // camera that has simply run out of light.
        let now = Date()
        if now.timeIntervalSince(telemetryLoggedAt) >= 5 {
            telemetryLoggedAt = now
            log.info("camera chose exposure \(self.telemetry.exposureUs / 1000) ms, ISO \(self.telemetry.iso), white balance \(self.telemetry.colorTempK) K, at \(self.telemetry.fps, format: .fixed(precision: 1)) fps")
        }
        if resolution.w == 0 { readInfo() }
    }
}

/// Receives frames on depthai's capture thread and turns them into Metal-ready
/// pixel buffers. Deliberately not actor-isolated — this is the hot path.
private final class FrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolSize = (w: 0, h: 0)

    /// Immutable for this pipeline, even if an old close outlives the next boot.
    let callback: ((CVPixelBuffer, Double) -> Void)?

    init(callback: ((CVPixelBuffer, Double) -> Void)?) {
        self.callback = callback
    }

    /// When the last frame arrived, host clock. The watchdog compares this
    /// against now: the capture thread dies SILENTLY when a USB read errors
    /// (idle power-down is the classic trigger), and without a heartbeat the
    /// app just shows the last frame forever.
    var lastFrameAt: CFAbsoluteTime { lock.withLock { _lastFrameAt } }
    private var _lastFrameAt: CFAbsoluteTime = 0
    func stampFrame() { lock.withLock { _lastFrameAt = CFAbsoluteTimeGetCurrent() } }

    /// Copies the NV12 planes into an IOSurface-backed CVPixelBuffer. This is
    /// the *only* copy in the whole path: from here the data reaches Metal as
    /// two textures with no colour conversion, and can go on to the virtual
    /// camera without the CPU touching it again.
    func ingest(y: UnsafePointer<UInt8>, yStride: Int,
                uv: UnsafePointer<UInt8>, uvStride: Int,
                width: Int, height: Int, latencyMs: Double) {
        guard let pb = buffer(width: width, height: height) else { return }

        CVPixelBufferLockBaseAddress(pb, [])
        if let dstY = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for row in 0..<height {
                memcpy(dstY.advanced(by: row * stride), y.advanced(by: row * yStride), width)
            }
        }
        if let dstUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for row in 0..<(height / 2) {
                memcpy(dstUV.advanced(by: row * stride), uv.advanced(by: row * uvStride), width)
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        stampFrame()
        callback?(pb, latencyMs)
    }

    private func buffer(width: Int, height: Int) -> CVPixelBuffer? {
        lock.lock()
        if pool == nil || poolSize != (width, height) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                // IOSurface-backed so Metal — and later the virtual camera —
                // can read the same memory without another copy.
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil,
                                    [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
                                    attrs as CFDictionary, &p)
            pool = p
            poolSize = (width, height)
        }
        let p = pool
        lock.unlock()

        guard let p else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, p, &pb)
        return pb
    }
}

/// Receives boot-log lines from the bridge's internal threads and forwards them
/// to whoever's listening. Unretained by C, but it lives as long as OpalDevice,
/// which lives as long as the app.
private final class BootLogSink: @unchecked Sendable {
    var onLine: (@Sendable (String) -> Void)?
}

private func opalBootLogTrampoline(line: UnsafePointer<CChar>?,
                                   ctx: UnsafeMutableRawPointer?) {
    guard let line, let ctx else { return }
    let sink = Unmanaged<BootLogSink>.fromOpaque(ctx).takeUnretainedValue()
    sink.onLine?(String(cString: line))
}

/// OpaquePointer isn't Sendable, but the depthai handle genuinely is safe to
/// move: the bridge guards it internally, and we only ever hand it back to C.
/// Resumes a continuation at most once, whichever of two racers gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ c: CheckedContinuation<Bool, Never>) { continuation = c }
    func resume(_ value: Bool) {
        lock.withLock {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}

private struct HandleBox: @unchecked Sendable {
    let handle: OpaquePointer?
    let sink: FrameSink?
    init(_ h: OpaquePointer?, sink: FrameSink? = nil) {
        handle = h
        self.sink = sink
    }
}

/// The C config and retained frame callback context are safe to pass off-main.
private struct OpenArgs: @unchecked Sendable {
    let cfg: OpalPipelineConfig
    let sink: FrameSink
    var ctx: UnsafeMutableRawPointer { Unmanaged.passUnretained(sink).toOpaque() }
}

/// C callback -> Swift, on depthai's capture thread. `ctx` is the unretained
/// FrameSink; it outlives every frame because opal_close() joins the capture
/// thread before anything is torn down.
private func opalFrameTrampoline(y: UnsafePointer<UInt8>?, yStride: Int,
                                 uv: UnsafePointer<UInt8>?, uvStride: Int,
                                 width: Int32, height: Int32,
                                 hostTimeNs: Int64, latencyMs: Double,
                                 ctx: UnsafeMutableRawPointer?) {
    guard let y, let uv, let ctx else { return }
    let sink = Unmanaged<FrameSink>.fromOpaque(ctx).takeUnretainedValue()
    sink.ingest(y: y, yStride: yStride, uv: uv, uvStride: uvStride,
                width: Int(width), height: Int(height), latencyMs: latencyMs)
}

/// `withCString` for an optional path: passes NULL through rather than making
/// every call site duplicate itself for the nil case.
private func withOptionalCString<R>(_ s: String?,
                                    _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let s else { return body(nil) }
    return s.withCString { body($0) }
}
