import AppKit
import GrantKit
import XCTest
@testable import Cellar

@MainActor
final class FullDiskAccessGuideTests: XCTestCase {
    func testGrantKitGuideTargetsCurrentApplicationAndStaysIdleUntilRequested() {
        let guide = FullDiskAccessGuide(registry: PermissionRegistry())
        XCTAssertEqual(guide.companion.appURL.standardizedFileURL, Bundle.main.bundleURL.standardizedFileURL)
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertNil(guide.failure)
        guide.close()
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertNil(guide.failure)
    }

    func testAuthoritativeProbeRegistersOnSharedRegistryAndHonorsTestGuard() async {
        PermissionRegistry.shared.removeStatusProbe(for: .fullDiskAccess)
        defer { FullDiskAccessGuide.registerStatusProbe(on: .shared) }

        let guide = FullDiskAccessGuide()
        defer { guide.close() }

        XCTAssertNotNil(PermissionRegistry.shared.statusProbe(for: .fullDiskAccess))
        let status = await PermissionChecker.status(for: .fullDiskAccess, registry: .shared)
        XCTAssertEqual(status, .notDetermined)
    }

    func testOnlyVerifiedProtectedAccessMapsToGranted() async {
        XCTAssertEqual(FullDiskAccessGuide.authorizationStatus(for: .verified), .granted)
        XCTAssertEqual(FullDiskAccessGuide.authorizationStatus(for: .denied), .denied)
        XCTAssertEqual(FullDiskAccessGuide.authorizationStatus(for: .unavailable), .notDetermined)

        let probeSequence = ProbeSequence([.denied, .unavailable, .verified])
        let registry = PermissionRegistry()
        FullDiskAccessGuide.registerStatusProbe(on: registry) {
            await probeSequence.next()
        }

        let first = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        let second = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        let third = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        XCTAssertEqual(first, .denied)
        XCTAssertEqual(second, .notDetermined)
        XCTAssertEqual(third, .granted)
    }

    func testOpenReRegistersProbeAndAppliesLocaleBeforeStartingGuidance() async {
        let registry = PermissionRegistry()
        let guide = FullDiskAccessGuide(registry: registry, checkAccess: { .denied })
        defer { guide.close() }

        registry.removeStatusProbe(for: .fullDiskAccess)
        XCTAssertNil(registry.statusProbe(for: .fullDiskAccess))

        guide.open(
            locale: Locale(identifier: "zh_Hans_CN"),
            openSystemSettings: false,
            checkLiveStatus: false
        )
        XCTAssertNotNil(registry.statusProbe(for: .fullDiskAccess))
        XCTAssertEqual(guide.companion.locale, .zhHans)
        XCTAssertEqual(guide.companion.plan.permission, .fullDiskAccess)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)

        let status = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        XCTAssertEqual(status, .denied)

        guide.close()
        XCTAssertEqual(guide.companion.sessionState, .idle)
    }

    func testOpenDeliversOnGrantedOnlyWhenAuthoritativeProbeVerifies() async {
        let granted = expectation(description: "Granted callback invoked")
        let registry = PermissionRegistry()
        let guide = FullDiskAccessGuide(registry: registry, checkAccess: { .verified })
        defer { guide.close() }

        guide.open(
            locale: Locale(identifier: "en_US"),
            openSystemSettings: false,
            checkLiveStatus: true
        ) {
            granted.fulfill()
        }

        await fulfillment(of: [granted], timeout: 3)
        XCTAssertTrue(guide.companion.sessionState.isGranted)
        XCTAssertNil(guide.failure)
    }

    func testLifecycleObserversDismissOnActiveWindowCloseAndSystemSettingsTermination() async {
        let appCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let observedWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let guide = FullDiskAccessGuide(
            registry: PermissionRegistry(),
            checkAccess: { .denied },
            notificationCenter: appCenter,
            workspaceNotificationCenter: workspaceCenter,
            keyWindowProvider: { observedWindow },
            terminatedBundleIdentifier: { $0.userInfo?["bundleIdentifier"] as? String }
        )
        defer { guide.close() }

        // 1. Returning to Cellar dismisses the guide.
        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(guide.companion.sessionState, .idle)

        // 2. Closing the host window dismisses the guide.
        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)
        appCenter.post(name: NSWindow.willCloseNotification, object: observedWindow)
        XCTAssertEqual(guide.companion.sessionState, .idle)

        // 3. Only com.apple.systempreferences termination dismisses the guide.
        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)
        workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            userInfo: ["bundleIdentifier": "com.apple.Safari"]
        )
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNotEqual(guide.companion.sessionState, .idle)

        workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            userInfo: ["bundleIdentifier": "com.apple.systempreferences"]
        )
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(guide.companion.sessionState, .idle)
    }

    func testSessionStateDistinguishesOpenFailureFromWindowDetectionFailure() {
        let guide = FullDiskAccessGuide(registry: PermissionRegistry())
        defer { guide.close() }

        guide.applySessionState(.failed(.systemError("open failed")))
        XCTAssertEqual(guide.failure, .openSystemSettingsFailed)

        // Closing the floating panel after an error keeps the inline manual hint visible until reset.
        guide.applySessionState(.idle)
        XCTAssertEqual(guide.failure, .openSystemSettingsFailed)

        guide.applySessionState(.failed(.settingsWindowNotDetected))
        XCTAssertEqual(guide.failure, .settingsWindowNotDetected)

        guide.applySessionState(.guiding(currentStep: 1, totalSteps: 3, settingsVisible: true, statusMessage: "Guiding"))
        XCTAssertNil(guide.failure)

        guide.applySessionState(.failed(.permissionDenied))
        XCTAssertNil(guide.failure)

        guide.applySessionState(.failed(.settingsWindowNotDetected))
        XCTAssertEqual(guide.failure, .settingsWindowNotDetected)
        guide.close()
        XCTAssertNil(guide.failure)
    }

    func testWindowDetectionTimeoutDismissesCompanionAndPreservesFailureAcrossActivation() {
        let appCenter = NotificationCenter()
        let guide = FullDiskAccessGuide(
            registry: PermissionRegistry(),
            checkAccess: { .denied },
            notificationCenter: appCenter,
            workspaceNotificationCenter: NotificationCenter(),
            keyWindowProvider: { nil }
        )
        defer { guide.close() }

        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)

        // Window detection timeout stops polling / dismisses the floating panel immediately
        // while keeping the inline manual navigation hint visible.
        guide.applySessionState(.failed(.settingsWindowNotDetected))
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertEqual(guide.failure, .settingsWindowNotDetected)

        // Reactivating Cellar must not erase the failure hint.
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        guide.dismissPanel()
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertEqual(guide.failure, .settingsWindowNotDetected)

        // Re-verification to `.verified` clears the hint.
        guide.clearFailure()
        XCTAssertNil(guide.failure)

        // System Settings open failure dismisses the companion immediately, preserves the failure
        // across returning to Cellar, and clears it on the next open or close.
        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNotEqual(guide.companion.sessionState, .idle)
        guide.applySessionState(.failed(.systemError("open failed")))
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertEqual(guide.failure, .openSystemSettingsFailed)
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(guide.companion.sessionState, .idle)
        XCTAssertEqual(guide.failure, .openSystemSettingsFailed)

        guide.open(locale: Locale(identifier: "en_US"), openSystemSettings: false, checkLiveStatus: false)
        XCTAssertNil(guide.failure)
    }

    func testExplicitOpenSystemSettingsDoesNotSkipNavigationWhenProbeIsAlreadyVerified() async {
        let registry = PermissionRegistry()
        let granted = expectation(description: "Granted callback invoked after navigation")
        var simulatedState: GrantSessionState = .idle
        var capturedOpenSystemSettings = false
        var capturedCheckLiveStatus = false
        var capturedOnGranted: (@MainActor () -> Void)?

        let guide = FullDiskAccessGuide(
            registry: registry,
            checkAccess: { .verified },
            startGuidance: { _, _, openSystemSettings, checkLiveStatus, onGranted in
                capturedOpenSystemSettings = openSystemSettings
                capturedCheckLiveStatus = checkLiveStatus
                capturedOnGranted = onGranted
                simulatedState = .preparing(statusText: "Preparing")
            },
            sessionStateOverride: { simulatedState }
        )
        defer { guide.close() }

        guide.open(
            locale: Locale(identifier: "en_US"),
            openSystemSettings: true,
            checkLiveStatus: true
        ) {
            granted.fulfill()
        }

        XCTAssertTrue(capturedOpenSystemSettings)
        XCTAssertTrue(capturedCheckLiveStatus)

        // During GrantKit's pre-open `.preparing` phase, `.granted` is deferred so explicit
        // System Settings navigation is never short-circuited.
        let preNavigationStatus = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        XCTAssertEqual(preNavigationStatus, .notDetermined)

        // Once System Settings has opened and the session enters `.guiding`, live polling sees `.granted`.
        simulatedState = .guiding(currentStep: 1, totalSteps: 3, settingsVisible: true, statusMessage: "Guiding")
        guide.applySessionState(simulatedState)
        let postNavigationStatus = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        XCTAssertEqual(postNavigationStatus, .granted)

        capturedOnGranted?()
        await fulfillment(of: [granted], timeout: 1)
        XCTAssertNil(guide.failure)

        // After closing, direct probe queries report the real `.granted` status immediately.
        guide.close()
        simulatedState = .idle
        let directStatus = await PermissionChecker.status(for: .fullDiskAccess, registry: registry)
        XCTAssertEqual(directStatus, .granted)
    }

    func testGrantLocaleMappingCoversSupportedLanguages() {
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "en_US")), .en)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "zh_Hans_CN")), .zhHans)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "zh_CN")), .zhHans)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "zh_Hant_TW")), .zhHant)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "zh_HK")), .zhHant)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "ja_JP")), .ja)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "ko_KR")), .ko)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "de_DE")), .de)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "fr_FR")), .fr)
        XCTAssertEqual(FullDiskAccessGuide.grantLocale(for: Locale(identifier: "es_ES")), .es)
    }
}

private actor ProbeSequence {
    private var results: [ProtectedFileAccessResult]

    init(_ results: [ProtectedFileAccessResult]) {
        self.results = results
    }

    func next() -> ProtectedFileAccessResult {
        results.removeFirst()
    }
}
