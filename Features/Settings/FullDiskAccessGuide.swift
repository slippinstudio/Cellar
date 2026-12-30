import AppKit
import Combine
import Foundation
import GrantKit

@MainActor
final class FullDiskAccessGuide: ObservableObject {
    typealias GuidanceStarter = @MainActor (
        _ companion: CompanionPanelController,
        _ locale: GrantLocale,
        _ openSystemSettings: Bool,
        _ checkLiveStatus: Bool,
        _ onGranted: @escaping @MainActor () -> Void
    ) -> Void

    enum Failure: Equatable, Sendable {
        case openSystemSettingsFailed
        case settingsWindowNotDetected
    }

    let companion: CompanionPanelController
    @Published private(set) var failure: Failure?

    private let registry: PermissionRegistry
    private let checkAccess: @Sendable () async -> ProtectedFileAccessResult
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let keyWindowProvider: () -> NSWindow?
    private let terminatedBundleIdentifier: (Notification) -> String?
    private let startGuidance: GuidanceStarter
    private let sessionStateOverride: (() -> GrantSessionState)?
    private var deferGrantedUntilSettingsOpened = false
    private var windowCloseObserver: AnyCancellable?
    private var didBecomeActiveObserver: AnyCancellable?
    private var settingsTerminationObserver: AnyCancellable?
    private var sessionStateObserver: AnyCancellable?

    init(
        companion: CompanionPanelController? = nil,
        registry: PermissionRegistry = .shared,
        checkAccess: @escaping @Sendable () async -> ProtectedFileAccessResult = ProtectedFileAccessVerification.liveCheck,
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        keyWindowProvider: @escaping () -> NSWindow? = { NSApp.keyWindow },
        terminatedBundleIdentifier: @escaping (Notification) -> String? = {
            ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        },
        startGuidance: @escaping GuidanceStarter = { companion, locale, openSystemSettings, checkLiveStatus, onGranted in
            companion.startGuidance(
                for: .fullDiskAccess,
                locale: locale,
                openSystemSettings: openSystemSettings,
                checkLiveStatus: checkLiveStatus,
                onGranted: onGranted
            )
        },
        sessionStateOverride: (() -> GrantSessionState)? = nil
    ) {
        let resolvedRegistry = companion?.registry ?? registry
        self.registry = resolvedRegistry
        self.checkAccess = checkAccess
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.keyWindowProvider = keyWindowProvider
        self.terminatedBundleIdentifier = terminatedBundleIdentifier
        self.startGuidance = startGuidance
        self.sessionStateOverride = sessionStateOverride
        Self.registerStatusProbe(on: resolvedRegistry, checkAccess: checkAccess)
        self.companion = companion ?? CompanionPanelController(registry: resolvedRegistry)
    }

    nonisolated static func authorizationStatus(
        for result: ProtectedFileAccessResult
    ) -> PermissionAuthorizationStatus {
        switch result {
        case .verified:
            .granted
        case .denied:
            .denied
        case .unavailable:
            .notDetermined
        }
    }

    nonisolated static func registerStatusProbe(
        on registry: PermissionRegistry = .shared,
        checkAccess: @escaping @Sendable () async -> ProtectedFileAccessResult = ProtectedFileAccessVerification.liveCheck
    ) {
        registry.register(statusProbeFor: .fullDiskAccess) { _ in
            authorizationStatus(for: await checkAccess())
        }
    }

    static func grantLocale(for locale: Locale) -> GrantLocale {
        GrantLocale.resolveLanguage(
            preferredLanguages: [locale.identifier] + Bundle.main.preferredLocalizations
        ).locale
    }

    func open(
        locale: Locale,
        openSystemSettings: Bool = true,
        checkLiveStatus: Bool = true,
        onGranted: (@MainActor () -> Void)? = nil
    ) {
        close()
        // When the user explicitly requests System Settings navigation while live verification is
        // enabled, defer reporting `.granted` during GrantKit's pre-open check so navigation is
        // never skipped; once System Settings opens and polling starts, real probe results apply.
        deferGrantedUntilSettingsOpened = openSystemSettings && checkLiveStatus
        // Always register Cellar's authoritative probe before starting guidance so GrantKit
        // never falls back to its built-in plain `open()` check.
        registerSessionStatusProbe()
        startObservingLifecycle()

        startGuidance(
            companion,
            Self.grantLocale(for: locale),
            openSystemSettings,
            checkLiveStatus
        ) { [weak self] in
            self?.deferGrantedUntilSettingsOpened = false
            self?.settingsTerminationObserver = nil
            self?.failure = nil
            onGranted?()
        }

        sessionStateObserver = companion.objectWillChange
            // Read the updated state after objectWillChange fires.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applySessionState(self.companion.sessionState)
            }
    }

    func close(clearingFailure: Bool = true) {
        clearSession()
        if clearingFailure {
            failure = nil
        }
        companion.dismiss()
    }

    func dismissPanel() {
        close(clearingFailure: false)
    }

    func clearFailure() {
        failure = nil
    }

    func applySessionState(_ state: GrantSessionState) {
        switch state {
        case .idle:
            clearSession()
        case .preparing:
            failure = nil
        case .guiding, .granted:
            deferGrantedUntilSettingsOpened = false
            failure = nil
        case .failed(let grantFailure):
            deferGrantedUntilSettingsOpened = false
            switch grantFailure {
            case .systemError:
                failure = .openSystemSettingsFailed
                // Close the floating panel and stop GrantKit's 60Hz tracking / 0.7s polling
                // immediately when System Settings fails to open while keeping the inline error.
                dismissPanel()
            case .settingsWindowNotDetected:
                failure = .settingsWindowNotDetected
                // Stop GrantKit's 60Hz window tracking timer and close the floating panel
                // immediately on timeout while keeping the inline manual hint visible.
                dismissPanel()
            case .permissionDenied, .userCancelled, .timedOut, .requiresAppRestart:
                break
            }
        }
    }

    private var currentSessionState: GrantSessionState {
        sessionStateOverride?() ?? companion.sessionState
    }

    private func registerSessionStatusProbe() {
        let checkAccess = self.checkAccess
        registry.register(statusProbeFor: .fullDiskAccess) { [weak self] _ in
            let shouldDefer = await MainActor.run { [weak self] () -> Bool in
                guard let self else { return false }
                return self.shouldDeferPreNavigationGrantedCheck()
            }
            if shouldDefer {
                return .notDetermined
            }
            return Self.authorizationStatus(for: await checkAccess())
        }
    }

    private func shouldDeferPreNavigationGrantedCheck() -> Bool {
        guard deferGrantedUntilSettingsOpened else { return false }
        if case .preparing = currentSessionState {
            return true
        }
        deferGrantedUntilSettingsOpened = false
        return false
    }

    private func startObservingLifecycle() {
        if let window = keyWindowProvider() {
            windowCloseObserver = notificationCenter
                .publisher(for: NSWindow.willCloseNotification, object: window)
                .sink { [weak self] _ in self?.close() }
        }
        didBecomeActiveObserver = notificationCenter
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.dismissPanel() }

        let extractBundleID = terminatedBundleIdentifier
        settingsTerminationObserver = workspaceNotificationCenter
            .publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .compactMap(extractBundleID)
            .filter { $0 == "com.apple.systempreferences" }
            .sink { [weak self] _ in self?.dismissPanel() }
    }

    private func clearSession() {
        deferGrantedUntilSettingsOpened = false
        windowCloseObserver = nil
        didBecomeActiveObserver = nil
        settingsTerminationObserver = nil
        sessionStateObserver = nil
    }
}
