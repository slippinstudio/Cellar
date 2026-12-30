import Combine
import Darwin
import Foundation

enum ProtectedFileAccessResult: Sendable, Equatable {
    case verified, denied, unavailable
}

@MainActor
final class ProtectedFileAccessVerification: ObservableObject {
    @Published private(set) var result: ProtectedFileAccessResult?
    private let checkAccess: @Sendable () async -> ProtectedFileAccessResult
    private var requestID: UUID?

    var isVerified: Bool { result == .verified }

    init(checkAccess: @escaping @Sendable () async -> ProtectedFileAccessResult = ProtectedFileAccessVerification.liveCheck) {
        self.checkAccess = checkAccess
    }

    func refresh() async {
        let id = UUID()
        requestID = id
        result = nil
        let checked = await checkAccess()
        guard requestID == id, !Task.isCancelled else { return }
        result = checked
    }

    func invalidate() {
        requestID = nil
        result = nil
    }

    nonisolated static func readResult(directory: URL) -> ProtectedFileAccessResult {
        do {
            try CaskRemovalFileSystem.verifyDirectoryReadAccess(directory.path)
            return .verified
        } catch let error as POSIXError where error.code == .EACCES || error.code == .EPERM {
            return .denied
        } catch {
            return .unavailable
        }
    }

    nonisolated static func readResult(file: URL) -> ProtectedFileAccessResult {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case EACCES, EPERM: return .denied
            default: return .unavailable
            }
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return .unavailable }
        return .verified
    }

    static func liveCheck() async -> ProtectedFileAccessResult {
        guard !AppRuntime.isRunningTests else { return .unavailable }
        // Use the system database so an individual app-data grant cannot satisfy the probe.
        let file = URL(filePath: "/Library/Application Support/com.apple.TCC/TCC.db")
        let worker = Task.detached(priority: .utility) { readResult(file: file) }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
