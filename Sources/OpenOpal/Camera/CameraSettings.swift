import Foundation
import Observation

/// Everything the C1's ISP can be told to do, in one observable model.
///
/// Split into two groups that behave very differently:
///  - **hot** settings stream over the XLink control queue and apply within a
///    frame or two.
///  - **cold** settings (resolution, fps) are baked into the device pipeline and
///    require a reboot of the Myriad — roughly 2-5 seconds of black.
@Observable
final class CameraSettings {

    // MARK: - Cold (require pipeline rebuild)

    var outputMode: OutputMode = .fhd1080 { didSet { if oldValue != outputMode { coldSettingChanged() } } }
    var fps: Int = 30                     { didSet { if oldValue != fps { coldSettingChanged() } } }

    /// The C1's sensor is mounted upside down in the housing — Opal's stock
    /// firmware corrects for it, so nobody ever knew. We boot our own pipeline,
    /// so we have to undo it ourselves. Done on the device ISP (free), which is
    /// why it's a cold setting.
    var rotate180 = true                  { didSet { if oldValue != rotate180 { coldSettingChanged() } } }

    /// Preview only. A webcam preview should read like a mirror, but the image
    /// other people see must NOT be mirrored or your text comes out backwards —
    /// so this never touches the frames themselves.
    var mirrorPreview = true { didSet { save() } }

    /// What the virtual camera shows while the camera starts: its boot steps,
    /// or, when off, the extension's camera-off symbol.
    var showStartupScreen = true { didSet { save() } }

    /// Nil follows `mirrorPreview`; set once the user picks a side.
    var mirrorStartupScreen: Bool? { didSet { save() } }

    var startupScreenMirrored: Bool { mirrorStartupScreen ?? mirrorPreview }

    /// Set when a cold setting changed and the pipeline needs a reboot to catch up.
    private(set) var coldDirty = false
    @ObservationIgnored private var coldRevision: UInt64 = 0

    struct ColdConfiguration: Equatable {
        let outputMode: OutputMode
        let fps: Int
        let rotate180: Bool
        fileprivate let revision: UInt64
    }

    var coldConfiguration: ColdConfiguration {
        ColdConfiguration(outputMode: outputMode, fps: fps,
                          rotate180: rotate180, revision: coldRevision)
    }

    /// Only a successful boot of the unchanged request clears pending edits.
    func completeColdConfiguration(_ configuration: ColdConfiguration, opened: Bool) {
        guard opened, configuration == coldConfiguration else { return }
        coldDirty = false
    }

    private func coldSettingChanged() {
        coldRevision += 1
        coldDirty = true
        save()
    }

    /// The IMX582 has no native 1080p mode — its smallest sensor config is 4K.
    /// Every mode below captures 4K and scales on the *device* ISP, because
    /// shipping full 4K NV12 over USB saturates SuperSpeed (~370 MB/s) and costs
    /// ~297ms of latency at only 20fps. Scaling first: ~50ms at a solid 30fps.
    enum OutputMode: String, Codable, CaseIterable, Identifiable {
        case uhd4K   = "4K"
        case fhd1080 = "1080p"
        case hd720   = "720p"

        var id: String { rawValue }

        /// ISP downscale numerator/denominator, or nil to pass 4K straight through.
        var ispScale: (num: Int, den: Int)? {
            switch self {
            case .uhd4K:   return nil
            case .fhd1080: return (1, 2)
            case .hd720:   return (1, 3)
            }
        }

        var pixelSize: (w: Int, h: Int) {
            switch self {
            case .uhd4K:   return (3840, 2160)
            case .fhd1080: return (1920, 1080)
            case .hd720:   return (1280, 720)
            }
        }

        var maxFps: Int { self == .uhd4K ? 30 : 42 }

        /// Honest warning for the mode that looks best on paper and worst in practice.
        var caution: String? {
            self == .uhd4K
                ? "Saturates USB — expect ~300ms latency and dropped frames. Great for stills, poor for calls."
                : nil
        }
    }

    // MARK: - Exposure

    var autoExposure = true { didSet { save() } }
    var exposureUs: Int = 8_000 { didSet { save() } } // 1..33000 µs
    var iso: Int = 400 { didSet { save() } } // 100..1600
    var evCompensation: Int = 0 { didSet { save() } } // -9..9
    var aeLock = false { didSet { save() } }

    /// Opt-in face metering. This runs person segmentation even with bokeh off,
    /// so leave it disabled until the user needs help with a backlit subject.
    /// Move the camera's exposure compensation to light a face well.
    var exposeForFace = true { didSet { save() } }
    /// Brighten the picture and fix a warm tint when the camera's own auto
    /// exposure and auto white balance have hit their limits.
    var lowLightHelp = true { didSet { save() } }
    /// 0 to 1. How much the renderer brightens the dark parts of the picture.
    var shadowLift: Double = 0.5 { didSet { save() } }

    /// Shutter expressed the way a photographer thinks about it.
    var shutterFraction: String {
        exposureUs <= 0 ? "—" : "1/\(Int((1_000_000.0 / Double(exposureUs)).rounded()))"
    }

    /// The sensor can't expose longer than one frame interval.
    var maxExposureUs: Int { min(33_000, Int(1_000_000.0 / Double(max(fps, 1)))) }

    // MARK: - Focus  (the C1 has a real autofocus lens)

    var manualFocus = false { didSet { save() } }
    var lensPosition: Int = 120 { didSet { save() } } // 0..255
    var afMode: AFMode = .continuousVideo { didSet { save() } }

    /// Clamp where autofocus may hunt, in lens-position units. A desk occupies
    /// a narrow band of the lens's travel, so unrestricted AF racks past you to
    /// the far wall and back. Off by default: the right band depends on how far
    /// you sit from the lens.
    var limitAfRange = false { didSet { save() } }
    var afRangeInfinity = 90 { didSet { save() } } // far end
    var afRangeMacro = 160 { didSet { save() } } // near end

    enum AFMode: String, Codable, CaseIterable, Identifiable {
        case auto              = "Auto"
        case continuousVideo   = "Continuous"
        case macro             = "Macro"
        case edof              = "Extended DoF"
        var id: String { rawValue }
    }

    // MARK: - White balance

    var manualWhiteBalance = false { didSet { save() } }
    var whiteBalanceK: Int = 5600 { didSet { save() } } // 1000..12000
    var awbMode: AWBMode = .auto { didSet { save() } }
    var awbLock = false { didSet { save() } }

    enum AWBMode: String, Codable, CaseIterable, Identifiable {
        case auto            = "Auto"
        case incandescent    = "Incandescent"
        case fluorescent     = "Fluorescent"
        case warmFluorescent = "Warm Fluorescent"
        case daylight        = "Daylight"
        case cloudy          = "Cloudy"
        case twilight        = "Twilight"
        case shade           = "Shade"
        var id: String { rawValue }
    }

    // MARK: - Flicker  ("Hz" in Composer)

    /// Fluorescent and LED lights pulse at the mains frequency. If the shutter
    /// isn't a multiple of that pulse, you get rolling bands across the frame.
    /// Pick the frequency of your local grid: 60Hz in the US/Americas, 50Hz in
    /// most of Europe/Asia/Africa.
    /// Auto lets the camera work out the mains frequency. A fixed 60 Hz was
    /// wrong for every country on 50 Hz mains.
    var antiBanding: AntiBanding = .auto { didSet { save() } }

    enum AntiBanding: String, Codable, CaseIterable, Identifiable {
        case off  = "Off"
        case hz50 = "50 Hz"
        case hz60 = "60 Hz"
        case auto = "Auto"
        var id: String { rawValue }

        var hint: String {
            switch self {
            case .hz50: "Europe, Asia, Africa, Australia"
            case .hz60: "North & South America, Japan"
            case .auto: "Let the camera detect it"
            case .off:  "No flicker compensation"
            }
        }
    }

    // MARK: - Image tuning

    var sharpness: Int = 0 { didSet { save() } } // 0..4
    var lumaDenoise: Int = 1 { didSet { save() } } // 0..4
    /// Colour grain is the ugliest part of a dim picture, and smoothing it
    /// costs almost no detail, so this starts at its strongest.
    var chromaDenoise: Int = 4 { didSet { save() } } // 0..4
    var brightness: Int = 0 { didSet { save() } } // -10..10
    var contrast: Int = 0 { didSet { save() } } // -10..10
    var saturation: Int = 0 { didSet { save() } } // -10..10

    // MARK: - Bokeh (host-side; see BokehRenderer)

    var bokehEnabled = false { didSet { save() } }

    /// The one bokeh control a normal person should ever touch: 0 = off, 1 = as
    /// much blur as we can give you. Mapped onto a real f-number underneath,
    /// because that's what the shader wants — but nobody should have to know that
    /// f/1.4 is "more" and f/16 is "less", which is backwards from every other
    /// slider in software.
    var blurAmount: Double {
        get { (16.0 - aperture) / (16.0 - 1.4) }
        set { aperture = 16.0 - newValue.clamped(0, 1) * (16.0 - 1.4) }
    }

    /// Compute the mask for THE frame being rendered, instead of reusing the most
    /// recent one.
    ///
    /// Asynchronous analysis never stalls the frame rate, but it means frame N is
    /// composited with a mask derived from frame N-2 — the mask always describes
    /// where you *were*. That misalignment is the "blur trails me" effect, and no
    /// amount of downstream filtering can fix it, because the data is simply late.
    ///
    /// Waiting costs latency (and some frame rate), and buys exact alignment.
    /// It's the right trade for a video call, where 80ms of latency is invisible
    /// but a blur lagging behind your head is not.
    var syncBokeh = true { didSet { save() } }

    /// Blur everything behind the subject by the same amount, ignoring depth.
    ///
    /// This is the default, and it's the right default. Depth-graded defocus is
    /// more physically correct, but it depends on a monocular depth estimate that
    /// can be wrong about the whole scene — putting a soft patch on a cheek, or
    /// leaving a chunk of wall sharp. A mask can only get the *edge* wrong.
    ///
    /// Dropping depth also removes ~20ms of inference from the frame, which in
    /// synchronous mode is latency you feel. All of that budget goes into a better
    /// mask instead, which is where the visible quality actually lives. This is
    /// essentially what Google Meet does, and it's why Meet looks clean.
    var uniformBlur = true { didSet { save() } }

    /// Which network estimates depth for depth-graded blur. Depth Pro 2 is here
    /// to be compared against Depth Anything, and is only used once its model
    /// has been downloaded (see DepthPro2Installer).
    var depthModel: DepthModel = .depthAnythingV2 { didSet { save() } }

    enum DepthModel: String, Codable, CaseIterable, Identifiable {
        case depthAnythingV2 = "Depth Anything V2"
        case depthPro2       = "Depth Pro 2"
        var id: String { rawValue }
    }

    /// How much compute to spend on the mask. With depth gone, we can afford the
    /// good one — and the mask is now the only thing standing between us and a
    /// clean edge, so it's worth every millisecond.
    var matteQuality: MatteQuality = .accurate { didSet { save() } }

    enum MatteQuality: String, Codable, CaseIterable, Identifiable {
        case fast     = "Fast"
        case balanced = "Balanced"
        case accurate = "Accurate"
        var id: String { rawValue }

        var hint: String {
            switch self {
            case .fast:     "Blocky edges. Only if you're short on CPU."
            case .balanced: "Good compromise."
            case .accurate: "Best edges — hair and glasses. Costs a few ms."
            }
        }
    }
    /// Real lens math: smaller f-number = shallower depth of field.
    var aperture: Double = 2.8 { didSet { save() } } // f/1.4 .. f/16
    /// Where the focal plane sits, as normalized scene depth (0 = near, 1 = far).
    var focusDistance: Double = 0.35 { didSet { save() } }
    /// Follow the subject automatically instead of a fixed focal plane.
    var autoFocusSubject = true { didSet { save() } }
    var apertureShape: ApertureShape = .circular { didSet { save() } }

    enum ApertureShape: String, Codable, CaseIterable, Identifiable {
        case circular  = "Circular"
        case hexagonal = "Hexagonal"
        var id: String { rawValue }
    }

    // MARK: - Status light

    /// Show camera state on the C1's front light. On by default.
    var statusLightEnabled = true { didSet { save() } }
    /// The steady color used while the preview or virtual camera is watched.
    var statusLightColor: StatusLightColor = .white { didSet { save() } }

    enum StatusLightColor: String, Codable, CaseIterable, Identifiable {
        case white   = "White"
        case red     = "Red"
        case green   = "Green"
        case blue    = "Blue"
        case yellow  = "Yellow"
        case cyan    = "Cyan"
        case magenta = "Magenta"
        var id: String { rawValue }
    }

    // MARK: - Saved camera controls

    static let persistenceKey = "cameraSettings.v1"
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var restoring = true

    /// Restore before connecting; missing or invalid values keep the defaults above.
    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        defer { restoring = false; coldDirty = false }
        guard let data = preferences.data(forKey: Self.persistenceKey),
              let saved = try? JSONDecoder().decode(SavedControls.self, from: data),
              saved.version == 1 else { return }
        if let value = saved.outputMode { outputMode = value }
        if let value = saved.fps, (1...outputMode.maxFps).contains(value) { fps = value }
        if let value = saved.rotate180 { rotate180 = value }
        if let value = saved.mirrorPreview { mirrorPreview = value }
        if let value = saved.showStartupScreen { showStartupScreen = value }
        mirrorStartupScreen = saved.mirrorStartupScreen
        if let value = saved.autoExposure { autoExposure = value }
        if let value = saved.exposureUs, (1...maxExposureUs).contains(value) { exposureUs = value }
        if let value = saved.iso, (100...1600).contains(value) { iso = value }
        if let value = saved.evCompensation, (-9...9).contains(value) { evCompensation = value }
        if let value = saved.aeLock { aeLock = value }
        if let value = saved.exposeForFace { exposeForFace = value }
        if let value = saved.lowLightHelp { lowLightHelp = value }
        if let value = saved.shadowLift, (0...1).contains(value) { shadowLift = value }
        if let value = saved.manualFocus { manualFocus = value }
        if let value = saved.lensPosition, (0...255).contains(value) { lensPosition = value }
        // One-shot AUTO is what click-to-focus and face tracking leave behind to
        // hold a focus. Restoring it would start every session with autofocus
        // frozen, so a fresh launch goes back to the default mode instead.
        if let value = saved.afMode, value != .auto { afMode = value }
        if let value = saved.limitAfRange { limitAfRange = value }
        if let value = saved.afRangeInfinity, (0...255).contains(value) { afRangeInfinity = value }
        if let value = saved.afRangeMacro, (0...255).contains(value) { afRangeMacro = value }
        if let value = saved.manualWhiteBalance { manualWhiteBalance = value }
        if let value = saved.whiteBalanceK, (1000...12000).contains(value) { whiteBalanceK = value }
        if let value = saved.awbMode { awbMode = value }
        if let value = saved.awbLock { awbLock = value }
        if let value = saved.antiBanding { antiBanding = value }
        if let value = saved.sharpness, (0...4).contains(value) { sharpness = value }
        if let value = saved.lumaDenoise, (0...4).contains(value) { lumaDenoise = value }
        if let value = saved.chromaDenoise, (0...4).contains(value) { chromaDenoise = value }
        if let value = saved.brightness, (-10...10).contains(value) { brightness = value }
        if let value = saved.contrast, (-10...10).contains(value) { contrast = value }
        if let value = saved.saturation, (-10...10).contains(value) { saturation = value }
        if let value = saved.bokehEnabled { bokehEnabled = value }
        if let value = saved.syncBokeh { syncBokeh = value }
        if let value = saved.uniformBlur { uniformBlur = value }
        if let value = saved.depthModel { depthModel = value }
        if let value = saved.matteQuality { matteQuality = value }
        if let value = saved.aperture, (1.4...16).contains(value) { aperture = value }
        if let value = saved.focusDistance, (0...1).contains(value) { focusDistance = value }
        if let value = saved.autoFocusSubject { autoFocusSubject = value }
        if let value = saved.apertureShape { apertureShape = value }
        if let value = saved.statusLightEnabled { statusLightEnabled = value }
        if let value = saved.statusLightColor { statusLightColor = value }
    }

    private func save() {
        guard !restoring else { return }
        let saved = SavedControls(
            outputMode: outputMode,
            fps: fps,
            rotate180: rotate180,
            mirrorPreview: mirrorPreview,
            showStartupScreen: showStartupScreen,
            mirrorStartupScreen: mirrorStartupScreen,
            autoExposure: autoExposure,
            exposureUs: exposureUs,
            iso: iso,
            evCompensation: evCompensation,
            aeLock: aeLock,
            exposeForFace: exposeForFace,
            lowLightHelp: lowLightHelp,
            shadowLift: shadowLift,
            manualFocus: manualFocus,
            lensPosition: lensPosition,
            afMode: afMode,
            limitAfRange: limitAfRange,
            afRangeInfinity: afRangeInfinity,
            afRangeMacro: afRangeMacro,
            manualWhiteBalance: manualWhiteBalance,
            whiteBalanceK: whiteBalanceK,
            awbMode: awbMode,
            awbLock: awbLock,
            antiBanding: antiBanding,
            sharpness: sharpness,
            lumaDenoise: lumaDenoise,
            chromaDenoise: chromaDenoise,
            brightness: brightness,
            contrast: contrast,
            saturation: saturation,
            bokehEnabled: bokehEnabled,
            syncBokeh: syncBokeh,
            uniformBlur: uniformBlur,
            depthModel: depthModel,
            matteQuality: matteQuality,
            aperture: aperture,
            focusDistance: focusDistance,
            autoFocusSubject: autoFocusSubject,
            apertureShape: apertureShape,
            statusLightEnabled: statusLightEnabled,
            statusLightColor: statusLightColor
        )
        if let data = try? JSONEncoder().encode(saved) {
            preferences.set(data, forKey: Self.persistenceKey)
        }
    }

    /// Optional fields allow older saved settings to inherit newly added defaults.
    private struct SavedControls: Codable {
        var version: Int = 1
        var outputMode: OutputMode?
        var fps: Int?
        var rotate180: Bool?
        var mirrorPreview: Bool?
        var showStartupScreen: Bool?
        var mirrorStartupScreen: Bool?
        var autoExposure: Bool?
        var exposureUs: Int?
        var iso: Int?
        var evCompensation: Int?
        var aeLock: Bool?
        var exposeForFace: Bool?
        var lowLightHelp: Bool?
        var shadowLift: Double?
        var manualFocus: Bool?
        var lensPosition: Int?
        var afMode: AFMode?
        var limitAfRange: Bool?
        var afRangeInfinity: Int?
        var afRangeMacro: Int?
        var manualWhiteBalance: Bool?
        var whiteBalanceK: Int?
        var awbMode: AWBMode?
        var awbLock: Bool?
        var antiBanding: AntiBanding?
        var sharpness: Int?
        var lumaDenoise: Int?
        var chromaDenoise: Int?
        var brightness: Int?
        var contrast: Int?
        var saturation: Int?
        var bokehEnabled: Bool?
        var syncBokeh: Bool?
        var uniformBlur: Bool?
        var depthModel: DepthModel?
        var matteQuality: MatteQuality?
        var aperture: Double?
        var focusDistance: Double?
        var autoFocusSubject: Bool?
        var apertureShape: ApertureShape?
        var statusLightEnabled: Bool?
        var statusLightColor: StatusLightColor?
    }

    // MARK: - Presets

    func resetBokeh() {
        blurAmount = 0.7
        uniformBlur = true
        syncBokeh = true
        matteQuality = .accurate
    }

    func reset() {
        autoExposure = true; evCompensation = 0; aeLock = false
        exposeForFace = true
        lowLightHelp = true
        shadowLift = 0.5
        exposureUs = 8_000; iso = 400
        manualFocus = false; afMode = .continuousVideo; lensPosition = 120
        limitAfRange = false; afRangeInfinity = 90; afRangeMacro = 160
        manualWhiteBalance = false; awbMode = .auto; whiteBalanceK = 5600; awbLock = false
        antiBanding = .auto
        sharpness = 0; lumaDenoise = 1; chromaDenoise = 4
        brightness = 0; contrast = 0; saturation = 0
        statusLightEnabled = true
        statusLightColor = .white
    }
}

enum StatusLightState: Equatable {
    case unavailable
    case off
    case active(CameraSettings.StatusLightColor)
    case degraded

    static func resolve(enabled: Bool, cameraLive: Bool, inUse: Bool,
                        color: CameraSettings.StatusLightColor, isDegraded: Bool) -> Self {
        guard cameraLive else { return .unavailable }
        guard enabled, inUse else { return .off }
        return isDegraded ? .degraded : .active(color)
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}
