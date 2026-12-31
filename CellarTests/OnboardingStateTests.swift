import XCTest
@testable import Cellar

@MainActor
final class OnboardingStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "studio.slippindylan.Cellar.OnboardingStateTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testPreviouslyCompletedOnboardingStaysCompleted() {
        defaults.set(true, forKey: "onboarding.completed")

        let state = OnboardingState(defaults: defaults, isRunningTests: false)

        XCTAssertTrue(state.isCompleted)
        XCTAssertFalse(state.shouldPresentOnLaunch)
    }

    func testFreshStatePresentsOnLaunchOutsideTestsAndPersistsCompletion() {
        let state = OnboardingState(defaults: defaults, isRunningTests: false)
        XCTAssertFalse(state.isCompleted)
        XCTAssertTrue(state.shouldPresentOnLaunch)

        state.markCompleted()
        XCTAssertTrue(state.isCompleted)
        XCTAssertFalse(state.shouldPresentOnLaunch)

        let reloaded = OnboardingState(defaults: defaults, isRunningTests: false)
        XCTAssertTrue(reloaded.isCompleted)
        XCTAssertFalse(reloaded.shouldPresentOnLaunch)
    }

    func testHostedTestsNeverPresentOnboardingAutomatically() {
        let state = OnboardingState(defaults: defaults, isRunningTests: true)
        XCTAssertFalse(state.isCompleted)
        XCTAssertFalse(state.shouldPresentOnLaunch)
    }

    func testOnboardingSceneIdentifierIsDistinctFromMainWindow() {
        XCTAssertNotEqual(AppScene.onboardingWindowID, AppScene.mainWindowID)
    }

    func testRefreshPrerequisitesOnlyProbesLocalPrerequisitesWithoutOnlineCalls() async {
        final class Counter: @unchecked Sendable {
            var onlineCalls = 0
        }
        let counter = Counter()
        let dependencies = HomeDashboardDependencies(
            commandLineTools: { .installed(developerDirectory: "/Library/Developer/CommandLineTools") },
            homebrewLocationOccupied: { false },
            latestVersion: { _ in
                counter.onlineCalls += 1
                return "1.0.0"
            },
            requestCommandLineTools: {},
            openInstaller: {},
            finishInstallerHandoff: {}
        )
        let dashboard = HomeDashboardModel(dependencies: dependencies, operationStore: OperationStore())

        await dashboard.refreshPrerequisitesOnly(environment: [:])

        XCTAssertEqual(dashboard.commandLineTools, .available(.installed(developerDirectory: "/Library/Developer/CommandLineTools")))
        XCTAssertEqual(dashboard.homebrewLocationOccupied, false)
        XCTAssertEqual(counter.onlineCalls, 0)
    }

    func testWindowCloseCoordinatorInterceptsAndForwardsDelegateCalls() {
        final class MockDelegate: NSObject, NSWindowDelegate {
            var shouldCloseResult = true
            var didExposeCount = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool { shouldCloseResult }
            func windowDidExpose(_ notification: Notification) { didExposeCount += 1 }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        let original = MockDelegate()
        window.delegate = original
        let originalStyleMask = window.styleMask
        XCTAssertFalse(originalStyleMask.contains(.fullSizeContentView))

        var allowsClose = false
        window.hasShadow = true
        window.isMovableByWindowBackground = false
        let coordinator = OnboardingWindowConfigurator.Coordinator(
            restoresMainWindowOnTeardown: true
        ) { allowsClose }
        coordinator.configure(window: window)

        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.delegate === coordinator)
        XCTAssertTrue(window.isMovableByWindowBackground)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 420, height: 520))

        XCTAssertFalse(coordinator.windowShouldClose(window))

        allowsClose = true
        XCTAssertTrue(coordinator.windowShouldClose(window))

        XCTAssertTrue(coordinator.responds(to: #selector(NSWindowDelegate.windowDidExpose(_:))))
        let backgroundColor = window.backgroundColor
        coordinator.showsWindowChrome = false
        XCTAssertFalse(window.isOpaque)
        XCTAssertFalse(window.hasShadow)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertEqual(window.standardWindowButton(.closeButton)?.isHidden, true)

        coordinator.showsWindowChrome = true
        XCTAssertTrue(window.isOpaque)
        XCTAssertTrue(window.hasShadow)
        XCTAssertEqual(window.backgroundColor, backgroundColor)
        XCTAssertEqual(window.standardWindowButton(.closeButton)?.isHidden, false)

        coordinator.teardown()
        XCTAssertTrue(window.delegate === original)
        XCTAssertEqual(window.styleMask, originalStyleMask)
        XCTAssertFalse(window.isMovableByWindowBackground)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 1080, height: 720))
    }

    func testDeveloperIDInstallerSignatureChainIsAcceptedAndUntrustedRejected() async throws {
        let pkgURL = FileManager.default.temporaryDirectory.appending(path: "Homebrew.pkg")
        let validOutput = """
        Package "Homebrew.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Certificate Chain:
            1. Developer ID Installer: Patrick Linnane (927JGANW46)
            2. Developer ID Certification Authority
            3. Apple Root CA
        """
        let validClient = HomebrewInstallerTrustClient { _ in
            ProcessResult(standardOutput: Data(validOutput.utf8), standardError: Data(), terminationStatus: 0, standardOutputWasTruncated: false, standardErrorWasTruncated: false)
        }
        try await validClient.validatePackageSignature(pkgURL)

        let missingRootClient = HomebrewInstallerTrustClient { _ in
            ProcessResult(standardOutput: Data("Status: signed by a developer certificate issued by Apple for distribution\n1. Developer ID Installer: Someone".utf8), standardError: Data(), terminationStatus: 0, standardOutputWasTruncated: false, standardErrorWasTruncated: false)
        }
        do {
            try await missingRootClient.validatePackageSignature(pkgURL)
            XCTFail("Expected missing Apple Root CA to fail closed")
        } catch let failure as HomebrewSetupFailure {
            XCTAssertEqual(failure, .packageSignature)
        }

        let cancelledInstallClient = HomebrewInstallerTrustClient { _ in
            ProcessResult(standardOutput: Data(), standardError: Data("execution error: User canceled. (-128)".utf8), terminationStatus: 1, standardOutputWasTruncated: false, standardErrorWasTruncated: false)
        }
        do {
            try await cancelledInstallClient.installPackageWithAdministratorPrivileges(pkgURL)
            XCTFail("Expected user cancellation")
        } catch is CancellationError {}
    }

    func testShellProfileServiceAppendsIdempotentlyAndRejectsSymlinks() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cellar-zprofile-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertFalse(HomebrewShellProfileService.isConfigured(homeDirectory: home))
        try HomebrewShellProfileService.configure(homeDirectory: home)
        XCTAssertTrue(HomebrewShellProfileService.isConfigured(homeDirectory: home))

        let firstContent = try String(contentsOf: home.appending(path: ".zprofile"), encoding: .utf8)
        try HomebrewShellProfileService.configure(homeDirectory: home)
        let secondContent = try String(contentsOf: home.appending(path: ".zprofile"), encoding: .utf8)
        XCTAssertEqual(firstContent, secondContent)

        let symlinkHome = FileManager.default.temporaryDirectory.appending(path: "cellar-zprofile-symlink-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: symlinkHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: symlinkHome) }
        try FileManager.default.createSymbolicLink(at: symlinkHome.appending(path: ".zprofile"), withDestinationURL: home.appending(path: ".zprofile"))
        XCTAssertFalse(HomebrewShellProfileService.isConfigured(homeDirectory: symlinkHome))
        XCTAssertThrowsError(try HomebrewShellProfileService.configure(homeDirectory: symlinkHome))
    }
}
