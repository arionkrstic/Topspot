import Foundation
import TopspotCore

// topspot-trace: offline analysis of W2 trial traces (evidence/tools.md).
// Thin on purpose: argument handling, screening, analysis and output live in
// `TraceReport` in TopspotCore, where they are tested. This file only reads the files
// named on the command line and writes the result to standard output and standard error.

/// Reads one named input file as UTF-8 text, refusing directories and very large files.
func readInput(_ path: String) throws -> String {
    let maximumBytes = 64 * 1024 * 1024
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
        throw TraceReport.InputError("no such file")
    }
    guard !isDirectory.boolValue else { throw TraceReport.InputError("is a directory") }
    guard let handle = FileHandle(forReadingAtPath: path) else {
        throw TraceReport.InputError("cannot be opened")
    }
    defer { try? handle.close() }
    let data: Data
    do {
        data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
    } catch {
        throw TraceReport.InputError("read failed")
    }
    guard data.count <= maximumBytes else { throw TraceReport.InputError("larger than 64 MiB") }
    guard let text = String(data: data, encoding: .utf8) else { throw TraceReport.InputError("not UTF-8 text") }
    return text
}

let result = TraceReport.run(arguments: Array(CommandLine.arguments.dropFirst()), readFile: readInput)
if !result.standardOutput.isEmpty {
    FileHandle.standardOutput.write(Data(result.standardOutput.utf8))
}
if !result.standardError.isEmpty {
    FileHandle.standardError.write(Data(result.standardError.utf8))
}
exit(result.exitCode)
