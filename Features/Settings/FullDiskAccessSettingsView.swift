import AppKit
import SwiftUI

struct FullDiskAccessSettingsView: View {
    @Environment(\.locale) private var locale
    @StateObject private var verification = ProtectedFileAccessVerification()
    @StateObject private var guide = FullDiskAccessGuide()
    @State private var verificationRequestID = UUID()

    var body: some View {
        SettingsSection(
            title: "Full Disk Access",
            footer: "Inspect protected application data during uninstallation."
        ) {
            HStack(spacing: 24) {
                Text("Full Disk Access")
                Spacer(minLength: 0)
                Button {
                    // Opening the settings pane does not establish whether access has been granted.
                    guide.open(locale: locale, checkLiveStatus: !verification.isVerified) {
                        verificationRequestID = UUID()
                    }
                } label: {
                    if verification.isVerified {
                        Label("Access Verified", systemImage: "checkmark.circle.fill")
                    } else {
                        Label("Open System Settings", systemImage: "gearshape")
                    }
                }
                .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
                .tint(verification.isVerified ? Color.green : nil)
                .help("Open System Settings")
                .fixedSize()
            }
            .frame(minHeight: AppLayout.minimumControlRowHeight)
            if verification.result == .denied {
                Text("Access is blocked. Check Full Disk Access in System Settings.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if verification.result == .unavailable {
                Text("Protected directory access could not be verified. Check Full Disk Access in System Settings.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch guide.failure {
            case .openSystemSettingsFailed:
                Label("System Settings could not be opened. Open Privacy & Security > Full Disk Access manually.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .settingsWindowNotDetected:
                Label("System Settings window could not be detected. Bring System Settings to the front or open Privacy & Security > Full Disk Access manually.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }
        }
        .task(id: verificationRequestID) {
            await verification.refresh()
            if verification.isVerified {
                guide.clearFailure()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guide.dismissPanel()
            verificationRequestID = UUID()
        }
        .onDisappear {
            guide.close()
            verification.invalidate()
        }
    }
}
