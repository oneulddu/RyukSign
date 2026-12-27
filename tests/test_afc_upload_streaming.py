"""Verify pairing-install AFC chunked streaming: bytes, chunking, errors, and peak memory."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
proxy = (root / 'IDeviceKitten/Sources/IDeviceSwift/InstallationProxy/InstallationProxy.swift').read_text()
upload = proxy[proxy.index('let data = try Data(contentsOf: url'):proxy.index('let afc_file_close_result')]
assert '.mappedIfSafe' in upload, 'the upload should permit file-backed pages'

program = r'''
import Foundation

struct Stop: Error {}

func maxResidentBytes() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Int(usage.ru_maxrss) // bytes on Darwin
}

final class Proxy {
    var closed = false
    var write: (UnsafeBufferPointer<UInt8>) -> Stop? = { _ in nil }
    var progress: (Double) -> Void = { _ in }
    func _updateUploadProgress(with value: Double) async throws { progress(value) }
    func afc_file_close(_ file: Int) -> Stop? { closed = true; return nil }
    func idevice_error_free(_ error: Stop?) {}
    func IDeviceSwiftError(_ error: Stop?) -> Stop { error! }
    func afc_file_write(_ file: Int, _ pointer: UnsafePointer<UInt8>?, _ count: Int) -> Stop? {
        write(UnsafeBufferPointer(start: pointer, count: count))
    }
    func streamFile(at url: URL) async throws {
        let fileHandle = 1
''' + upload + r'''
    }
}

func run(_ data: [UInt8], chunk: Int, dir: URL, failAt: Int? = nil) async throws -> ([Int], [UInt8], [Double]) {
    let url = dir.appendingPathComponent(UUID().uuidString)
    try Data(data).write(to: url)
    var sizes: [Int] = []
    var bytes: [UInt8] = []
    var progress: [Double] = []
    let proxy = Proxy()
    proxy.write = { part in
        if let failAt, sizes.count == failAt { return Stop() }
        sizes.append(part.count)
        bytes.append(contentsOf: part)
        return nil
    }
    proxy.progress = { progress.append($0) }
    try await proxy.streamFile(at: url)
    return (sizes, bytes, progress)
}

@main struct Check {
    static func main() async throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let chunk = 4 * 1024 * 1024
        for size in [0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk + 5] {
            let data = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            let (sizes, bytes, progress) = try await run(data, chunk: chunk, dir: dir)
            precondition(bytes == data, "bytes differ for size \(size)")
            precondition(sizes.dropLast().allSatisfy { $0 == chunk }, "short middle chunk for \(size)")
            precondition(sizes.count == (size + chunk - 1) / chunk, "chunk count for \(size)")
            precondition(progress.count == sizes.count)
            precondition(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
            if size > 0 { precondition(progress.last == 1) }
        }

        // A failed AFC write stops the upload and reaches the caller.
        do {
            _ = try await run([UInt8](repeating: 1, count: 5 * chunk), chunk: chunk, dir: dir, failAt: 2)
            preconditionFailure("write error was swallowed")
        } catch is Stop {}

        do {
            try await Proxy().streamFile(at: dir.appendingPathComponent("missing"))
            preconditionFailure("missing file was accepted")
        } catch {}

        let cancelled = Proxy()
        let cancelURL = dir.appendingPathComponent("cancel.ipa")
        try Data(repeating: 1, count: chunk + 1).write(to: cancelURL)
        var delivered = 0
        cancelled.write = { part in delivered += part.count; return nil }
        cancelled.progress = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        do {
            try await Task { try await cancelled.streamFile(at: cancelURL) }.value
            preconditionFailure("cancellation ignored")
        } catch is CancellationError {}
        precondition(cancelled.closed && delivered == chunk)

        // Touch only chunk boundaries so resident file-backed pages don't count as heap copies.
        let large = dir.appendingPathComponent("large.ipa")
        let largeSize = 768 * 1024 * 1024
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let writer = try FileHandle(forWritingTo: large)
        let block = Data(repeating: 0xA5, count: 16 * 1024 * 1024)
        for _ in 0..<(largeSize / block.count) { writer.write(block) }
        try writer.close()

        let before = maxResidentBytes()
        var total = 0
        var checksum: UInt64 = 0
        let proxy = Proxy()
        proxy.write = { part in
            total += part.count
            checksum &+= UInt64(part[part.count - 1])
            return nil
        }
        try await proxy.streamFile(at: large)
        precondition(checksum == UInt64(largeSize / chunk) * 0xA5)
        let growth = maxResidentBytes() - before
        precondition(total == largeSize)
        precondition(growth < 160 * 1024 * 1024, "peak memory grew by \(growth) bytes")
        print("ok: streamed \(largeSize >> 20)MB, peak RSS growth \(growth >> 20)MB")
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    source = tmp / 'main.swift'
    source.write_text(program)
    binary = tmp / 'check'
    subprocess.run(['xcrun', 'swiftc', '-O', '-parse-as-library', str(source), '-o', str(binary)], check=True)
    data = tmp / 'data'
    data.mkdir()
    subprocess.run([str(binary), str(data)], check=True)
print('afc upload streaming: ok')
