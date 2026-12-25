import Foundation

/// Hardware-free regression test. Compile alongside CameraSettings.swift.
@main
struct CameraSettingsPersistenceTests {
    static func main() throws {
        checkColdConfigurationCompletion()
        checkStatusLightPolicy()
        let preferences = MemoryPreferences()
        let initial = CameraSettings(preferences: preferences)
        precondition(initial.statusLightEnabled && initial.statusLightColor == .white)
        initial.statusLightEnabled = false
        initial.statusLightColor = .blue
        precondition(initial.showStartupScreen && initial.startupScreenMirrored)
        initial.mirrorPreview = false
        precondition(!initial.startupScreenMirrored)
        initial.mirrorStartupScreen = true
        initial.showStartupScreen = false
        let pinned = CameraSettings(preferences: preferences)
        precondition(!pinned.showStartupScreen && pinned.startupScreenMirrored && !pinned.mirrorPreview)
        precondition(!initial.coldDirty)

        initial.manualFocus = true
        initial.lensPosition = 187
        initial.brightness = -3
        initial.autoExposure = false
        initial.exposureUs = 12_000
        initial.iso = 800
        initial.manualWhiteBalance = true
        initial.whiteBalanceK = 4200
        initial.antiBanding = .hz50
        initial.outputMode = .hd720
        initial.fps = 40
        initial.mirrorPreview = false
        initial.exposeForFace = false
        precondition(initial.coldDirty)

        let restored = CameraSettings(preferences: preferences)
        precondition(restored.manualFocus && restored.lensPosition == 187)
        precondition(restored.brightness == -3)
        precondition(!restored.autoExposure && restored.exposureUs == 12_000 && restored.iso == 800)
        precondition(restored.manualWhiteBalance && restored.whiteBalanceK == 4200)
        precondition(restored.antiBanding == .hz50 && !restored.exposeForFace)
        precondition(restored.outputMode == .hd720 && restored.fps == 40)
        precondition(!restored.mirrorPreview && !restored.coldDirty)
        precondition(!restored.statusLightEnabled && restored.statusLightColor == .blue)

        restored.reset()
        precondition(restored.exposeForFace && restored.antiBanding == .auto)
        let reset = CameraSettings(preferences: preferences)
        precondition(!reset.manualFocus && reset.lensPosition == 120 && reset.brightness == 0)
        precondition(reset.autoExposure && reset.exposureUs == 8000)
        precondition(reset.exposeForFace && reset.antiBanding == .auto)
        precondition(reset.statusLightEnabled && reset.statusLightColor == .white)

        // Blur-only changes must save immediately, without another camera
        // control change accidentally triggering the write for them.
        let blur = CameraSettings(preferences: preferences)
        blur.bokehEnabled = true
        precondition(CameraSettings(preferences: preferences).bokehEnabled)
        blur.blurAmount = 0.4
        precondition(abs(CameraSettings(preferences: preferences).blurAmount - 0.4) < 0.000001)
        blur.syncBokeh = false
        precondition(!CameraSettings(preferences: preferences).syncBokeh)
        blur.uniformBlur = false
        precondition(!CameraSettings(preferences: preferences).uniformBlur)
        blur.matteQuality = .fast
        precondition(CameraSettings(preferences: preferences).matteQuality == .fast)
        precondition(CameraSettings(preferences: preferences).depthModel == .depthAnythingV2)
        blur.depthModel = .depthPro2
        precondition(CameraSettings(preferences: preferences).depthModel == .depthPro2)
        blur.focusDistance = 0.7
        precondition(CameraSettings(preferences: preferences).focusDistance == 0.7)
        blur.autoFocusSubject = false
        precondition(!CameraSettings(preferences: preferences).autoFocusSubject)
        blur.apertureShape = .hexagonal
        precondition(CameraSettings(preferences: preferences).apertureShape == .hexagonal)
        blur.shadowLift = 0.2
        let restoredBlur = CameraSettings(preferences: preferences)
        precondition(restoredBlur.shadowLift == 0.2 && restoredBlur.bokehEnabled)
        precondition(abs(restoredBlur.blurAmount - 0.4) < 0.000001)
        precondition(!restoredBlur.syncBokeh && !restoredBlur.uniformBlur && restoredBlur.matteQuality == .fast)
        precondition(restoredBlur.focusDistance == 0.7 && !restoredBlur.autoFocusSubject)
        precondition(restoredBlur.apertureShape == .hexagonal && !restoredBlur.coldDirty)

        restoredBlur.resetBokeh()
        let resetBlur = CameraSettings(preferences: preferences)
        precondition(abs(resetBlur.blurAmount - 0.7) < 0.000001)
        precondition(resetBlur.uniformBlur && resetBlur.syncBokeh && resetBlur.matteQuality == .accurate)
        resetBlur.bokehEnabled = false
        precondition(!CameraSettings(preferences: preferences).bokehEnabled)

        func restore(_ json: String) -> CameraSettings {
            preferences.set(Data(json.utf8), forKey: CameraSettings.persistenceKey)
            return CameraSettings(preferences: preferences)
        }
        let partial = restore(#"{"version":1,"brightness":4,"mirrorPreview":false}"#)
        precondition(partial.brightness == 4 && partial.lensPosition == 120)
        precondition(partial.showStartupScreen && partial.mirrorStartupScreen == nil)
        precondition(!partial.startupScreenMirrored)
        precondition(partial.exposeForFace)
        precondition(!partial.bokehEnabled && partial.aperture == 2.8)
        precondition(partial.syncBokeh && partial.uniformBlur && partial.matteQuality == .accurate)
        precondition(partial.focusDistance == 0.35 && partial.autoFocusSubject)
        precondition(partial.apertureShape == .circular && partial.shadowLift == 0.5)
        precondition(partial.statusLightEnabled && partial.statusLightColor == .white)
        let invalid = restore(#"{"version":1,"brightness":999,"lensPosition":-1,"fps":0,"iso":99999,"exposureUs":-1,"contrast":2}"#)
        precondition(invalid.brightness == 0 && invalid.lensPosition == 120 && invalid.fps == 30)
        precondition(invalid.iso == 400 && invalid.exposureUs == 8000 && invalid.contrast == 2)
        let invalidBlur = restore(#"{"version":1,"bokehEnabled":true,"aperture":999,"focusDistance":-1,"shadowLift":2,"brightness":4}"#)
        precondition(invalidBlur.bokehEnabled && invalidBlur.brightness == 4)
        precondition(invalidBlur.aperture == 2.8 && invalidBlur.focusDistance == 0.35 && invalidBlur.shadowLift == 0.5)
        for json in ["not JSON", #"{"version":1,"lensPosition":"wrong type"}"#,
                     #"{"version":1,"afMode":"unknown"}"#,
                     #"{"version":2,"brightness":4}"#] {
            let fallback = restore(json)
            precondition(fallback.brightness == 0 && fallback.lensPosition == 120 && !fallback.coldDirty)
        }
        print("Camera settings: passed persistence, defaults, invalid-data, and cold-boot completion checks")
    }
    private static func checkStatusLightPolicy() {
        precondition(StatusLightState.resolve(
            enabled: true, cameraLive: false, inUse: true,
            color: .white, isDegraded: false) == .unavailable)
        precondition(StatusLightState.resolve(
            enabled: false, cameraLive: true, inUse: true,
            color: .white, isDegraded: false) == .off)
        precondition(StatusLightState.resolve(
            enabled: true, cameraLive: true, inUse: false,
            color: .white, isDegraded: true) == .off)
        precondition(StatusLightState.resolve(
            enabled: true, cameraLive: true, inUse: true,
            color: .cyan, isDegraded: false) == .active(.cyan))
        precondition(StatusLightState.resolve(
            enabled: true, cameraLive: true, inUse: true,
            color: .magenta, isDegraded: false) == .active(.magenta))
        precondition(StatusLightState.resolve(
            enabled: true, cameraLive: true, inUse: true,
            color: .white, isDegraded: true) == .degraded)
    }

    private static func checkColdConfigurationCompletion() {
        let settings = CameraSettings(preferences: MemoryPreferences())
        settings.outputMode = .hd720
        settings.fps = 40
        settings.rotate180 = false
        let requested = settings.coldConfiguration
        precondition(requested.outputMode == .hd720 && requested.fps == 40 && !requested.rotate180)

        // A failed open leaves the same request available for an explicit retry.
        settings.completeColdConfiguration(requested, opened: false)
        precondition(settings.coldDirty && settings.coldConfiguration == requested)
        settings.brightness = 3
        settings.completeColdConfiguration(requested, opened: true)
        precondition(!settings.coldDirty)

        let edits: [(CameraSettings) -> Void] = [
            { $0.outputMode = .fhd1080 },
            { $0.fps = 30 },
            { $0.rotate180 = true }
        ]
        for edit in edits {
            let opening = settings.coldConfiguration
            edit(settings)
            precondition(settings.coldDirty && settings.coldConfiguration != opening)
            settings.completeColdConfiguration(opening, opened: true)
            precondition(settings.coldDirty)
            let latest = settings.coldConfiguration
            settings.completeColdConfiguration(latest, opened: false)
            precondition(settings.coldDirty)
            settings.completeColdConfiguration(latest, opened: true)
            precondition(!settings.coldDirty)
        }

        // Reverting a field is still a new revision, not the old boot's request.
        let opening = settings.coldConfiguration
        settings.fps = 40
        settings.fps = opening.fps
        precondition(settings.coldConfiguration != opening)
        settings.completeColdConfiguration(opening, opened: true)
        precondition(settings.coldDirty)

        let latest = settings.coldConfiguration
        settings.outputMode = latest.outputMode
        settings.fps = latest.fps
        settings.rotate180 = latest.rotate180
        precondition(settings.coldConfiguration == latest)
        settings.completeColdConfiguration(latest, opened: true)
        precondition(!settings.coldDirty)
    }
}

/// Exercise real JSON persistence without changing the user's preference domain.
private final class MemoryPreferences: UserDefaults {
    private var stored: [String: Data] = [:]
    override func data(forKey defaultName: String) -> Data? { stored[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { stored[defaultName] = value as? Data }
}
