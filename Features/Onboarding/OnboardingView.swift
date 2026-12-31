import AppKit
import Combine
import OnboardKit
import SwiftUI

private enum OnboardingSetupRequest: Equatable {
    case commandLineTools, homebrew, node, ohMyZsh
}

private enum OnboardingStepIndex: Int {
    case welcome, coreTools, environment, complete
}

@MainActor
private final class OnboardingCloseController: ObservableObject {
    var allowsClose = false
}

struct OnboardingView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale

    @ObservedObject var model: AppModel
    @ObservedObject private var operationStore: OperationStore
    @ObservedObject private var dashboard: HomeDashboardModel
    @ObservedObject var onboardingState: OnboardingState
    let isStandaloneWindow: Bool
    @StateObject private var fdaVerification = ProtectedFileAccessVerification()
    @StateObject private var fdaGuide = FullDiskAccessGuide()
    @StateObject private var closeController = OnboardingCloseController()

    @State private var stepIndex = OnboardingStepIndex.welcome.rawValue
    @State private var introToken = UUID()
    @State private var showsWindowChrome = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    @State private var isWindowVisible = false
    @State private var needsResetOnAppear = false
    @State private var hasCompletedInitialProbe = false

    @State private var isWaitingForCLT = false
    @State private var cltStartedAt: Date?
    @State private var cltNeedsReinstall = false

    @State private var homebrewNeedsReinstall = false
    @State private var isRefreshingHomebrewAfterInstall = false
    @State private var didConfigureTerminalBrew = false

    @State private var isInstallingNode = false
    @State private var nodeNeedsReinstall = false
    @State private var nodeInstallError: String?

    @State private var requestedOhMyZshInstall = false
    @State private var omzNeedsReinstall = false
    @State private var retainedShellPlan: ShellActionPlan?

    @State private var setupRequest: OnboardingSetupRequest?
    @State private var showsSkipConfirmation = false
    @State private var showsBusyExitAlert = false
    @State private var fdaVerificationRequestID = UUID()
    @State private var reactivationRefreshID: UUID?

    init(model: AppModel, onboardingState: OnboardingState, isStandaloneWindow: Bool = true) {
        self.model = model
        operationStore = model.operationStore
        dashboard = model.homeDashboard
        self.onboardingState = onboardingState
        self.isStandaloneWindow = isStandaloneWindow
    }

    var body: some View {
        let onboardLocale = OnboardLocale.resolveLanguage(
            preferredLanguages: Bundle.main.preferredLocalizations
        ).locale
        let appIcon = NSApp.applicationIconImage
        return OnboardFlowView(
            steps: steps(appIcon: appIcon),
            configuration: OnboardConfiguration(
                appIcon: appIcon,
                windowSize: OnboardingWindowConfigurator.contentSize,
                locale: onboardLocale
            ),
            currentStepIndex: $stepIndex,
            replayIntroToken: introToken,
            showsCardChrome: false,
            onWindowChromeVisibilityChanged: { showsWindowChrome = $0 },
            isBusy: isOnboardingBusy,
            onCompleted: finishAndOpenMainWindow
        )
        .ignoresSafeArea()
        .background(OnboardingWindowConfigurator(
            restoresMainWindowOnTeardown: !isStandaloneWindow,
            showsWindowChrome: showsWindowChrome,
            shouldClose: handleWindowShouldClose
        ))
        .alert("Skip Setup?", isPresented: $showsSkipConfirmation) {
            Button("Skip and Open Cellar") {
                finishAndOpenMainWindow()
            }
            Button("Continue Setup", role: .cancel) {}
        } message: {
            Text("You can configure developer tools anytime in Home, Environment, or Settings.")
        }
        .alert("Operation in Progress", isPresented: $showsBusyExitAlert) {
            Button("Got It", role: .cancel) {
                model.operationStore.dismissTerminationBlockedNotice()
            }
        } message: {
            Text("Wait for the current installation or environment check to finish before quitting Cellar.")
        }
        .onChange(of: operationStore.terminationBlockedNotice) { _, blocked in
            if blocked && isWindowVisible {
                showsBusyExitAlert = true
            }
        }
        .sheet(item: onboardingShellPlanBinding) { plan in
            ShellTaskConfirmation(
                plan: plan,
                cancel: {
                    retainedShellPlan = nil
                    requestedOhMyZshInstall = false
                    model.dismissShellPlan(confirmed: plan)
                    model.dismissShellFeedback()
                },
                confirm: {
                    retainedShellPlan = plan
                    model.dismissShellFeedback()
                    await model.executeShellPlan(confirmed: plan)
                    if model.shell?.ohMyZshInstalled != true {
                        omzNeedsReinstall = true
                    }
                    if let error = model.shellOperationError { return error }
                    guard let result = model.shellActionResult, result.plan.id == plan.id else {
                        return String(localized: ActivityItemReason.stateUnavailable.message)
                    }
                    return result.operation.exitCode == 0 ? nil : String(localized: ActivityItemReason.providerFailure.message)
                }
            )
        }
        .onAppear {
            isWindowVisible = true
            closeController.allowsClose = false
            if needsResetOnAppear {
                needsResetOnAppear = false
                stepIndex = OnboardingStepIndex.welcome.rawValue
                showsWindowChrome = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                introToken = UUID()
                fdaVerificationRequestID = UUID()
            }
        }
        .task {
            guard !AppRuntime.isRunningTests else { return }
            if model.refreshedAt == nil && !model.isRefreshing {
                await model.refresh()
            }
            await dashboard.refreshPrerequisitesOnly(showLoading: !hasCompletedInitialProbe)
            dashboard.refreshShellProfileState()
            hasCompletedInitialProbe = true
        }
        .task(id: fdaVerificationRequestID) {
            guard !AppRuntime.isRunningTests else { return }
            await fdaVerification.refresh()
            if fdaVerification.isVerified {
                fdaGuide.clearFailure()
            }
        }
        .task(id: reactivationRefreshID) {
            guard let refreshID = reactivationRefreshID, isWindowVisible, !AppRuntime.isRunningTests else { return }
            defer {
                if reactivationRefreshID == refreshID { reactivationRefreshID = nil }
            }
            await dashboard.refreshPrerequisitesOnly(showLoading: false)
            guard !Task.isCancelled else { return }
            dashboard.refreshShellProfileState()
            if isWaitingForCLT {
                evaluateCLTWaitedState(onReactivation: true)
            }
        }
        // Poll Command Line Tools while the macOS system installation dialog is active.
        .task(id: isWaitingForCLT) {
            guard isWaitingForCLT, !AppRuntime.isRunningTests else { return }
            while !Task.isCancelled && isWaitingForCLT {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled && isWaitingForCLT else { return }
                await dashboard.refreshPrerequisitesOnly(showLoading: false)
                guard !Task.isCancelled && isWaitingForCLT else { return }
                evaluateCLTWaitedState(onReactivation: false)
            }
        }
        .task(id: setupRequest) {
            guard let request = setupRequest else { return }
            defer { setupRequest = nil }
            switch request {
            case .commandLineTools:
                cltNeedsReinstall = false
                isWaitingForCLT = true
                cltStartedAt = Date()
                await dashboard.requestCommandLineTools(installation: .commandLineToolsRequired)
                if case .failed(.commandLineTools) = dashboard.setupState {
                    isWaitingForCLT = false
                    cltNeedsReinstall = true
                }
            case .homebrew:
                homebrewNeedsReinstall = false
                let installed = await dashboard.installHomebrewSilently(installation: homebrewInstallation)
                if installed {
                    isRefreshingHomebrewAfterInstall = true
                    defer { isRefreshingHomebrewAfterInstall = false }
                    if dashboard.isHomebrewInShellProfile {
                        didConfigureTerminalBrew = true
                    }
                    await model.refresh()
                    await dashboard.refreshPrerequisitesOnly(showLoading: false)
                } else {
                    homebrewNeedsReinstall = true
                }
            case .node:
                nodeNeedsReinstall = false
                nodeInstallError = nil
                isInstallingNode = true
                defer { isInstallingNode = false }
                let installed = await model.installNodeWithHomebrew()
                if !installed {
                    nodeNeedsReinstall = true
                    nodeInstallError = model.homebrewOperationError
                    model.dismissHomebrewFeedback()
                }
            case .ohMyZsh:
                omzNeedsReinstall = false
                requestedOhMyZshInstall = true
                await model.prepareShellAction(.init(action: .installOhMyZsh))
                if model.shellPlan == nil {
                    requestedOhMyZshInstall = false
                    omzNeedsReinstall = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard isWindowVisible, !AppRuntime.isRunningTests else { return }
            fdaGuide.dismissPanel()
            fdaVerificationRequestID = UUID()
            if stepIndex == OnboardingStepIndex.coreTools.rawValue || stepIndex == OnboardingStepIndex.environment.rawValue {
                reactivationRefreshID = UUID()
            }
        }
        .onDisappear {
            isWindowVisible = false
            needsResetOnAppear = true
            isWaitingForCLT = false
            cltStartedAt = nil
            cltNeedsReinstall = false
            homebrewNeedsReinstall = false
            isRefreshingHomebrewAfterInstall = false
            didConfigureTerminalBrew = false
            isInstallingNode = false
            nodeNeedsReinstall = false
            nodeInstallError = nil
            omzNeedsReinstall = false
            fdaGuide.close()
            fdaVerification.invalidate()
            closeController.allowsClose = false
            setupRequest = nil
            reactivationRefreshID = nil
            showsSkipConfirmation = false
            showsBusyExitAlert = false
            requestedOhMyZshInstall = false
            retainedShellPlan = nil
            model.dismissHomebrewFeedback()
            model.dismissShellFeedback()
        }
    }

    private func steps(appIcon: NSImage?) -> [OnboardStep] {
        [
            .welcome(.init(
                title: String(localized: "Welcome to Cellar"),
                subtitle: String(localized: "Cellar checks your Mac’s developer tools and helps you configure what you need before opening your workspace."),
                icon: appIcon
            )),
            .tasks(id: "coreTools", .init(
                title: String(localized: "Core Tools"),
                subtitle: String(localized: "Command Line Tools and Homebrew power package management in Cellar. You can skip anything you don’t need."),
                items: [commandLineToolsItem, homebrewItem]
            )),
            .tasks(id: "environment", .init(
                title: String(localized: "Environment & Permissions"),
                subtitle: String(localized: "Set up optional developer tools and grant Full Disk Access for thorough Cask uninstallation."),
                items: [nodeItem, ohMyZshItem, fullDiskAccessItem]
            )),
            .complete(.init(
                title: String(localized: "You’re All Set"),
                subtitle: String(localized: "Your workspace is ready. You can adjust any tool or permission anytime in Environment or Settings."),
                primaryButtonTitle: String(localized: "Start Using Cellar")
            ))
        ]
    }

    // MARK: - Task Rows

    private var commandLineToolsItem: OnboardTaskItem {
        let status: OnboardTaskStatus
        if isCLTInstalled {
            status = .completed
        } else if isWaitingForCLT || dashboard.setupState == .requestingCommandLineTools {
            status = .running(progress: nil)
        } else if isCheckingCLT {
            status = .checking
        } else if cltNeedsReinstall || dashboard.commandLineTools == .failed {
            status = .failed
        } else {
            status = .pending
        }
        return OnboardTaskItem(
            id: "commandLineTools",
            icon: .image(NSImage(resource: .commandLineToolsIcon)),
            title: String(localized: "Command Line Tools"),
            detail: cltDetail,
            status: status,
            isRequired: false,
            primaryAction: installAction(.commandLineTools, status: status, retry: cltNeedsReinstall)
        )
    }

    private var homebrewItem: OnboardTaskItem {
        let installation = homebrewInstallation
        let offersWebsite: Bool
        if case .failed(.homebrew) = dashboard.setupState {
            offersWebsite = !isHomebrewInstalled
        } else if case .unavailable = installation {
            offersWebsite = true
        } else {
            offersWebsite = false
        }

        let status: OnboardTaskStatus
        if isHomebrewInstalled {
            status = .completed
        } else if dashboard.setupState == .preparingInstaller {
            status = .running(progress: nil)
        } else if isCheckingHomebrew || installation == .checking {
            status = .checking
        } else {
            status = offersWebsite ? .failed : .pending
        }

        let primaryAction: OnboardTaskAction?
        switch installation {
        case .notInstalled:
            primaryAction = installAction(.homebrew, status: status, retry: homebrewNeedsReinstall)
        case .commandLineToolsRequired, .notChecked:
            primaryAction = installAction(.homebrew, status: status, isEnabled: false)
        case .installed, .checking, .unavailable:
            primaryAction = nil
        }

        return OnboardTaskItem(
            id: "homebrew",
            icon: .image(NSImage(resource: .homebrewBrand)),
            title: String(localized: "Homebrew"),
            detail: homebrewDetail,
            status: status,
            isRequired: false,
            primaryAction: primaryAction,
            secondaryAction: status == .failed && offersWebsite ? OnboardTaskAction(String(localized: "Website")) {
                openURL(CatalogWebsites.homebrew)
            } : nil
        )
    }

    private var nodeItem: OnboardTaskItem {
        let status: OnboardTaskStatus
        if isNodeReady {
            status = .completed
        } else if isInstallingNode {
            status = .running(progress: nil)
        } else if isProbing {
            status = .checking
        } else {
            status = nodeNeedsReinstall ? .failed : .pending
        }
        return OnboardTaskItem(
            id: "node",
            icon: .image(NSImage(resource: .nodeBrand)),
            title: String(localized: "Node.js"),
            detail: nodeDetail,
            status: status,
            isRequired: false,
            primaryAction: installAction(.node, status: status, retry: nodeNeedsReinstall, isEnabled: isHomebrewInstalled)
        )
    }

    private var ohMyZshItem: OnboardTaskItem {
        let status: OnboardTaskStatus
        if isOhMyZshInstalled {
            status = .completed
        } else if model.isShellWorking {
            status = .running(progress: nil)
        } else if isProbing {
            status = .checking
        } else {
            status = omzNeedsReinstall ? .failed : .pending
        }
        return OnboardTaskItem(
            id: "ohMyZsh",
            icon: .image(NSImage(resource: .ohMyZshBrand)),
            title: String(localized: "Oh My Zsh"),
            detail: ohMyZshDetail,
            status: status,
            isRequired: false,
            primaryAction: installAction(.ohMyZsh, status: status, retry: omzNeedsReinstall, isEnabled: model.managers != nil)
        )
    }

    private var fullDiskAccessItem: OnboardTaskItem {
        let status: OnboardTaskStatus
        let detail: String
        if fdaVerification.isVerified {
            status = .completed
            detail = String(localized: "Access Verified")
        } else {
            // The guide's published failure stays visible while reactivation rechecks access.
            switch fdaGuide.failure {
            case .openSystemSettingsFailed:
                status = .failed
                detail = String(localized: "System Settings could not be opened. Open Privacy & Security > Full Disk Access manually.")
            case .settingsWindowNotDetected:
                status = .failed
                detail = String(localized: "System Settings window could not be detected. Bring System Settings to the front or open Privacy & Security > Full Disk Access manually.")
            case nil:
                status = fdaVerification.result == nil ? .checking : .pending
                detail = String(localized: "Inspect protected application data during uninstallation.")
            }
        }
        return OnboardTaskItem(
            id: "fullDiskAccess",
            icon: .system("lock.shield.fill"),
            title: String(localized: "Full Disk Access"),
            detail: detail,
            status: status,
            isRequired: false,
            primaryAction: status == .pending || status == .failed ? OnboardTaskAction(
                String(localized: "Authorize…"), isEnabled: fdaVerification.result != nil
            ) {
                fdaGuide.open(locale: locale) {
                    fdaVerificationRequestID = UUID()
                }
            } : nil
        )
    }

    private func installAction(
        _ request: OnboardingSetupRequest,
        status: OnboardTaskStatus,
        retry: Bool = false,
        isEnabled: Bool = true
    ) -> OnboardTaskAction? {
        guard status == .pending || status == .failed else { return nil }
        return OnboardTaskAction(
            retry ? String(localized: "Reinstall") : String(localized: "Install Now"),
            isEnabled: isEnabled && !model.isBusy && setupRequest == nil
        ) {
            setupRequest = request
        }
    }

    // MARK: - Derived State & Copy

    private var homebrewInstallation: HomebrewInstallationState {
        dashboard.installationState(
            homebrew: model.homebrew,
            readFailed: model.homebrewRefreshFailed,
            hasRefreshed: model.refreshedAt != nil
        )
    }

    private var isProbing: Bool {
        !hasCompletedInitialProbe && model.refreshedAt == nil && !AppRuntime.isRunningTests
    }

    private var isCheckingCLT: Bool {
        !AppRuntime.isRunningTests && !hasCompletedInitialProbe && (dashboard.commandLineTools == .notLoaded || dashboard.commandLineTools == .loading)
    }

    private var isCheckingHomebrew: Bool {
        isProbing || isRefreshingHomebrewAfterInstall || (model.isRefreshing && !isHomebrewInstalled)
    }

    private var isOnboardingBusy: Bool {
        isProbing
            || isCheckingCLT
            || isCheckingHomebrew
            || isWaitingForCLT
            || dashboard.setupState == .requestingCommandLineTools
            || dashboard.setupState == .preparingInstaller
            || isInstallingNode
            || setupRequest != nil
            || reactivationRefreshID != nil
            || (!AppRuntime.isRunningTests && fdaVerification.result == nil)
            || model.isBusy
    }

    private var isCLTInstalled: Bool {
        if case .available(.installed) = dashboard.commandLineTools { return true }
        return false
    }

    private var isHomebrewInstalled: Bool {
        if case .installed = homebrewInstallation { return true }
        return false
    }

    private var isNodeReady: Bool {
        model.node != nil
    }

    private var isOhMyZshInstalled: Bool {
        model.shell?.ohMyZshInstalled == true
    }

    private var cltDetail: String? {
        if isCheckingCLT || isCLTInstalled { return nil }
        if isWaitingForCLT || dashboard.setupState == .requestingCommandLineTools {
            return String(localized: "Waiting for macOS Command Line Tools installation…")
        }
        if case .failed(.commandLineTools) = dashboard.setupState { return String(localized: HomeSetupFailure.commandLineTools.message) }
        if dashboard.commandLineTools == .failed { return String(localized: "Command Line Tools could not be checked.") }
        return String(localized: "Required before installing Homebrew. macOS handles the installation.")
    }

    private var homebrewDetail: String? {
        if case .installed(let info) = homebrewInstallation {
            if didConfigureTerminalBrew {
                return String(localized: "Installed (\(info.version)) · Ready in new Terminal windows.")
            }
            return String(localized: "Installed (\(info.version))")
        }
        if dashboard.setupState == .preparingInstaller {
            switch dashboard.homebrewInstallProgress {
            case .fetchingRelease: return String(localized: "Fetching official Homebrew release…")
            case .downloading: return String(localized: "Downloading official Homebrew installer…")
            case .verifying: return String(localized: "Verifying official package…")
            case .installing: return String(localized: "Installing Homebrew…")
            case nil: return String(localized: "Preparing System Installation")
            }
        }
        if isCheckingHomebrew { return nil }
        if case .failed(.homebrew(let failure)) = dashboard.setupState { return String(localized: HomeSetupFailure.homebrew(failure).message) }
        if homebrewInstallation == .commandLineToolsRequired { return String(localized: "Install Command Line Tools first.") }
        if case .unavailable = homebrewInstallation { return String(localized: "Homebrew is unavailable. Check the official website for guidance.") }
        return nil
    }

    private var nodeDetail: String? {
        if isProbing { return nil }
        if isInstallingNode { return String(localized: "Installing Node.js with Homebrew…") }
        if let node = model.node {
            let version = HomeVersion.normalized(node.summary.nodeVersion)
            return String(localized: "Node \(version)")
        }
        if let nodeInstallError { return nodeInstallError }
        if !isHomebrewInstalled {
            return String(localized: "Install Homebrew first to install Node.js automatically.")
        }
        return nil
    }

    private var ohMyZshDetail: String? {
        if isProbing { return nil }
        if model.isShellWorking { return String(localized: "Installing Oh My Zsh…") }
        if isOhMyZshInstalled { return nil }
        if let error = model.shellOperationError { return error }
        return String(localized: "Optional. Manage Zsh themes and plugins from Cellar.")
    }

    private var onboardingShellPlanBinding: Binding<ShellActionPlan?> {
        Binding(
            get: {
                if let retainedShellPlan { return retainedShellPlan }
                guard requestedOhMyZshInstall, let plan = model.shellPlan, plan.request.action == .installOhMyZsh else {
                    return nil
                }
                return plan
            },
            set: { newValue in
                if newValue == nil {
                    retainedShellPlan = nil
                    requestedOhMyZshInstall = false
                    if let plan = model.shellPlan, plan.request.action == .installOhMyZsh {
                        model.dismissShellPlan(confirmed: plan)
                    }
                    model.dismissShellFeedback()
                }
            }
        )
    }

    // MARK: - Actions

    private func evaluateCLTWaitedState(onReactivation: Bool) {
        if isCLTInstalled {
            isWaitingForCLT = false
            cltNeedsReinstall = false
            return
        }
        let elapsed = cltStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        guard elapsed >= 4 else { return }
        if !Self.isSystemCLTInstallerRunning() && (onReactivation || elapsed >= 6) {
            isWaitingForCLT = false
            cltNeedsReinstall = true
        }
    }

    private static func isSystemCLTInstallerRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            if app.bundleIdentifier == "com.apple.dt.CommandLineTools.installondemand" { return true }
            if let name = app.localizedName, name.localizedCaseInsensitiveContains("Command Line Developer Tools") { return true }
            return false
        }
    }

    private func handleWindowShouldClose() -> Bool {
        if closeController.allowsClose || onboardingState.isCompleted { return true }
        if isOnboardingBusy {
            showsBusyExitAlert = true
            return false
        }
        if stepIndex == OnboardingStepIndex.complete.rawValue {
            finishAndOpenMainWindow()
            return isStandaloneWindow
        }
        showsSkipConfirmation = true
        return false
    }

    private func finishAndOpenMainWindow() {
        isWaitingForCLT = false
        fdaGuide.close()
        // Clear any setup banners generated during onboarding so the main window opens clean.
        model.activityStore?.dismissResult()
        model.dismissHomebrewFeedback()
        model.dismissShellFeedback()
        model.dismissNodeFeedback()
        onboardingState.markCompleted()
        if isStandaloneWindow {
            closeController.allowsClose = true
            openWindow(id: AppScene.mainWindowID, value: MainWindowIdentity.main)
            withTransaction(\.dismissBehavior, .destructive) {
                dismissWindow(id: AppScene.onboardingWindowID)
            }
        }
    }
}
