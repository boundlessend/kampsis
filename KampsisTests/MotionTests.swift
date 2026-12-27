import Foundation
import Testing
@testable import Kampsis

struct MotionTests {
    private let standardLead = predictionLead(EffectSettings.standard.prediction)

    /// кадры рендера, через которые показанный угол проходит за время `span`
    private func renderedAngles(readings: [LidReading], fps: Double, span: ClosedRange<Double>,
                                fadeOutAngle: Double) -> [(time: Double, angle: Double, progress: Double)] {
        var estimate = LidEstimate.unknown
        var smoother = ProgressSmoother.resting
        var next = 0
        var frames: [(Double, Double, Double)] = []
        for tick in Int(span.lowerBound * fps)...Int(span.upperBound * fps) {
            let moment = Double(tick) / fps
            while next < readings.count, readings[next].time <= moment + 1e-9 {
                estimate = estimate.receiving(readings[next], leadLimit: standardLead)
                next += 1
            }
            guard let angle = estimate.degrees(at: moment, leadLimit: standardLead) else { continue }
            smoother = smoother.approaching(foldProgress(angle: angle, fadeOutAngle: fadeOutAngle), at: moment)
            frames.append((moment, angle, smoother.value))
        }
        return frames
    }

    /// датчик шлёт только изменения угла, округлённые до градуса
    private func quantizedReadings(times: [Double], angle: (Double) -> Double) -> [LidReading] {
        var readings: [LidReading] = []
        for time in times {
            let degrees = angle(time).rounded()
            if readings.last?.degrees != degrees { readings.append(LidReading(degrees: degrees, time: time)) }
        }
        return readings
    }

    @Test(arguments: [60.0, 120.0])
    func slowSteppedClosingMovesEveryFrameWithoutJumps(fps: Double) {
        for speed in [0.5, 1, 2, 4, 6, 10] {
            for reportRate in [speed, 10] {
                let times = (0...Int(8 * reportRate)).map { Double($0) / reportRate }
                let readings = quantizedReadings(times: times) { 100 - $0 * speed }
                let frames = renderedAngles(readings: readings, fps: fps, span: 0...8, fadeOutAngle: 110)
                let shown = frames.map { 110 - $0.progress * (110 - fullyFoldedAngle) }
                let steps = zip(shown, shown.dropFirst()).enumerated()
                    .filter { frames[$0.offset].time >= 3 }
                    .map { $0.element.0 - $0.element.1 }
                let context = "\(speed)°/с, \(fps) fps, отчёты \(reportRate) Гц"
                #expect(steps.max()! <= speed / fps * 3, "скачок на ступеньке датчика: \(context)")
                #expect(steps.min()! >= -0.001, "закрытие откатилось назад: \(context)")
                let frozen = Double(steps.filter { abs($0) < 0.001 }.count) / Double(steps.count)
                #expect(frozen < 0.05, "медленное движение замирает между отсчётами: \(context)")
            }
        }
    }

    @Test(arguments: [0.25, 0.5, 1.0, 2.0])
    func glideEndsExactlyAtLastReading(interval: Double) {
        var estimate = LidEstimate.unknown
        for step in 0...6 {
            estimate = estimate.receiving(LidReading(degrees: 100 - Double(step), time: Double(step) * interval), leadLimit: standardLead)
        }
        let start = 6 * interval
        var previous = estimate.degrees(at: start, leadLimit: standardLead)!
        let frameCount = Int(120 * (interval + 1))
        for index in stride(from: 1, through: frameCount, by: 1) {
            let angle = estimate.degrees(at: start + Double(index) / 120, leadLimit: standardLead)!
            #expect(angle >= 94, "угол ушёл дальше последнего отсчёта")
            #expect(angle <= previous + 0.00001)
            previous = angle
        }
        #expect(abs(previous - 94) < 0.00001)
    }

    @Test func coastBridgesTenHertzReportsAndSettles() {
        var estimate = LidEstimate.unknown
        for (degrees, time) in [(120.0, 0.0), (117, 0.1), (114, 0.2)] {
            estimate = estimate.receiving(LidReading(degrees: degrees, time: time), leadLimit: standardLead)
        }
        #expect(abs(estimate.degrees(at: 0.25, leadLimit: standardLead)! - 112.5) < 0.01)
        #expect(abs(estimate.degrees(at: 0.29, leadLimit: standardLead)! - 111.3) < 0.01)
        #expect(abs(estimate.degrees(at: 0.7, leadLimit: standardLead)! - 114) < 0.01)
        #expect(abs(estimate.closingSpeed(at: 0.25) - 30) < 0.001)
        #expect(estimate.closingSpeed(at: 0.5) == 0, "устаревшая скорость не расширяет запас захвата")

        estimate = estimate.receiving(LidReading(degrees: 117, time: 0.3), leadLimit: standardLead)
        #expect(estimate.degrees(at: 0.35, leadLimit: standardLead)! > 117, "разворот крышки должен сразу менять направление")

        estimate = estimate.receiving(LidReading(degrees: 100, time: 2), leadLimit: standardLead)
        #expect(estimate.degrees(at: 2.05, leadLimit: standardLead)! == 100, "после паузы старая скорость не используется")
    }

    @Test func predictionStaysNearTheSensor() {
        let estimate = LidEstimate.unknown
            .receiving(LidReading(degrees: 90, time: 0), leadLimit: standardLead)
            .receiving(LidReading(degrees: 20, time: 0.1), leadLimit: standardLead)
        for tick in 10...100 {
            #expect((16...20).contains(estimate.degrees(at: Double(tick) / 100, leadLimit: standardLead)!))
        }
    }

    @Test func lateReportDoesNotReverseClosingLid() {
        let estimate = LidEstimate.unknown
            .receiving(LidReading(degrees: 120, time: 0), leadLimit: standardLead)
            .receiving(LidReading(degrees: 117, time: 0.1), leadLimit: standardLead)
        var previous = 117.0
        for tick in 1...14 {
            let angle = estimate.degrees(at: 0.1 + Double(tick) / 100, leadLimit: standardLead)!
            #expect(angle <= previous)
            previous = angle
        }
    }

    /// крышку быстро закрывают до 43°, держат и так же быстро открывают; отчёты с неровным шагом
    @Test(arguments: [60.0, 120.0])
    func fastSweepNeverRecoils(fps: Double) {
        let pattern = [0.097, 0.096, 0.113, 0.095, 0.112]
        var times: [Double] = []
        var time = 10.0
        while time < 16 {
            times.append(time)
            time += pattern[times.count % pattern.count]
        }
        func ease(_ share: Double) -> Double {
            let clamped = share.clamped(to: 0...1)
            return clamped * clamped * (3 - 2 * clamped)
        }
        let readings = quantizedReadings(times: times) { time in
            if time < 13 { return 109 - 66 * ease((time - 10.5) / 2.2) }
            return 43 + 66 * ease((time - 13.4) / 1.8)
        }
        let frames = renderedAngles(readings: readings, fps: fps, span: 10...16, fadeOutAngle: 110)
        for (index, frame) in frames.enumerated() {
            let lastReading = readings.last { $0.time <= frame.time }!
            #expect(abs(frame.angle - lastReading.degrees) <= 4.00001)
            guard index > 0 else { continue }
            let previous = frames[index - 1].progress
            if (11.0...12.5).contains(frame.time) {
                #expect(frame.progress + 0.00001 >= previous, "закрытие откатилось на \(frame.time)")
            }
            if (13.9...15.0).contains(frame.time) {
                #expect(frame.progress - 0.00001 <= previous, "открытие откатилось на \(frame.time)")
            }
        }
    }

    @Test(arguments: [60.0, 120.0])
    func smootherFollowsWithinFiftyMillisecondsWithoutOvershoot(fps: Double) {
        let fiftyMilliseconds = Int(fps / 20)
        var smoother = ProgressSmoother.resting.approaching(0, at: 0)
        for index in stride(from: 1, through: fiftyMilliseconds, by: 1) {
            smoother = smoother.approaching(0.8, at: Double(index) / fps)
            #expect((0...0.8).contains(smoother.value))
        }
        #expect(smoother.value >= 0.76)
        for index in stride(from: 1, through: fiftyMilliseconds, by: 1) {
            smoother = smoother.approaching(0, at: 0.05 + Double(index) / fps)
            #expect(smoother.value >= 0)
        }
        #expect(smoother.value <= 0.04)
    }

    @Test func angleMapsToProgressWithinLimits() {
        #expect(foldProgress(angle: 123, fadeOutAngle: 110) == 0)
        #expect(foldProgress(angle: 110, fadeOutAngle: 110) == 0)
        #expect(abs(foldProgress(angle: 62.5, fadeOutAngle: 110) - 0.5) < 0.001)
        #expect(foldProgress(angle: 15, fadeOutAngle: 110) == 1)
        #expect(foldProgress(angle: 0, fadeOutAngle: 110) == 1)
        #expect(foldProgress(angle: .nan, fadeOutAngle: 110) == 0)
        #expect(foldProgress(angle: 50, fadeOutAngle: 10) == 0)
    }

    @Test func anticipationRunsFurtherAheadOfTheSensor() {
        var timid = LidEstimate.unknown
        var bold = LidEstimate.unknown
        for (degrees, time) in [(120.0, 0.0), (117, 0.1), (114, 0.2)] {
            timid = timid.receiving(LidReading(degrees: degrees, time: time), leadLimit: predictionLead(0))
            bold = bold.receiving(LidReading(degrees: degrees, time: time), leadLimit: predictionLead(1))
        }
        let exact = timid.degrees(at: 0.25, leadLimit: predictionLead(0))!
        let ahead = bold.degrees(at: 0.25, leadLimit: predictionLead(1))!
        #expect(exact == 114, "без опережения показывается последний отсчёт")
        #expect(ahead < exact - 1, "смелое предугадывание уходит дальше по закрытию")
    }

    @Test func paceBendsProgressButKeepsItsEnds() {
        for pace in [-1.0, 0, 1] {
            #expect(pacedProgress(0, pace: pace) == 0)
            #expect(pacedProgress(1, pace: pace) == 1)
        }
        #expect(pacedProgress(0.4, pace: 0) == 0.4)
        #expect(pacedProgress(0.4, pace: 1) < 0.1, "медленный темп оставляет экран светлым дольше")
        #expect(pacedProgress(0.4, pace: -1) > 0.7)
    }

    @Test func demoFoldsAndReturnsToOpen() {
        #expect(demoProgress(elapsed: 0) == 0)
        #expect(abs(demoProgress(elapsed: demoDuration / 2) - 0.83) < 0.0001)
        #expect(demoProgress(elapsed: demoDuration) < 0.0001)
    }

    @Test func previewUsesSliderOrLiveAngle() {
        #expect(abs(previewProgress(usesLid: false, manualAngle: 59, liveAngle: 100, fadeOutAngle: 80) - 21.0 / 65) < 0.0001)
        #expect(abs(previewProgress(usesLid: true, manualAngle: 59, liveAngle: 55, fadeOutAngle: 80) - 25.0 / 65) < 0.0001)
        #expect(previewProgress(usesLid: true, manualAngle: 20, liveAngle: nil, fadeOutAngle: 80) == 0)
        #expect(initialPreviewAngle(fadeOutAngle: 110) == 80)
    }

    @Test func chimeRingsOncePerNoticeableFold() {
        let sequence: [(Double, Bool)] = [(0, false), (0.02, false), (0, false), (0.4, false), (0.1, false),
                                          (0, true), (0, false), (0.5, false)]
        var latch = ChimeLatch.disarmed
        for (progress, rings) in sequence {
            let result = latch.after(progress: progress)
            #expect(result.rings == rings, "прогресс \(progress)")
            latch = result.latch
        }
        #expect(latch.armed)
        #expect(!ChimeLatch.disarmed.after(progress: 0).rings)
    }

    @Test func choosingLookKeepsBehaviorAndTracksEdits() {
        var current = EffectSettings.standard
        current.isOn = false
        current.chimeOnOpen = true
        current.fadeOutAngle = 80
        current.toggleShortcut = ToggleShortcut(keyCode: 35, modifiers: [.control, .shift])
        for look in Look.allCases {
            var chosen = current.applying(look)
            #expect(chosen.look == look)
            #expect(!chosen.isOn)
            #expect(chosen.chimeOnOpen)
            #expect(chosen.fadeOutAngle == 80)
            #expect(!chosen.isCustomized)
            chosen.blur += 0.05
            #expect(chosen.isCustomized)
            #expect(!chosen.applying(look).isCustomized)
        }
        let reset = current.applying(.matte).resettingAppearance()
        #expect(reset.look == EffectSettings.standard.look)
        #expect(reset.fadeOutAngle == EffectSettings.standard.fadeOutAngle)
        #expect(!reset.isOn)
        #expect(reset.chimeOnOpen)
        #expect(reset.toggleShortcut == current.toggleShortcut)
    }

    @Test func storedValuesAreClamped() {
        var settings = EffectSettings.standard
        settings.fadeOutAngle = 0
        settings.bend = 4
        settings.blur = -3
        settings.dimming = .nan
        settings.toggleShortcut = ToggleShortcut(keyCode: 0, modifiers: [.shift])
        settings.pace = 5
        settings.prediction = 5
        let restored = settings.sanitized()
        #expect(restored.fadeOutAngle == 60)
        #expect(restored.bend == 1)
        #expect(restored.blur == 0)
        #expect(restored.dimming == Look.soft.dimming)
        #expect(restored.toggleShortcut == .standard)
        #expect(restored.pace == 1)
        #expect(restored.prediction == 1)
    }

    @Test func languageStartsInEnglishAndPreservesTheChoiceOnRelaunch() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.register(defaults: ["AppleLanguages": ["ru"]])
        prepareAppLanguage(in: defaults, domain: suite)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"])
        defaults.set(["ru"], forKey: "AppleLanguages")
        let relaunched = try #require(UserDefaults(suiteName: suite))
        prepareAppLanguage(in: relaunched, domain: suite)
        #expect(relaunched.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["ru"])
    }

    @Test @MainActor func namedLooksPreserveBehaviorAndSurviveRelaunch() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let state = AppState(store: prefs)
        state.settings = .standard
        (state.settings.bend, state.settings.blur, state.settings.dimming, state.settings.pace) = (0.25, 0.6, 0.8, -0.5)
        try state.saveLook(named: "  Вечер  ")
        for name in [" ", "ВЕЧЕР", "два\nслова", String(repeating: "а", count: 61)] {
            #expect(throws: SavedLookFailure.self) { try state.saveLook(named: name) }
        }
        let next = AppState(store: prefs)
        let saved = try #require(next.savedLooks.first)
        #expect(next.savedLooks.count == 1 && saved.name == "Вечер")
        var other = EffectSettings.standard.applying(.matte)
        other.isOn = false
        other.prediction = 0.75
        other.fadeOutAngle = 91
        other.chimeOnOpen = true
        next.settings = other
        next.captureMode = .dimOnly
        next.applyLook(saved)
        (other.bend, other.blur, other.dimming, other.pace) = (0.25, 0.6, 0.8, -0.5)
        #expect(next.settings == other)
        #expect(try loadSettings(from: prefs) == other)
        #expect(next.captureMode == .dimOnly)
        try next.removeLook(saved)
        #expect(AppState(store: prefs).savedLooks.isEmpty)
        let malformed = Data("invalid".utf8)
        prefs.set(malformed, forKey: "saved-looks-v1")
        let damaged = AppState(store: prefs)
        #expect(damaged.savedLooksProblem != nil)
        #expect(throws: SavedLookFailure.self) { try damaged.saveLook(named: "День") }
        #expect(prefs.data(forKey: "saved-looks-v1") == malformed)
    }

    @Test @MainActor func launchFailureRestoresSavedMode() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let state = AppState(store: prefs)
        state.showsCaptureIndicator = false
        state.captureMode = .live
        state.captureLaunchPending = true
        state.captureMode = .snapshot
        state.restoreLaunch(previousIndicator: nil, previousMode: .live, reason: "test")
        #expect(!state.captureLaunchPending && state.wantsTerminalCapture)
        #expect(AppState(store: prefs).captureMode == .live)
        state.captureMode = .dimOnly
        state.restoreLaunch(previousIndicator: nil, previousMode: .live, reason: "test")
        #expect(AppState(store: prefs).capturePausedByUser)
        prefs.set("unrecognized-mode", forKey: "capture-mode")
        let unknown = AppState(store: prefs)
        unknown.captureMode = .live
        unknown.restoreLaunch(previousIndicator: nil, previousMode: nil, reason: "test")
        #expect(prefs.string(forKey: "capture-mode") == "unrecognized-mode")
    }

    @Test @MainActor func iconVisibilityPersistsWithoutChangingEffectSettings() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        #expect(!state.showsDockIcon)
        #expect(state.showsMenuBarIcon)
        #expect(state.showsCaptureIndicator)
        #expect(state.captureMode == .snapshot)
        let custom = EffectSettings.standard.applying(.matte)
        state.settings = custom
        state.showsDockIcon = true
        state.showsMenuBarIcon = false
        state.showsCaptureIndicator = false
        state.captureMode = .frozen
        let relaunched = AppState(store: try #require(UserDefaults(suiteName: suite)))
        #expect(relaunched.showsDockIcon)
        #expect(!relaunched.showsMenuBarIcon)
        #expect(!relaunched.showsCaptureIndicator)
        #expect(relaunched.captureMode == .frozen)
        #expect(relaunched.settings == custom)
        defaults.set("unknown", forKey: "capture-mode")
        let unrecognized = AppState(store: defaults)
        #expect(unrecognized.captureMode == nil)
        #expect(unrecognized.captureModeProblem != nil)
        #expect(unrecognized.settings == custom)
        #expect(!unrecognized.wantsTerminalCapture)
        relaunched.captureMode = .snapshot
        #expect(!relaunched.wantsTerminalCapture)
        relaunched.captureMode = .live
        #expect(relaunched.wantsTerminalCapture)
        defaults.removeObject(forKey: "capture-mode")
        let previousInstallation = AppState(store: defaults)
        #expect(previousInstallation.captureMode == .live)
        #expect(defaults.string(forKey: "capture-mode") == "live")
    }

    @Test @MainActor func settingsSurviveRelaunchAndCorruptionPausesUntilExplicitReset() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(try loadSettings(from: defaults) == .standard)
        let custom = EffectSettings.standard.applying(.deep)
        saveSettings(custom, to: defaults)
        #expect(try loadSettings(from: defaults) == custom)
        defaults.set(Data("не json".utf8), forKey: "effect-settings")
        #expect(throws: SettingsFailure.self) { try loadSettings(from: defaults) }
        defaults.set("не данные", forKey: "effect-settings")
        #expect(throws: SettingsFailure.self) { try loadSettings(from: defaults) }
        defaults.set(Data("не json".utf8), forKey: "effect-settings")
        let paused = AppState(store: defaults)
        #expect(!paused.settings.isOn)
        #expect(!paused.canUseEffect)
        #expect(paused.settingsProblem != nil)
        #expect(defaults.data(forKey: "effect-settings") == Data("не json".utf8))
        paused.resetUnreadableSettings()
        #expect(paused.canUseEffect)
        #expect(!paused.settings.isOn)
        #expect(try loadSettings(from: defaults) == paused.settings)
    }
}
