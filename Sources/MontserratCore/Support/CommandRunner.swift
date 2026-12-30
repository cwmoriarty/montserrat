import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct CommandResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public var isSuccess: Bool { exitCode == 0 }

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum CommandRunner {
    public static func run(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        workingDirectory: URL? = nil,
        timeout: TimeInterval? = nil
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let env = environment {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in env {
                merged[k] = v
            }
            process.environment = merged
        }
        if let dir = workingDirectory {
            process.currentDirectoryURL = dir
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw MontserratError.commandFailed(executable, exitCode: -1, output: error.localizedDescription)
        }

        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = DataBox()
        let errBox = DataBox()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }

        if let timeout, timeout > 0 {
            let exitSemaphore = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in
                exitSemaphore.signal()
            }
            let waitResult = exitSemaphore.wait(timeout: .now() + timeout)
            if waitResult == .timedOut {
                let pid = process.processIdentifier
                if process.isRunning {
                    process.terminate()
                    if exitSemaphore.wait(timeout: .now() + 1.0) == .timedOut, process.isRunning, pid > 1 {
                        #if canImport(Darwin)
                        kill(pid, SIGKILL)
                        #endif
                        _ = exitSemaphore.wait(timeout: .now() + 1.0)
                    }
                }
                _ = ioGroup.wait(timeout: .now() + 1.0)
                throw MontserratError.timeout("\(URL(fileURLWithPath: executable).lastPathComponent) exceeded \(Int(ceil(timeout)))s")
            }
            _ = ioGroup.wait(timeout: .now() + 2.0)
        } else {
            ioGroup.wait()
            process.waitUntilExit()
        }

        let outString = String(data: outBox.data, encoding: .utf8) ?? ""
        let errString = String(data: errBox.data, encoding: .utf8) ?? ""

        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: outString,
            stderr: errString
        )
    }

    public static func runShell(_ command: String, timeout: TimeInterval? = nil) throws -> CommandResult {
        return try run("/bin/bash", arguments: ["-c", command], timeout: timeout)
    }
}
