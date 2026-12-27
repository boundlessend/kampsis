import AppKit
import ScreenCaptureKit
import Carbon
import Testing
@testable import Kampsis

struct DecisionTests {
    @Test func loginLaunchIsReadFromTheOpenApplicationEvent() {
        #expect(!isLoginLaunch(nil))
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        #expect(!isLoginLaunch(event))
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        #expect(isLoginLaunch(event))
    }
    /// крышка приоткрыта до 80°, всё разрешено, захвата ещё нет
    private let ready = EffectSnapshot(
        isOn: true, screenAccess: true, suspended: false, builtInDisplay: true, demo: false,
        measuredAngle: 80, fadeOutAngle: 110, closingSpeed: 0, progress: foldProgress(angle: 80, fadeOutAngle: 110),
        movedRecently: true, captureFailed: false, rendererBroken: false, phase: .idle,
        stopScheduled: false, hasFrame: false
    )

    private func with(_ change: (inout EffectSnapshot) -> Void) -> EffectSnapshot {
        var snapshot = ready
        change(&snapshot)
        return snapshot
    }

    @Test func closingLidStartsCaptureAtAnyAngle() {
        let resting = with { $0.measuredAngle = 130; $0.fadeOutAngle = 60; $0.progress = 0 }
        #expect(planEffect(resting) == [], "неподвижная крышка вне запаса захват не включает")
        #expect(planEffect(with { $0.measuredAngle = 130; $0.fadeOutAngle = 60; $0.progress = 0; $0.closingSpeed = 20 })
            == [.beginCapture], "крышка пошла вниз: захват прогревается заранее")
        #expect(planEffect(with { $0.measuredAngle = 66; $0.fadeOutAngle = 60; $0.progress = 0 }) == [.beginCapture],
                "в запасе над углом исчезновения захват держится и без движения")
    }

    @Test func singleSnapshotWaitsForTheFoldInsteadOfPrewarming() {
        let approaching = with {
            $0.captureMode = .snapshot
            $0.measuredAngle = 130; $0.fadeOutAngle = 60; $0.progress = 0; $0.closingSpeed = 20
        }
        #expect(planEffect(approaching) == [])
        #expect(planEffect(with { $0.captureMode = .snapshot }) == [.beginCapture])
        #expect(!captureAllowed(with { $0.captureMode = nil; $0.demo = true }))
    }

    @Test func captureGatesOverrideDemo() {
        #expect(captureAllowed(ready))
        #expect(!captureAllowed(with { $0.measuredAngle = 123 }))
        #expect(!captureAllowed(with { $0.measuredAngle = 0 }))
        #expect(!captureAllowed(with { $0.measuredAngle = nil }))
        #expect(captureAllowed(with { $0.measuredAngle = nil; $0.demo = true }))
        #expect(!captureAllowed(with { $0.isOn = false; $0.demo = true }))
        #expect(!captureAllowed(with { $0.screenAccess = false; $0.demo = true }))
        #expect(!captureAllowed(with { $0.suspended = true; $0.demo = true }))
        #expect(!captureAllowed(with { $0.builtInDisplay = false; $0.demo = true }))
    }

    @Test func freshSnapshotAfterCrossingThreshold() {
        for phase in [CapturePhase.starting, .running] {
            let atBoundary = with {
                $0.captureMode = .snapshot
                $0.phase = phase
                $0.progress = 0
                $0.measuredAngle = $0.fadeOutAngle
                $0.hasFrame = phase == .running
            }
            #expect(planEffect(atBoundary) == [.endCapture])
        }
        #expect(planEffect(with { $0.captureMode = .snapshot; $0.phase = .stopping }) == [])
        #expect(planEffect(with { $0.captureMode = .snapshot }) == [.beginCapture])
    }

    @Test func dimOnlyNeverRequestsCaptureAndFollowsPace() {
        for demo in [true, false] {
            let dim = with { $0.captureMode = .dimOnly; $0.demo = demo }
            #expect(!captureAllowed(dim))
            #expect(planEffect(dim).isEmpty)
        }
        var settings = EffectSettings.standard
        settings.dimming = 0.8
        #expect(shadeOpacity(progress: 0, settings: settings) == 0)
        #expect(shadeOpacity(progress: 0.5, settings: settings) == 0.4)
        settings.pace = -1
        #expect(shadeOpacity(progress: 0.5, settings: settings) > 0.4)
        #expect(shadeOpacity(progress: 1, settings: settings) == 0.8)
    }

    @MainActor private final class ForbiddenCapture: ScreenCapturing {
        var frames: FrameSlot { Issue.record("unexpected frames"); return FrameSlot() }
        var hasScreenAccess: Bool { Issue.record("unexpected access check"); return false }
        var isStreaming: Bool { Issue.record("unexpected stream"); return false }
        func start(mode: CaptureMode, showing windows: [NSWindow], onStop: @escaping @MainActor @Sendable (CaptureTrouble) -> Void) async throws {
            Issue.record("unexpected capture")
        }
        func freeze() async throws { Issue.record("unexpected freeze") }
        func stop() async throws { Issue.record("unexpected stop") }
    }

    @MainActor private final class SlowStop: ScreenCapturing {
        var frames: FrameSlot { Issue.record("unexpected frames"); return FrameSlot() }
        var hasScreenAccess: Bool { Issue.record("unexpected access check"); return false }
        private(set) var isStreaming = true
        private(set) var stops = 0
        func start(mode: CaptureMode, showing windows: [NSWindow], onStop: @escaping @MainActor @Sendable (CaptureTrouble) -> Void) async throws {
            Issue.record("unexpected capture")
        }
        func freeze() async throws { Issue.record("unexpected freeze") }
        func stop() async throws {
            stops += 1
            if stops < 3 { throw CaptureFailure.timedOut(.stop) }
            isStreaming = false
        }
    }

    @Test @MainActor func dimOnlyWaitsForConfirmedStopAcrossFailureAndRetry() async throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let stream = SlowStop()
        let controller = EffectController(store: prefs, stream: stream, hasBuiltInDisplay: { true })
        let state = controller.state
        state.settings.isOn = false
        state.captureMode = .live
        state.captureMode = .dimOnly
        await controller.stopPreviousStream()
        let problem = try #require(state.problem)
        #expect(controller.phase == .stopping && !state.canUseEffect && stream.isStreaming)
        controller.receiveSleepEvent(.displaySleeping(true))
        controller.receiveSleepEvent(.displaySleeping(false))
        controller.beginDemo()
        #expect(!state.demoRunning && !state.overlayShown && state.problem == problem)
        controller.retry()
        controller.beginDemo()
        #expect(!state.demoRunning && state.problem == problem)
        let deadline = ContinuousClock.now + .seconds(2)
        while stream.stops < 2 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(stream.stops == 2 && controller.phase == .stopping)
        #expect(!state.canUseEffect && state.problem == problem)
        controller.retry()
        while controller.phase != .idle && ContinuousClock.now < deadline { await Task.yield() }
        #expect(!stream.isStreaming && stream.stops == 3 && state.problem == nil)
        #expect(state.canUseEffect && controller.phase == .idle)
        controller.beginDemo()
        #expect(state.demoRunning)
        controller.endDemo()
    }

    @Test @MainActor func dimOnlyPreviewDoesNotPersistDemoOrReadCapture() throws {
        let suite = "KampsisTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let controller = EffectController(store: prefs, stream: ForbiddenCapture(), hasBuiltInDisplay: { true })
        let state = controller.state
        state.captureMode = .dimOnly
        state.settings.isOn = false
        state.showsCaptureIndicator = false
        #expect(!state.wantsTerminalCapture && state.hasRequiredAccess)
        let unavailable = EffectController(store: prefs, stream: ForbiddenCapture(), hasBuiltInDisplay: { false })
        unavailable.beginDemo()
        #expect(!unavailable.state.demoRunning && unavailable.state.problem != nil)
        controller.beginDemo()
        #expect(state.demoRunning)
        #expect(!controller.diagnosticsReport().streaming)
        let relaunched = AppState(store: prefs)
        #expect(!relaunched.settings.isOn && relaunched.captureMode == .dimOnly)
        controller.endDemo()
        #expect(!state.settings.isOn && !state.demoRunning)
        let stopped = captureTrouble(.userStopped, systemMessage: "")
        #expect(stopped.stoppedByUser)
        state.capturePausedByUser = stopped.stoppedByUser
        controller.receiveSleepEvent(.displaySleeping(true))
        controller.receiveSleepEvent(.displaySleeping(false))
        #expect(AppState(store: prefs).capturePausedByUser)
    }

    @Test func movingLidStartsCaptureOnce() {
        #expect(planEffect(ready) == [.beginCapture])
        #expect(planEffect(with { $0.phase = .starting }) == [])
        #expect(planEffect(with { $0.phase = .stopping }) == [], "новый захват ждёт окончания остановки")
        #expect(planEffect(with { $0.stopScheduled = true; $0.phase = .running }) == [.cancelScheduledStop])
    }

    @Test func overlayAppearsOnlyWithAFrame() {
        let running = with { $0.phase = .running }
        #expect(planEffect(running) == [])
        #expect(planEffect(with { $0.phase = .running; $0.hasFrame = true }) == [.presentOverlay])
    }

    @Test func overlayWaitsTransparentAboveTheThreshold() {
        let justBelow = with {
            $0.phase = .running; $0.hasFrame = true
            $0.measuredAngle = 109; $0.progress = foldProgress(angle: 109, fadeOutAngle: 110)
        }
        #expect(justBelow.progress > invisibleProgress)
        #expect(planEffect(justBelow) == [.presentOverlay])
        #expect(planEffect(with { $0.phase = .running; $0.hasFrame = true; $0.progress = 0 }) == [.prepareOverlay])
    }

    @Test func pausedLidLetsCaptureSettleBeforeStopping() {
        let idleLid = with { $0.phase = .running; $0.measuredAngle = 118; $0.progress = 0; $0.movedRecently = false }
        #expect(planEffect(idleLid) == [.scheduleStop])
        #expect(planEffect(with { $0.phase = .running; $0.measuredAngle = 118; $0.progress = 0; $0.movedRecently = false; $0.stopScheduled = true }) == [])
        #expect(planEffect(with { $0.phase = .running; $0.builtInDisplay = false }) == [.scheduleStop])
        #expect(planEffect(with { $0.phase = .running; $0.rendererBroken = true }) == [.scheduleStop])
        #expect(planEffect(with { $0.phase = .idle; $0.measuredAngle = 118; $0.progress = 0; $0.movedRecently = false }) == [])
    }

    @Test func finalReasonsStopCaptureImmediately() {
        let reasons: [(String, (inout EffectSnapshot) -> Void)] = [
            ("выключен", { $0.isOn = false }),
            ("нет доступа", { $0.screenAccess = false }),
            ("сон", { $0.suspended = true }),
            ("крышка закрыта", { $0.measuredAngle = 3 }),
            ("сбой захвата", { $0.captureFailed = true }),
        ]
        for (reason, change) in reasons {
            for phase in [CapturePhase.starting, .running] {
                let snapshot = with { $0.phase = phase; change(&$0) }
                #expect(planEffect(snapshot) == [.endCapture], "\(reason), фаза \(phase)")
            }
            #expect(planEffect(with { $0.phase = .stopping; change(&$0) }) == [])
        }
    }

    @Test func demoCapturesWithoutLidAngle() {
        #expect(planEffect(with { $0.measuredAngle = nil; $0.movedRecently = false; $0.progress = 0.2; $0.demo = true })
            == [.beginCapture])
    }

    @Test func captureTroublesSplitIntoRestartAndBlocked() {
        let blocked: [SCStreamError.Code] = [.userDeclined, .missingEntitlements, .userStopped,
                                             .noDisplayList, .noWindowList, .noCaptureSource]
        for code in blocked {
            let trouble = captureTrouble(code, systemMessage: "системное описание")
            #expect(trouble.recovery == .blocked, "\(code)")
            #expect(trouble.message != "системное описание", "у известного кода своё сообщение: \(code)")
        }
        let restarted: [SCStreamError.Code] = [.systemStoppedStream, .failedToStart, .internalError,
                                               .failedApplicationConnectionInvalid,
                                               .failedApplicationConnectionInterrupted,
                                               .failedNoMatchingApplicationContext]
        for code in restarted {
            #expect(captureTrouble(code, systemMessage: "системное описание").recovery == .restart, "\(code)")
        }
        #expect(captureTrouble(.invalidParameter, systemMessage: "системное описание")
            == CaptureTrouble(message: "системное описание", recovery: .restart), "незнакомый код идёт как есть")
    }

    @Test func ownCaptureFailuresCarryTheirOwnRecovery() {
        #expect(captureTrouble(CaptureFailure.noBuiltInDisplay).recovery == .blocked)
        #expect(captureTrouble(CaptureFailure.appNotListed).recovery == .blocked)
        #expect(captureTrouble(CaptureFailure.noFrames).recovery == .restart)
        let fromSystem = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        #expect(captureTrouble(fromSystem).recovery == .blocked, "код ScreenCaptureKit разбирается из NSError")
        #expect(captureTrouble(CocoaError(.fileNoSuchFile)).recovery == .restart, "чужая ошибка: пробуем ещё раз")
    }

    @Test func pointerIsHiddenOnceAndShownOnlyByUs() {
        #expect(pointerAction(hiddenByUs: false, overEffect: true) == .hide)
        #expect(pointerAction(hiddenByUs: true, overEffect: true) == nil)
        #expect(pointerAction(hiddenByUs: true, overEffect: false) == .show)
        #expect(pointerAction(hiddenByUs: false, overEffect: false) == nil, "чужой скрытый курсор не показываем")
    }
}
