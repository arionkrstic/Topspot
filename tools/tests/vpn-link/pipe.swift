// Real pipes with an inert child. No ifconfig, elevation or service registration.
import Foundation
@main struct PipeTest {
    static func main() throws {
        if CommandLine.arguments.count == 2 {
            let mode = CommandLine.arguments[1]
            if mode == "fail" { exit(1) }
            if mode == "wrong" { FileHandle.standardOutput.write(Data([3])); exit(1) }
            if mode == "silent" { _ = FileHandle.standardInput.readDataToEndOfFile(); exit(1) }
            VPNLinkPipe.serve()
            exit(0)
        }
        for mode in ["fail", "wrong", "silent", "ready"] {
            let pipe = VPNLinkPipe()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); child.arguments = [mode]
            let admitted = try pipe.start(child, milliseconds: 600)
            precondition(admitted == (mode == "ready"), mode)
            if admitted { precondition(child.isRunning) }
            let stopped = pipe.stop()
            precondition(!child.isRunning)
            precondition(stopped == admitted)
            precondition(pipe.stop() == stopped)
        }
        print("PASS real pipe: early exit, invalid readiness, timeout, EOF teardown and repeat stop")
    }
}
