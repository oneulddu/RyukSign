"""Offline Files ZIP interoperability, extraction boundary and SwiftPM pin checks."""
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import uuid
import zipfile

from test_source_updates import production


ROOT = Path(__file__).resolve().parents[1]


def test_package_pins():
    project = ROOT / "RyukSign.xcodeproj"
    assert "marmelroy/zip" not in (project / "project.pbxproj").read_text().lower()
    locks = []
    for workspace in (project / "project.xcworkspace", ROOT / "RyukSign.xcworkspace"):
        lock = (workspace / "xcshareddata/swiftpm/Package.resolved").read_text()
        assert "marmelroy/zip" not in lock.lower()
        pins = {p["identity"]: p["state"] for p in json.loads(lock)["pins"]}
        for name, minimum in {"swift-nio": (2, 100, 0), "swift-nio-extras": (1, 34, 1),
                              "swift-nio-http2": (1, 45, 0)}.items():
            assert tuple(map(int, pins[name]["version"].split("."))) >= minimum, (workspace, name)
        locks.append(lock)
    assert locks[0] == locks[1]


HARNESS = r'''
import Foundation
import ZIPFoundation

extension String { static func localized(_ text: String) -> String { text } }
extension FileManager {
    func uniqueTemporaryDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
    }
    func createDirectoryIfNeeded(at url: URL) throws { try createDirectory(at: url, withIntermediateDirectories: true) }
}
enum AppFileHandler { static let extractionBufferSize = 256 * 1024 }
enum ArchiveHandler { static let exportCompression = ZipCompression.DefaultCompression }
struct CertificatePair { let nickname: String?, password: String?, root: URL }
struct Storage {
    enum Kind { case certificate, provision }
    struct Provision { let Name: String }
    static let shared = Storage()
    func getProvisionFileDecoded(for cert: CertificatePair) -> Provision? { nil }
    func getFile(_ kind: Kind, from cert: CertificatePair) -> URL? {
        cert.root.appendingPathComponent(kind == .certificate ? "test.p12" : "test.mobileprovision")
    }
}
enum DebArchive {
    static func extractData(from: URL, into: URL) async throws -> [URL] { fatalError("Unexpected Debian extraction") }
}

@main struct Check {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let password = CommandLine.arguments[2]
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        let fm = FileManager.default
        let cert = CertificatePair(nickname: "Work: Signing", password: password, root: root)
        guard let exported = CertificateExporter.makeZip(for: cert) else { fatalError("Certificate export failed") }
        precondition(exported.lastPathComponent == "Work_ Signing.zip")
        try fm.moveItem(at: exported, to: url("certificate.zip"))
        try ZipWriter.write([url("My:Tweak.dylib"), url("My_Tweak.dylib")], to: url("tweaks.zip"))
        for level in ZipCompression.allCases {
            let raw = level.rawValue
            try ArchiveEngine.zip(directory: url("Payload"), to: url("ipa-\(raw).zip"),
                                  compression: level, progress: { _ in })
            for (name, key) in [("files", nil), ("protected", password)] {
                try ZipWriter.write([url("Payload/levels.bin")], to: url("\(name)-\(raw).zip"),
                                    password: key, level: Int32(raw))
            }
        }
        let expected = try Data(contentsOf: url("bundle/文.ipa"))
        for name in ["missing", "malformed", "late-record", "absolute", "symlink", "traversal",
                     "backslash", "drive", "nul", "encrypted-traversal", "encrypted-symlink"] {
            do {
                try ZipListing.requireSafe(url(name + ".zip"))
                fatalError("Accepted \(name)")
            } catch {}
        }
        precondition(!ZipListing.wrapsApps(url("payload.zip")))
        precondition(!ZipListing.wrapsApps(url("resource.zip")))
        precondition(ZipListing.wrapsApps(url("wrapper.zip")))
        for (name, key, level) in [("plain", nil, Int32(1)), ("encrypted", password, -1), ("stored", password, 0)] {
            let zip = url(name + ".zip")
            var updates = [Double]()
            try ZipWriter.write([url("bundle")], to: zip, password: key, level: level) { updates.append($0) }
            precondition(updates.last == 1 && updates.contains { $0 > 0 && $0 < 1 })
            precondition(ZipListing.isEncrypted(zip) == (key != nil))
            precondition(ZipListing.wrapsApps(zip))
            try ZipListing.requireSafe(zip)
            let out = try await FileOperations.extract(zip, into: root, password: key)
            let data = try Data(contentsOf: out.appendingPathComponent("bundle/文.ipa"))
            precondition(data == expected)
            precondition(fm.fileExists(atPath: out.appendingPathComponent("bundle/empty").path))
        }
        let external = try await FileOperations.extract(url("external.zip"), into: root, password: password)
        let bytes = try Data(contentsOf: external.appendingPathComponent("ok.txt"))
        precondition(bytes == Data("third party".utf8))
        for name in ["encrypted", "encrypted-traversal", "encrypted-symlink", "bad-crc"] {
            let zip = url(name + ".zip")
            precondition(ZipListing.isEncrypted(zip))
            let target = FileOperations.uniqueURL(url(name))
            do {
                _ = try await FileOperations.extract(zip, into: root, password: name == "encrypted" ? password + "!" : password)
                fatalError("Extracted \(name)")
            } catch FileOperationError.wrongPassword {
                precondition(name == "encrypted" || name == "bad-crc")
            } catch {
                precondition(name == "encrypted-traversal" || name == "encrypted-symlink", "\(error)")
            }
            precondition(!fm.fileExists(atPath: target.path) && !fm.fileExists(atPath: url("out").path))
        }
        do {
            try await AppArchiver.unzip(url("encrypted.zip"), to: url("import"))
            fatalError("App import unexpectedly accepted encrypted input")
        } catch {}
    }
}
'''


def test_files_zip():
    with tempfile.TemporaryDirectory(prefix="files-zip-") as directory:
        work = Path(directory)
        content = bytes(range(256)) * 1024
        (work / "bundle").mkdir()
        (work / "bundle/文.ipa").write_bytes(content)
        (work / "bundle/empty").touch()
        for name, paths in {"absolute": ["/outside"], "traversal": ["a/../out"], "drive": ["C:/outside"],
                            "backslash": ["a\\..\\out"], "nul": ["null:byte"], "symlink": ["link"],
                            "payload": ["signed.ipa", "Payload/Test.app/Info.plist"], "resource": ["._app.ipa"],
                            "wrapper": ["build/Test.TIPA"], "late-record": ["valid.ipa", "other"]}.items():
            path = work / (name + ".zip")
            with zipfile.ZipFile(path, "w") as archive:
                for member in paths:
                    info = zipfile.ZipInfo(member)
                    if name == "symlink":
                        info.external_attr = (stat.S_IFLNK | 0o777) << 16
                    archive.writestr(info, b"file")
            if name == "nul":
                path.write_bytes(path.read_bytes().replace(b"null:byte", b"null\x00byte"))
            if name == "late-record":
                data = bytearray(path.read_bytes())
                data[data.rindex(b"PK\x01\x02")] = 0
                path.write_bytes(data)
        (work / "malformed.zip").write_bytes(b"PK\x03\x04")
        password = uuid.uuid4().hex
        (work / "test.p12").write_bytes(b"certificate")
        (work / "test.mobileprovision").write_bytes(b"profile")
        (work / "My:Tweak.dylib").write_bytes(b"one")
        (work / "My_Tweak.dylib").write_bytes(b"two")
        level_input = b"".join(f"package {i % 97}: build {i % 31} // {i % 5}\n".encode() for i in range(7000))
        (work / "Payload").mkdir()
        (work / "Payload/levels.bin").write_bytes(level_input)
        (work / "ok.txt").write_bytes(b"third party")
        subprocess.run(["/usr/bin/zip", "-q", "-0", "-P", password, "external.zip", "ok.txt"], cwd=work, check=True)
        external = (work / "external.zip").read_bytes()
        (work / "encrypted-traversal.zip").write_bytes(external.replace(b"ok.txt", b"../out"))
        link = bytearray(external)
        central = link.rindex(b"PK\x01\x02")
        link[central + 38:central + 42] = ((stat.S_IFLNK | 0o777) << 16).to_bytes(4, "little")
        (work / "encrypted-symlink.zip").write_bytes(link)
        corrupt = bytearray(external)
        with zipfile.ZipFile(work / "external.zip") as archive:
            info = archive.getinfo("ok.txt")
            corrupt[30 + len(info.filename) + int.from_bytes(external[28:30], "little") + info.compress_size - 1] ^= 1
        (work / "bad-crc.zip").write_bytes(corrupt)
        subprocess.run(["swiftc", "-emit-module", "-emit-library", "-module-name", "ZIPFoundation",
                        *sorted((ROOT / "ZIPFoundation/Sources/ZIPFoundation").glob("*.swift")),
                        "-o", work / "libZIPFoundation.dylib"], cwd=work, check=True)
        harness = work / "Check.swift"
        harness.write_text(HARNESS + production("RyukSign/Views/Files/FileOperations.swift", ("NimbleExtensions",)))
        subprocess.run(["swiftc", "-parse-as-library", "-I", work, "-L", work, "-lZIPFoundation",
                        "-Xlinker", "-rpath", "-Xlinker", work, harness, ROOT / "RyukSign/Views/Files/ZipWriter.swift",
                        ROOT / "RyukSign/Utilities/ZipListing.swift", ROOT / "RyukSign/Extensions/ZipCompression+cases.swift",
                        *(ROOT / f"RyukSign/Utilities/Handlers/{name}.swift" for name in
                          ("AppArchiver", "ArchiveEngine", "ArchiveExtraction", "CertificateExporter")),
                        "-o", work / "check"], check=True)
        subprocess.run([work / "check", work, password], cwd=work, check=True)
        with zipfile.ZipFile(work / "certificate.zip") as archive:
            assert {name: archive.read(name) for name in archive.namelist()} == {
                "Work_ Signing.p12": b"certificate", "Work_ Signing.mobileprovision": b"profile",
                "password.txt": password.encode()}
        with zipfile.ZipFile(work / "tweaks.zip") as archive:
            assert archive.read("My_Tweak.dylib") == b"one"
            assert archive.read("My_Tweak (2).dylib") == b"two"
        for export in ("ipa", "files", "protected"):
            sizes = {}
            for level in (0, 1, -1, 9):
                with zipfile.ZipFile(work / f"{export}-{level}.zip") as archive:
                    info = archive.getinfo("Payload/levels.bin" if export == "ipa" else "levels.bin")
                    assert info.compress_type == (zipfile.ZIP_STORED if level == 0 else zipfile.ZIP_DEFLATED)
                    assert bool(info.flag_bits & 1) == (export == "protected")
                    assert archive.read(info, pwd=password.encode()) == level_input
                    sizes[level] = info.compress_size
            assert sizes[0] > sizes[1] > sizes[-1] > sizes[9], (export, sizes)
        for name in ("plain", "encrypted", "stored"):
            with zipfile.ZipFile(work / (name + ".zip")) as archive:
                info = archive.getinfo("bundle/文.ipa")
                assert info.flag_bits & 0x800
                assert bool(info.flag_bits & 1) == (name != "plain")
                assert info.compress_type == (zipfile.ZIP_STORED if name == "stored" else zipfile.ZIP_DEFLATED)
                assert archive.read(info, pwd=password.encode()) == content


if __name__ == "__main__":
    test_package_pins()
    test_files_zip()
    print("PASS: SwiftPM pins, ZIP listing, Files extraction, ZipCrypto, safe export names and compression levels")
