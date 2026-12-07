import Darwin
import Foundation
import Shared

public struct CLILauncherStatus: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case unsupportedAppLocation
        case bundledCLIMissing
        case notInstalled
        case installed
        case needsRepair
        case conflict
    }

    public let state: State
    public let currentAppBundlePath: String
    public let supportedAppBundlePath: String
    public let bundledCLIExecutablePath: String
    public let launcherPath: String
    public let detail: String

    public init(
        state: State,
        currentAppBundlePath: String,
        supportedAppBundlePath: String,
        bundledCLIExecutablePath: String,
        launcherPath: String,
        detail: String
    ) {
        self.state = state
        self.currentAppBundlePath = currentAppBundlePath
        self.supportedAppBundlePath = supportedAppBundlePath
        self.bundledCLIExecutablePath = bundledCLIExecutablePath
        self.launcherPath = launcherPath
        self.detail = detail
    }

    public var launcherExistsOrNeedsRepair: Bool {
        state == .installed || state == .needsRepair
    }
}

public struct CLILauncherOperationResult: Sendable, Equatable {
    public enum Action: String, Sendable, Equatable {
        case install
        case repair
        case remove
    }

    public let action: Action
    public let launcherPath: String
    public let usedPrivileges: Bool

    public init(action: Action, launcherPath: String, usedPrivileges: Bool) {
        self.action = action
        self.launcherPath = launcherPath
        self.usedPrivileges = usedPrivileges
    }
}

public enum CLILauncherManagerError: LocalizedError, Sendable, Equatable {
    case unsupportedAppLocation(currentPath: String, supportedPath: String)
    case bundledCLIMissing(String)
    case privilegedOperationCancelled
    case privilegedOperationFailed(String)
    case launcherWriteFailed(String)
    case launcherRemoveFailed(String)
    case launcherConflict(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedAppLocation(let currentPath, let supportedPath):
            return "Retrace CLI installation is only supported when the app is installed at \(supportedPath). Current location: \(currentPath)."
        case .bundledCLIMissing(let path):
            return "The bundled RetraceCLI executable was not found at \(path)."
        case .privilegedOperationCancelled:
            return "Administrator authorization was cancelled."
        case .privilegedOperationFailed(let message):
            return message
        case .launcherWriteFailed(let path):
            return "Couldn't install the terminal command at \(path)."
        case .launcherRemoveFailed(let path):
            return "Couldn't remove the terminal command at \(path)."
        case .launcherConflict(let path):
            return "Another command named retrace already exists at \(path). Move or rename it yourself before installing Retrace’s command."
        }
    }
}

public struct CLILauncherManager {
    public typealias PrivilegedCommandRunner = (String) throws -> Void

    public static let defaultCommandName = AppPaths.isDevelopment ? "retrace-dev" : "retrace"
    public static let defaultSupportedAppBundlePath = "/Applications/\(AppPaths.applicationSupportName).app"
    public static let defaultLauncherPath = "/usr/local/bin/\(defaultCommandName)"

    private let fileManager: FileManager
    private let supportedAppBundlePath: String
    private let launcherPath: String
    private let currentAppBundlePathProvider: () -> String
    private let privilegedCommandRunner: PrivilegedCommandRunner

    public init(
        fileManager: FileManager = .default,
        supportedAppBundlePath: String = defaultSupportedAppBundlePath,
        launcherPath: String = defaultLauncherPath,
        currentAppBundlePathProvider: @escaping () -> String = { Bundle.main.bundlePath },
        privilegedCommandRunner: @escaping PrivilegedCommandRunner = Self.runPrivilegedShellCommand
    ) {
        self.fileManager = fileManager
        self.supportedAppBundlePath = Self.normalizedPath(supportedAppBundlePath)
        // Resolve parent aliases, but never resolve the command itself through a symlink.
        let launcherURL = URL(fileURLWithPath: launcherPath).standardizedFileURL
        self.launcherPath = launcherURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(launcherURL.lastPathComponent).path
        self.currentAppBundlePathProvider = currentAppBundlePathProvider
        self.privilegedCommandRunner = privilegedCommandRunner
    }

    public var bundledCLIExecutablePath: String {
        "\(supportedAppBundlePath)/Contents/MacOS/RetraceCLI"
    }

    public var expectedWrapperScript: String {
        """
        #!/bin/sh
        # Managed by Retrace CLI launcher v1
        exec "\(bundledCLIExecutablePath)" "$@"
        """
        + "\n"
    }

    // Recognize complete known wrappers, never an arbitrary file containing our name or marker.
    private var legacyWrapperScript: String {
        "#!/bin/sh\nexec \"\(bundledCLIExecutablePath)\" \"$@\"\n"
    }

    private enum ExistingLauncher: Equatable {
        case missing, current, legacy, conflict
    }

    private func existingLauncher() -> ExistingLauncher {
        var info = stat()
        guard lstat(launcherPath, &info) == 0 else {
            return errno == ENOENT ? .missing : .conflict
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .conflict }
        let descriptor = Darwin.open(launcherPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return .conflict }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 8192,
              let data = try? handle.read(upToCount: 8193), data.count <= 8192,
              let contents = String(data: data, encoding: .utf8) else { return .conflict }
        if contents == expectedWrapperScript { return .current }
        if contents == legacyWrapperScript { return .legacy }
        return .conflict
    }

    @discardableResult
    private func requireOwnedLauncherOrMissing() throws -> ExistingLauncher {
        let existing = existingLauncher()
        guard existing != .conflict else {
            throw CLILauncherManagerError.launcherConflict(launcherPath)
        }
        return existing
    }

    /// Runs inside the authorized command too, after any administrator prompt has completed.
    private var privilegedOwnershipGuard: String {
        let path = Self.shQuote(launcherPath)
        let failure = "printf '%s\\n' \(Self.shQuote(CLILauncherManagerError.launcherConflict(launcherPath).localizedDescription)) >&2; exit 73"
        return """
        if [ -L \(path) ]; then \(failure); fi
        if [ -e \(path) ]; then
            if [ ! -f \(path) ]; then \(failure); fi
            if ! (printf '%s' \(Self.shQuote(expectedWrapperScript)) | /usr/bin/cmp -s - \(path)) && \
               ! (printf '%s' \(Self.shQuote(legacyWrapperScript)) | /usr/bin/cmp -s - \(path)); then
                \(failure)
            fi
        fi
        """
    }

    public func status() -> CLILauncherStatus {
        let currentAppBundlePath = Self.normalizedPath(currentAppBundlePathProvider())
        let bundledCLIExecutablePath = Self.normalizedPath(self.bundledCLIExecutablePath)
        let launcherPath = self.launcherPath

        guard currentAppBundlePath == supportedAppBundlePath else {
            return CLILauncherStatus(
                state: .unsupportedAppLocation,
                currentAppBundlePath: currentAppBundlePath,
                supportedAppBundlePath: supportedAppBundlePath,
                bundledCLIExecutablePath: bundledCLIExecutablePath,
                launcherPath: launcherPath,
                detail: "Move the app to \(supportedAppBundlePath) to install its terminal command."
            )
        }

        guard fileManager.isExecutableFile(atPath: bundledCLIExecutablePath) else {
            return CLILauncherStatus(
                state: .bundledCLIMissing,
                currentAppBundlePath: currentAppBundlePath,
                supportedAppBundlePath: supportedAppBundlePath,
                bundledCLIExecutablePath: bundledCLIExecutablePath,
                launcherPath: launcherPath,
                detail: "RetraceCLI is not bundled inside the installed app yet."
            )
        }

        let existing = existingLauncher()
        guard existing != .missing else {
            return CLILauncherStatus(
                state: .notInstalled,
                currentAppBundlePath: currentAppBundlePath,
                supportedAppBundlePath: supportedAppBundlePath,
                bundledCLIExecutablePath: bundledCLIExecutablePath,
                launcherPath: launcherPath,
                detail: "The terminal launcher is not installed."
            )
        }

        if existing == .conflict {
            return CLILauncherStatus(
                state: .conflict,
                currentAppBundlePath: currentAppBundlePath,
                supportedAppBundlePath: supportedAppBundlePath,
                bundledCLIExecutablePath: bundledCLIExecutablePath,
                launcherPath: launcherPath,
                detail: CLILauncherManagerError.launcherConflict(launcherPath).localizedDescription
            )
        }

        if existing == .legacy || !fileManager.isExecutableFile(atPath: launcherPath) {
            return CLILauncherStatus(
                state: .needsRepair,
                currentAppBundlePath: currentAppBundlePath,
                supportedAppBundlePath: supportedAppBundlePath,
                bundledCLIExecutablePath: bundledCLIExecutablePath,
                launcherPath: launcherPath,
                detail: "Retrace’s terminal launcher needs an update or executable permissions repaired."
            )
        }

        return CLILauncherStatus(
            state: .installed,
            currentAppBundlePath: currentAppBundlePath,
            supportedAppBundlePath: supportedAppBundlePath,
            bundledCLIExecutablePath: bundledCLIExecutablePath,
            launcherPath: launcherPath,
            detail: "The `retrace` terminal command is installed and ready."
        )
    }

    public func installLauncher() throws -> CLILauncherOperationResult {
        try validateInstallEnvironment()
        let usedPrivileges = try writeLauncherScript()
        return CLILauncherOperationResult(
            action: .install,
            launcherPath: launcherPath,
            usedPrivileges: usedPrivileges
        )
    }

    public func repairLauncher() throws -> CLILauncherOperationResult {
        try validateInstallEnvironment()
        let usedPrivileges = try writeLauncherScript()
        return CLILauncherOperationResult(
            action: .repair,
            launcherPath: launcherPath,
            usedPrivileges: usedPrivileges
        )
    }

    public func removeLauncher() throws -> CLILauncherOperationResult {
        let launcherURL = URL(fileURLWithPath: launcherPath)

        let existing = try requireOwnedLauncherOrMissing()
        guard existing != .missing else {
            return CLILauncherOperationResult(action: .remove, launcherPath: launcherPath, usedPrivileges: false)
        }

        do {
            try fileManager.removeItem(at: launcherURL)
            return CLILauncherOperationResult(action: .remove, launcherPath: launcherPath, usedPrivileges: false)
        } catch {
            guard Self.requiresPrivileges(for: error) else {
                throw CLILauncherManagerError.launcherRemoveFailed(launcherPath)
            }
        }

        do {
            try requireOwnedLauncherOrMissing()
            try privilegedCommandRunner(privilegedOwnershipGuard + "\n/bin/rm -f \(Self.shQuote(launcherPath))")
            return CLILauncherOperationResult(action: .remove, launcherPath: launcherPath, usedPrivileges: true)
        } catch let launcherError as CLILauncherManagerError {
            throw launcherError
        } catch {
            throw CLILauncherManagerError.launcherRemoveFailed(launcherPath)
        }
    }

    private func validateInstallEnvironment() throws {
        let status = status()

        switch status.state {
        case .unsupportedAppLocation:
            throw CLILauncherManagerError.unsupportedAppLocation(
                currentPath: status.currentAppBundlePath,
                supportedPath: status.supportedAppBundlePath
            )
        case .bundledCLIMissing:
            throw CLILauncherManagerError.bundledCLIMissing(status.bundledCLIExecutablePath)
        case .conflict:
            throw CLILauncherManagerError.launcherConflict(status.launcherPath)
        case .notInstalled, .installed, .needsRepair:
            return
        }
    }

    private func writeLauncherScript() throws -> Bool {
        let launcherDirectoryURL = URL(fileURLWithPath: launcherPath).deletingLastPathComponent()

        do {
            try fileManager.createDirectory(
                at: launcherDirectoryURL,
                withIntermediateDirectories: true,
                attributes: nil
            )
            let existing = try requireOwnedLauncherOrMissing()
            let data = Data(expectedWrapperScript.utf8)
            try data.write(to: URL(fileURLWithPath: launcherPath),
                           options: existing == .missing ? .withoutOverwriting : .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcherPath)
            return false
        } catch let launcherError as CLILauncherManagerError {
            throw launcherError
        } catch {
            try requireOwnedLauncherOrMissing()
            guard Self.requiresPrivileges(for: error) else {
                throw CLILauncherManagerError.launcherWriteFailed(launcherPath)
            }
        }

        let tempURL = fileManager.temporaryDirectory
            .appendingPathComponent("retrace-cli-wrapper-\(UUID().uuidString)", isDirectory: false)
        defer {
            try? fileManager.removeItem(at: tempURL)
        }
        do {
            try expectedWrapperScript.write(to: tempURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
            try requireOwnedLauncherOrMissing()
            let shellCommand = """
            \(privilegedOwnershipGuard)
            /bin/mkdir -p \(Self.shQuote(launcherDirectoryURL.path)) && \
            /usr/bin/install -m 755 \(Self.shQuote(tempURL.path)) \(Self.shQuote(launcherPath))
            """
            try privilegedCommandRunner(shellCommand)
            return true
        } catch let launcherError as CLILauncherManagerError {
            throw launcherError
        } catch {
            throw CLILauncherManagerError.launcherWriteFailed(launcherPath)
        }
    }

    public static func runPrivilegedShellCommand(_ shellCommand: String) throws {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "do shell script \(appleScriptQuote(shellCommand)) with administrator privileges"
        ]
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let stderr = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if stderr.localizedCaseInsensitiveContains("User canceled") ||
                stderr.localizedCaseInsensitiveContains("User cancelled") {
                throw CLILauncherManagerError.privilegedOperationCancelled
            }

            throw CLILauncherManagerError.privilegedOperationFailed(
                stderr.isEmpty ? "Administrator authorization failed." : stderr
            )
        }
    }

    private static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func requiresPrivileges(for error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(EACCES) || nsError.code == Int(EPERM)
        }
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == NSFileWriteNoPermissionError ||
                nsError.code == NSFileWriteVolumeReadOnlyError
        }
        return false
    }

    private static func shQuote(_ string: String) -> String {
        let escaped = string.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'\(escaped)'"
    }

    private static func appleScriptQuote(_ string: String) -> String {
        let escaped = string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
