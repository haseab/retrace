import XCTest
@testable import App

final class CLILauncherManagerTests: XCTestCase {
    private var temporaryDirectoryURL: URL!
    private var supportedAppBundlePath: String!
    private var launcherPath: String!

    override func setUpWithError() throws {
        temporaryDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLILauncherManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectoryURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        supportedAppBundlePath = temporaryDirectoryURL
            .appendingPathComponent("Applications/Retrace.app", isDirectory: true)
            .path
        launcherPath = temporaryDirectoryURL
            .appendingPathComponent("usr/local/bin/retrace", isDirectory: false)
            .path
    }

    override func tearDownWithError() throws {
        if let temporaryDirectoryURL {
            try? FileManager.default.removeItem(at: temporaryDirectoryURL)
        }
    }

    func testStatusReportsUnsupportedLocationWhenAppIsNotInApplications() {
        let manager = makeManager(currentAppBundlePath: temporaryDirectoryURL.appendingPathComponent("Debug/Retrace.app").path)

        let status = manager.status()

        XCTAssertEqual(status.state, .unsupportedAppLocation)
        XCTAssertEqual(status.launcherPath, launcherPath)
    }

    func testStatusReportsBundledCLIMissingWhenExecutableIsAbsent() {
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)

        let status = manager.status()

        XCTAssertEqual(status.state, .bundledCLIMissing)
    }

    func testInstallWritesExpectedWrapperScript() throws {
        try createBundledCLIExecutable()
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)

        XCTAssertEqual(manager.status().state, .notInstalled)

        let result = try manager.installLauncher()

        XCTAssertEqual(result.action, .install)
        XCTAssertFalse(result.usedPrivileges)
        XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), manager.expectedWrapperScript)
        XCTAssertEqual(manager.status().state, .installed)
    }

    func testRepairUpgradesRecognizedLegacyLauncher() throws {
        try createBundledCLIExecutable()
        let launcherURL = URL(fileURLWithPath: launcherPath)
        try FileManager.default.createDirectory(
            at: launcherURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        let legacy = "#!/bin/sh\nexec \"\(supportedAppBundlePath!)/Contents/MacOS/RetraceCLI\" \"$@\"\n"
        try legacy.write(to: launcherURL, atomically: true, encoding: .utf8)

        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        XCTAssertEqual(manager.status().state, .needsRepair)

        let result = try manager.repairLauncher()

        XCTAssertEqual(result.action, .repair)
        XCTAssertFalse(result.usedPrivileges)
        XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), manager.expectedWrapperScript)
        XCTAssertEqual(manager.status().state, .installed)
    }

    func testRemoveDeletesInstalledLauncher() throws {
        try createBundledCLIExecutable()
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        _ = try manager.installLauncher()

        let result = try manager.removeLauncher()

        XCTAssertEqual(result.action, .remove)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launcherPath))
        XCTAssertEqual(manager.status().state, .notInstalled)
    }

    func testUnrelatedCommandIsAConflictAndEveryOperationPreservesIt() throws {
        try createBundledCLIExecutable()
        let original = "#!/bin/sh\necho custom-command\n"
        try writeExistingCommand(original)
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        XCTAssertEqual(manager.status().state.rawValue, "conflict")
        XCTAssertFalse(manager.status().launcherExistsOrNeedsRepair)
        XCTAssertTrue(manager.status().detail.contains(launcherPath))
        for operation in [manager.installLauncher, manager.repairLauncher, manager.removeLauncher] {
            XCTAssertThrowsError(try operation())
            XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), original)
        }
    }

    func testSymlinksAreNotFollowedOrRemovedIncludingDanglingLinks() throws {
        try createBundledCLIExecutable()
        for dangling in [false, true] {
            let target = temporaryDirectoryURL.appendingPathComponent(dangling ? "missing" : "other-command")
            if !dangling { try Data("preserve me".utf8).write(to: target) }
            let link = URL(fileURLWithPath: launcherPath)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
            XCTAssertEqual(manager.status().launcherPath, launcherPath)
            XCTAssertEqual(manager.status().state.rawValue, "conflict")
            for operation in [manager.installLauncher, manager.repairLauncher, manager.removeLauncher] {
                XCTAssertThrowsError(try operation())
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: launcherPath), target.path)
            }
            if dangling { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
            else { XCTAssertEqual(try Data(contentsOf: target), Data("preserve me".utf8)) }
            try FileManager.default.removeItem(at: link)
        }
    }

    func testMarkerAloneDoesNotAuthorizeReplacingUnrecognizedContents() throws {
        try createBundledCLIExecutable()
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        let modified = manager.expectedWrapperScript + "echo custom behavior\n"
        try writeExistingCommand(modified)
        XCTAssertEqual(manager.status().state.rawValue, "conflict")
        XCTAssertThrowsError(try manager.repairLauncher())
        XCTAssertThrowsError(try manager.removeLauncher())
        XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), modified)
    }

    func testRepairRestoresExecutablePermissionOfOwnedLauncher() throws {
        try createBundledCLIExecutable()
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        _ = try manager.installLauncher()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: launcherPath)
        XCTAssertEqual(manager.status().state, .needsRepair)
        _ = try manager.repairLauncher()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: launcherPath))
    }

    func testRemoveAcceptsRecognizedLegacyLauncher() throws {
        try createBundledCLIExecutable()
        let manager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        let legacy = "#!/bin/sh\nexec \"\(supportedAppBundlePath!)/Contents/MacOS/RetraceCLI\" \"$@\"\n"
        try writeExistingCommand(legacy)
        _ = try manager.removeLauncher()
        XCTAssertFalse(FileManager.default.fileExists(atPath: launcherPath))
    }

    func testPrivilegedRepairAndRemovalRecheckAfterAuthorization() throws {
        try createBundledCLIExecutable()
        let originalManager = makeManager(currentAppBundlePath: supportedAppBundlePath)
        let unrelated = "#!/bin/sh\necho another-command\n"
        var attempts = 0
        let manager = CLILauncherManager(
            fileManager: PermissionDeniedFileManager(), supportedAppBundlePath: supportedAppBundlePath,
            launcherPath: launcherPath, currentAppBundlePathProvider: { self.supportedAppBundlePath },
            privilegedCommandRunner: { command in
                attempts += 1
                // Simulate the command being replaced while the authorization prompt was open.
                try self.writeExistingCommand(unrelated)
                let process = Process()
                let errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", command]
                process.standardError = errors
                try process.run()
                process.waitUntilExit()
                XCTAssertNotEqual(process.terminationStatus, 0, "The authorized command must reject the replacement")
                let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                XCTAssertTrue(message.contains("Another command named retrace"), "Rejection must come from ownership validation")
                throw CLILauncherManagerError.privilegedOperationFailed(message)
            }
        )
        for operation in [manager.repairLauncher, manager.removeLauncher] {
            try writeExistingCommand(originalManager.expectedWrapperScript)
            XCTAssertThrowsError(try operation())
            XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), unrelated)
        }
        XCTAssertEqual(attempts, 2)
    }

    func testPrivilegedCommandsPermitKnownLauncherInstallRepairAndRemoval() throws {
        try createBundledCLIExecutable()
        let manager = CLILauncherManager(
            fileManager: PermissionDeniedFileManager(), supportedAppBundlePath: supportedAppBundlePath,
            launcherPath: launcherPath, currentAppBundlePathProvider: { self.supportedAppBundlePath },
            privilegedCommandRunner: { command in
                let process = Process()
                let errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", command]
                process.standardError = errors
                try process.run()
                process.waitUntilExit()
                let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                XCTAssertEqual(process.terminationStatus, 0, message)
                if process.terminationStatus != 0 { throw CLILauncherManagerError.privilegedOperationFailed(message) }
            }
        )
        XCTAssertTrue(try manager.installLauncher().usedPrivileges)
        XCTAssertEqual(manager.status().state, .installed)
        XCTAssertTrue(try manager.repairLauncher().usedPrivileges)
        XCTAssertEqual(try String(contentsOfFile: launcherPath, encoding: .utf8), manager.expectedWrapperScript)
        XCTAssertTrue(try manager.removeLauncher().usedPrivileges)
        XCTAssertEqual(manager.status().state, .notInstalled)
    }

    private final class PermissionDeniedFileManager: FileManager, @unchecked Sendable {
        override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]? = nil) throws {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        }
        override func removeItem(at url: URL) throws {
            if url.lastPathComponent == "retrace" {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            }
            try super.removeItem(at: url)
        }
    }

    private func writeExistingCommand(_ contents: String) throws {
        let url = URL(fileURLWithPath: launcherPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeManager(currentAppBundlePath: String) -> CLILauncherManager {
        CLILauncherManager(
            fileManager: .default,
            supportedAppBundlePath: supportedAppBundlePath,
            launcherPath: launcherPath,
            currentAppBundlePathProvider: { currentAppBundlePath },
            privilegedCommandRunner: { command in
                XCTFail("Privileged runner should not be used in test: \(command)")
            }
        )
    }

    private func createBundledCLIExecutable() throws {
        let bundledCLIURL = URL(fileURLWithPath: supportedAppBundlePath)
            .appendingPathComponent("Contents/MacOS/RetraceCLI", isDirectory: false)
        try FileManager.default.createDirectory(
            at: bundledCLIURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        try "#!/bin/sh\nexit 0\n".write(to: bundledCLIURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledCLIURL.path)
    }
}
