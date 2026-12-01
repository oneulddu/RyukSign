"""Exercise the manager's checks with controlled feed, clock, and bundle metadata."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "RyukSign/Backend/Observable/SelfUpdateManager.swift").read_text()


def section(start, end):
    return source[source.index(start):source.index(end)]


program = '''
import Foundation
enum Logger {
    static let misc = LoggerStub()
    struct LoggerStub { func error(_ message: String) {} }
}
enum UserDefaults {
    static let suite = UUID().uuidString
    static let standard = Foundation.UserDefaults(suiteName: suite)!
}
struct Bundle {
    static var main = Bundle()
    var version = "4.1.0"
    var infoDictionary: [String: Any]? = nil
}
extension String { static func localized(_ key: String) -> String { key } }
''' + section("struct SelfUpdateRelease:", "final class SelfUpdateManager:") + '''
final class SelfUpdateManager: NSObject {
''' + section("@Published private(set) var latest:", "private var _downloadContinuation").replace("@Published ", "") + section(
    "private let now:", "var certIndex:"
) + section("var ignoredVersions:", "func resolvedCertificate") + section(
    "func ignore(", "// MARK: - Install"
).replace("URLSession.shared.data(for: request)", "data(for: request)") + '''
    @MainActor var feed: Any = []
    @MainActor var onFetch: () async throws -> Void = {}
    @MainActor var requests = 0
    @MainActor func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests += 1
        try await onFetch()
        return (try JSONSerialization.data(withJSONObject: feed),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    static func fixture(_ now: @escaping () -> Date = Date.init) -> SelfUpdateManager {
        SelfUpdateManager(now: now)
    }
    @MainActor func offered(_ tags: String...) async -> String? {
        feed = tags.enumerated().map { ["id": $0.offset, "tag_name": $0.element] }
        await check()
        return available?.version
    }
}
func expect(_ ok: Bool, _ message: String) {
    if !ok { fputs("FAIL: " + message + "\\n", stderr); exit(1) }
}
@main struct Tests {
@MainActor static func main() async {
defer { UserDefaults.standard.removePersistentDomain(forName: UserDefaults.suite) }
var time = Date(timeIntervalSince1970: 1000)
let manager = SelfUpdateManager.fixture { time }
let versions = ["4.1.0", "4.1.0-r1", "4.1.0-r2", "4.1.0-r9", "4.1.0-r10", "4.1.1"]
for (i, a) in versions.enumerated() {
    for (j, b) in versions.enumerated() {
        expect(SelfUpdateManager.compare(a, b) == (i < j ? .orderedAscending : i > j ? .orderedDescending : .orderedSame), "ordering " + a + " vs " + b)
    }
}
expect(await manager.offered("v4.1.0-r1") == "4.1.0-r1", "base installation missed rebuild")
Bundle.main.infoDictionary = ["RyukSignRevision": "2"]
expect(await manager.offered("v4.1.0-r1") == nil, "offered older rebuild")
expect(await manager.offered("v4.1.0-r2") == nil && manager.latestSemver?.isInstalled == true, "installed rebuild not recognized")
expect(await manager.offered("v4.1.0-r10") == "4.1.0-r10" && manager.latestSemver?.isInstalled == false, "missed later rebuild")
expect(await manager.offered("v4.1.1") == "4.1.1", "missed newer base")
expect(await manager.offered("v4.0.0-r3", "v4.1.0-r10") == "4.1.0-r10", "later-published older rebuild hid a newer release")
for tag in ["v5.0", "v5.0.0.1", "v5.0.0-r0", "v5.0.0-rc1", "v5.0.0-r1-beta"] {
    expect(await manager.offered(tag) == nil, "offered invalid tag " + tag)
}
let feed: [[String: Any]] = [["id": 2, "tag_name": "v6.0.0", "prerelease": true],
                            ["id": 1, "tag_name": "v5.0.0"]]
manager.feed = feed
let before = manager.requests
var releaseFetch: CheckedContinuation<Void, Never>!
let launch = await withCheckedContinuation { (started: CheckedContinuation<Task<Void, Never>, Never>) in
    let task = Task { await manager.check(automatically: true) }
    manager.onFetch = {
        await withCheckedContinuation { releaseFetch = $0; started.resume(returning: task) }
    }
}
let foreground = Task {
    Task { releaseFetch.resume() }
    await manager.check(automatically: true)
    expect(manager.available?.version == "5.0.0", "foreground returned before shared result")
}
await manager.check()
expect(manager.available?.version == "5.0.0", "manual caller returned before shared result")
await foreground.value
await launch.value
expect(manager.requests == before + 1 && manager.presentUpdatePrompt, "overlap did not share one successful automatic check")
manager.presentUpdatePrompt = false
time.addTimeInterval(299)
manager.onFetch = { throw URLError(.notConnectedToInternet) }
await manager.check(automatically: true)
expect(manager.requests == before + 1 && !manager.presentUpdatePrompt, "throttled check fetched or re-prompted")
time.addTimeInterval(1)
await manager.check(automatically: true)
expect(manager.requests == before + 2 && !manager.presentUpdatePrompt, "failure at throttle boundary offered stale release")
expect(manager.lastCheckFailed, "network failure reported a successful check")
time.addTimeInterval(299)
manager.onFetch = {}
await manager.check(automatically: true)
expect(manager.requests == before + 2 && !manager.presentUpdatePrompt, "failed attempt was not throttled")
manager.remindLaterVersion("5.0.0")
await manager.check()
expect(!manager.lastCheckFailed, "successful manual retry retained the previous failure")
expect(manager.requests == before + 3 && manager.available?.version == "5.0.0", "reminder or throttle blocked manual lookup")
time.addTimeInterval(1)
await manager.check(automatically: true)
expect(!manager.presentUpdatePrompt, "reminded release prompted again")
let fresh = SelfUpdateManager.fixture { time }
fresh.feed = feed
await fresh.check(automatically: true)
expect(fresh.presentUpdatePrompt, "reminder survived relaunch")
fresh.onFetch = { fresh.isAutoCheckEnabled = false }
time.addTimeInterval(300)
await fresh.check(automatically: true)
expect(!fresh.presentUpdatePrompt, "consent revoked during fetch was ignored")
fresh.isAutoCheckEnabled = true
fresh.onFetch = { fresh.ignore("5.0.0") }
time.addTimeInterval(300)
await fresh.check(automatically: true)
expect(!fresh.presentUpdatePrompt && fresh.available == nil, "ignored release offered")
let relaunched = SelfUpdateManager.fixture()
expect(await relaunched.offered("v5.0.0") == nil, "ignore did not survive relaunch")
relaunched.feed = ["message": "not a release list"]
await relaunched.check()
expect(relaunched.lastCheckFailed, "HTTP 200 JSON object reported a successful release check")
print("Self-update version and check-policy regressions passed")
}
}
'''

with tempfile.TemporaryDirectory() as temp:
    main = Path(temp) / "main.swift"
    main.write_text(program)
    subprocess.run(["swiftc", "-parse-as-library", str(main), "-o", str(main.with_suffix(""))], check=True)
    subprocess.run([str(main.with_suffix(""))], check=True, timeout=10)
