import Darwin
import Foundation
import ApexAgentCore

/// Runs the macOS on-device command without a reader task that can outlive the deadline.
enum FMIntentSupport {
    enum Failure: LocalizedError, CustomNSError {
        case unavailable
        case launch(Int32)
        case exited(Int32)
        case timeout
        case io
        case outputLimit

        static var errorDomain: String { "FMIntentSupport" }

        var errorCode: Int {
            if case .unavailable = self { return -1 }
            return -2
        }

        var errorUserInfo: [String: Any] {
            [NSLocalizedDescriptionKey: errorDescription ?? "fm could not complete."]
        }

        var errorDescription: String? {
            switch self {
            case .unavailable: "fm CLI not found or not executable."
            case .launch(let code): "fm could not launch (error \(code))."
            case .exited(let status): "fm exited unsuccessfully (wait status \(status))."
            case .timeout: "fm CLI timed out."
            case .io: "fm CLI output could not be read."
            case .outputLimit: "fm CLI exceeded its output limit."
            }
        }
    }

    @TaskLocal static var executableURL = URL(fileURLWithPath: "/usr/bin/fm")

    static func runFM(
        prompt: String,
        instructions: String = "",
        model: String = "system",
        timeoutSeconds: TimeInterval = 30
    ) async throws -> String {
        let executable = executableURL
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Failure.unavailable
        }
        var args = ["respond", "--model", model, "--stream"]
        if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["--instructions", instructions]
        }
        args.append(prompt)
        let command = [executable.path] + args
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeoutSeconds))

        do {
            return try await AFMCallSerializer.shared.withExclusiveLock(deadline: deadline) {
                try await runChild(command, clock: clock, deadline: deadline)
            }
        } catch is AFMCallSerializer.LockDeadlineExceeded {
            throw Failure.timeout
        }
    }

    /// Use a directly owned, unreaped child PID. No signal can hit a reused PID.
    /// Drain stdout without waiting for EOF, and discard stderr rather than letting it fill a pipe.
    private static func runChild(
        _ command: [String], clock: ContinuousClock, deadline: ContinuousClock.Instant
    ) async throws -> String {
        try Task.checkCancellation()
        guard clock.now < deadline else { throw Failure.timeout }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw Failure.io }
        let reader = fds[0]
        var writer = fds[1]
        defer {
            close(reader)
            if writer >= 0 { close(writer) }
        }
        guard reader > STDERR_FILENO, writer > STDERR_FILENO,
              fcntl(reader, F_SETFL, O_NONBLOCK) != -1,
              fcntl(reader, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(writer, F_SETFD, FD_CLOEXEC) != -1 else { throw Failure.io }

        var actions: posix_spawn_file_actions_t?
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { throw Failure.launch(code) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for result in [
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO),
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0),
            posix_spawn_file_actions_addclose(&actions, reader),
            posix_spawn_file_actions_addclose(&actions, writer)
        ] where result != 0 {
            throw Failure.launch(result)
        }

        var argv = command.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { throw Failure.io }
        argv.append(nil)
        // Do not pass provider keys or unrelated app environment to the child.
        let environ = ProcessInfo.processInfo.environment
        let env = ["PATH=/usr/bin:/bin"] + ["HOME", "TMPDIR"].compactMap { name in
            environ[name].map { "\(name)=\($0)" }
        }
        var envp = env.map { strdup($0) }
        defer { envp.forEach { free($0) } }
        guard envp.allSatisfy({ $0 != nil }) else { throw Failure.io }
        envp.append(nil)

        var pid: pid_t = 0
        code = posix_spawn(&pid, command[0], &actions, nil, &argv, &envp)
        if code == ENOENT { throw Failure.unavailable }
        guard code == 0 else { throw Failure.launch(code) }
        close(writer)
        writer = -1

        var ownsChild = true
        var status: Int32 = 0
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)

        do {
            while true {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw Failure.timeout }
                let exited = try checkExit(pid, status: &status, ownsChild: &ownsChild)

                while true {
                    try Task.checkCancellation()
                    guard clock.now < deadline else { throw Failure.timeout }
                    let count = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
                    if count > 0 {
                        guard data.count + count <= 1_048_576 else { throw Failure.outputLimit }
                        data.append(contentsOf: buffer.prefix(count))
                    } else if count == 0 || errno == EAGAIN {
                        break
                    } else if errno != EINTR {
                        throw Failure.io
                    }
                }
                if exited {
                    guard status == 0 else { throw Failure.exited(status) }
                    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                try await clock.sleep(for: .milliseconds(10))
            }
        } catch {
            if ownsChild { await stopChild(pid) }
            throw error
        }
    }

    private static func checkExit(_ pid: pid_t, status: inout Int32, ownsChild: inout Bool) throws -> Bool {
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            ownsChild = false
            return true
        }
        if result == -1, errno != EINTR {
            if errno == ECHILD { ownsChild = false }
            throw Failure.io
        }
        return false
    }

    private static func stopChild(_ pid: pid_t) async {
        // Detached cleanup is not cancelled with its caller. Each synchronous wait is nonblocking.
        await Task.detached {
            let clock = ContinuousClock()
            let grace = clock.now.advanced(by: .milliseconds(100))
            var ownsChild = true
            var status: Int32 = 0
            guard (try? checkExit(pid, status: &status, ownsChild: &ownsChild)) == false, ownsChild else { return }
            kill(pid, SIGTERM)
            while clock.now < grace {
                if (try? checkExit(pid, status: &status, ownsChild: &ownsChild)) != false { return }
                try? await clock.sleep(for: .milliseconds(10))
            }
            guard (try? checkExit(pid, status: &status, ownsChild: &ownsChild)) == false, ownsChild else { return }
            kill(pid, SIGKILL)
            let reapDeadline = clock.now.advanced(by: .seconds(1))
            while clock.now < reapDeadline {
                if (try? checkExit(pid, status: &status, ownsChild: &ownsChild)) != false { return }
                try? await clock.sleep(for: .milliseconds(10))
            }
            // A kernel-stalled child must not delay the caller. Reap asynchronously if it exits late.
            if ownsChild {
                Task.detached {
                    var delayedStatus: Int32 = 0
                    var stillOwned = true
                    while (try? checkExit(pid, status: &delayedStatus, ownsChild: &stillOwned)) == false {
                        try? await clock.sleep(for: .milliseconds(100))
                    }
                }
            }
        }.value
    }
}
