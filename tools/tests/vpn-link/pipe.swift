// Real pipes with inert children. No ifconfig, elevation or service registration.
import Foundation
@main struct PipeTest {
    static func child(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = args
        return p
    }
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if let mode = args.first {
            alarm(8) // Test child only. Never leave even a failing fixture behind.
            switch mode {
            case "ignore child", "auto-reap":
                if mode == "ignore child" { signal(SIGCHLD, SIG_IGN) }
                else {
                    var action = sigaction()
                    sigemptyset(&action.sa_mask); action.sa_flags = SA_NOCLDWAIT
                    guard sigaction(SIGCHLD, &action, nil) == 0 else { exit(2) }
                }
                do {
                    _ = try VPNLinkCommand.capture(CommandLine.arguments[0], arguments: ["unexpected launch",args[1]])
                    exit(3)
                } catch VPNLinkIdentity.Failure.unsafe { exit(0) }
                catch { exit(4) }
            case "unexpected launch":
                try Data([1]).write(to: URL(fileURLWithPath: args[1]))
            case "output":
                FileHandle.standardOutput.write(Data(repeating: 65, count: 64 * 1024))
            case "too much output":
                FileHandle.standardOutput.write(Data(repeating: 65, count: 160 * 1024))
            case "delay": Thread.sleep(forTimeInterval: 4)
            case "fail": exit(1)
            case "wrong": FileHandle.standardOutput.write(Data([3])); exit(1)
            case "silent": _ = FileHandle.standardInput.readDataToEndOfFile(); exit(1)
            case "parent exits":
                // Abrupt parent death: no deinit, no stop(), no signal to the worker.
                let pipe = VPNLinkPipe()
                let started = try pipe.start(child(["detached witness",args[1]]), milliseconds: 2000)
                _exit(started ? 0 : 1)
            case "detached witness":
                guard VPNLinkPipe.parentWaiting(), VPNLinkPipe.serve() else { exit(1) }
                try Data("EOF".utf8).write(to: URL(fileURLWithPath: args[1]), options:.atomic)
            default:
                guard VPNLinkPipe.serve() else { exit(1) }
                if mode == "slow cleanup" { Thread.sleep(forTimeInterval: 0.25) }
            }
            exit(0)
        }
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: absent) }
        for mode in ["ignore child","auto-reap"] {
            let isolated = child([mode,absent.path]); try isolated.run(); isolated.waitUntilExit()
            precondition(isolated.terminationStatus == 0 && !FileManager.default.fileExists(atPath: absent.path),
                         "refuse before spawn when a wait slot cannot be owned")
        }
        print("PASS refuse ignored SIGCHLD and auto-reap before launching a command")
        let command = CommandLine.arguments[0]
        let large = try VPNLinkCommand.capture(command, arguments: ["output"], milliseconds: 2000)
        precondition(large.utf8.count == 64 * 1024)
        for mode in ["too much output", "delay", "fail"] {
            do {
                _ = try VPNLinkCommand.capture(command, arguments: [mode], milliseconds: mode == "delay" ? 100 : 2000)
                preconditionFailure("invalid command result")
            } catch VPNLinkIdentity.Failure.unsafe {} // a reaped failure, not an unconfirmed mutation
        }
        print("PASS bounded command: drain large output, reject excess/nonzero, terminate and reap owned timeout")
        for mode in ["fail", "wrong", "silent", "ready", "slow cleanup"] {
            let pipe = VPNLinkPipe(), worker = child([mode])
            let admitted = try pipe.start(worker, milliseconds: mode == "silent" ? 300 : 2000)
            precondition(admitted == (mode == "ready" || mode == "slow cleanup"), mode)
            if admitted { precondition(worker.isRunning) }
            if mode == "slow cleanup" {
                precondition(!pipe.stop(timeout: .nanoseconds(0)), "timeout does not prove cleanup")
            }
            let stopped = pipe.stop()
            precondition(!worker.isRunning)
            precondition(stopped == admitted && pipe.stop() == stopped)
        }
        // A byte is not EOF and must not yield a zero exit.
        let worker = child(["invalid input"]), control = Pipe(), ack = Pipe()
        worker.standardInput = control; worker.standardOutput = ack
        try worker.run()
        precondition(ack.fileHandleForReading.readData(ofLength: 1) == Data([1]))
        try control.fileHandleForWriting.write(contentsOf: Data([9]))
        worker.waitUntilExit()
        precondition(worker.terminationReason == .exit && worker.terminationStatus == 1)

        let witness = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: witness) }
        let parent = child(["parent exits",witness.path]); try parent.run(); parent.waitUntilExit()
        precondition(parent.terminationReason == .exit && parent.terminationStatus == 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline && !FileManager.default.fileExists(atPath: witness.path) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let seen = try? Data(contentsOf: witness)
        precondition(seen == Data("EOF".utf8), "orphan must observe actual EOF on abrupt parent exit")
        print("PASS real pipe: refusal, timeout, late cleanup, invalid input, repeated stop and abrupt parent exit")
    }
}
