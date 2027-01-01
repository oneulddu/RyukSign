"""Run the signing plist guard and crash-report handoff with host Foundation."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / "RyukSign"
utilities = root / "Utilities"
signer = (utilities / "Handlers/SigningHandler.swift").read_text()
# The broken beta Date witnesses cannot be exercised on the macOS host.
for path in [utilities / "AppCompatibility.swift", root / "Backend/Observable/AppInstaller.swift",
             root.parent / "RyukSignWidgetExtension/CertificateWidget.swift"]:
    assert not re.search(r"\b(?:now|nextStateCheck|expiration|entry\.date)\s*(?:>=|<=)|(?:>=|<=)\s*(?:now|nextStateCheck|entry\.date|Date\(\)|(?:leaf|profile)\.)", path.read_text()), path
start = signer.index("guard\n\t\t\tlet infoDictionary", signer.index("func modify()"))
guard = signer[start:signer.index('SigningLog.shared.info', start)]
crash = utilities / "Crash"
reporter = (crash / "CrashReporter.swift").read_text()
reporter = reporter.replace("import UIKit", "").replace("import NimbleExtensions", "")
reporter = reporter.replace("URL.applicationSupportDirectory", "URL(fileURLWithPath: CommandLine.arguments[1])")
shared = (root / "Backend/Storage/Storage+Shared.swift").read_text()
zoom = (root.parent / "NimbleKit/Sources/NimbleExtensions/View/View+compatNavTransition.swift").read_text()
program = reporter + '\n' + shared[shared.index("struct AnyApp:"):shared.index("protocol AppInfoPresentable")] + r'''
protocol AppInfoPresentable { var uuid: String? { get } }
final class App: AppInfoPresentable { var uuid: String? = "signed" }
class UIViewController: NSObject {
    var presentedViewController: UIViewController?
    weak var presentingViewController: UIViewController?
    var preferredTransition: NSObject?
    var viewIfLoaded: View?
    struct View { var superview: NSObject? }
    var animated: Bool?
    @objc dynamic func dismiss(animated: Bool, completion: (() -> Void)?) {
        self.animated = animated
        completion?()
    }
}
''' + zoom[zoom.index("extension UIViewController {"):] + r'''
extension String { static func localized(_ value: String) -> String { value } }
extension Bundle { var version: String { "fixture" }; var exec: String { "test" } }
enum UIDevice { static let current = Device(); struct Device { let systemName = "fixture", systemVersion = "1" } }
enum SigningFileHandlerError: Error { case infoPlistNotFound }
func readInfo(_ movedAppPath: URL) throws -> NSMutableDictionary {
''' + guard + r'''
    return infoDictionary
}
@main struct Check {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let pending = root.appendingPathComponent("CrashReports/pending.log")
        let fm = FileManager.default
        switch CommandLine.arguments[2] {
        case "signal":
            signal(SIGABRT, SIG_IGN)
            CrashReporter.install()
            raise(SIGABRT)
            let report = try String(contentsOf: pending, encoding: .utf8)
            precondition(report.contains("Version: fixture") && report.contains("Time: ") && report.contains("Signal: SIGABRT"))
            precondition(!report.contains("Backtrace:") && !report.contains("Exception:"))
        case "signal-read":
            CrashReporter.install()
            precondition(CrashReporter.takeLastReport()?.summary.hasPrefix("SIGABRT") == true)
        case "write":
            signal(SIGABRT, SIG_IGN)
            CrashReporter.install()
            precondition(CrashReporter.takeLastReport() == nil)
            FRCrashHandlerSetException("Exception: Example\nReason: failed & stopped\n")
            raise(SIGABRT)
            precondition(fm.fileExists(atPath: pending.path))
        case "read":
            CrashReporter.install()
            guard let report = CrashReporter.takeLastReport() else { fatalError("no report after relaunch") }
            precondition(report.summary == "Example: failed & stopped")
            precondition(fm.fileExists(atPath: report.url.path) && !fm.fileExists(atPath: pending.path))
            precondition(CrashReporter.takeLastReport() == nil)
            let url = CrashReporter.issueURL(for: report)!
            precondition(url.scheme == "https" && url.host == "github.com" && url.path == "/oneulddu/RyukSign/issues/new")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(items.first { $0.name == "body" }?.value?.contains("failed & stopped") == true)
        default:
            let base = App()
            let item = AnyApp(base: base)
            base.uuid = nil
            precondition(item.id == "signed")
            let anonymous = AnyApp(base: base, archive: true)
            precondition(anonymous.id == anonymous.id && anonymous.archive)
            _ = UIViewController.installZoomDismissGuard
            let presenter = UIViewController(), closing = UIViewController()
            presenter.presentedViewController = closing
            closing.presentingViewController = presenter
            closing.preferredTransition = NSObject()
            var completed = false
            presenter.dismiss(animated: true) { completed = true }
            precondition(presenter.animated == false && completed)
            closing.viewIfLoaded = .init(superview: nil)
            closing.dismiss(animated: true, completion: nil)
            precondition(closing.animated == false)
            closing.viewIfLoaded = .init(superview: NSObject())
            closing.dismiss(animated: true, completion: nil)
            precondition(closing.animated == true)
            closing.preferredTransition = nil
            closing.viewIfLoaded = nil
            closing.dismiss(animated: true, completion: nil)
            precondition(closing.animated == true)
            CrashReporter.install()
            precondition(CrashReporter.takeLastReport() == nil)
            let file = root.appendingPathComponent("Info.plist")
            for data in [nil, Data("invalid".utf8)] {
                try data?.write(to: file)
                do { _ = try readInfo(root); fatalError("unreadable plist accepted") }
                catch SigningFileHandlerError.infoPlistNotFound {}
            }
            try Data("<plist version=\"1.0\"><dict><key>name</key><string>App</string></dict></plist>".utf8).write(to: file)
            let info = try readInfo(root)
            precondition(info["name"] as? String == "App")
        }
    }
}
'''
with tempfile.TemporaryDirectory(prefix="ryuksign-feather-") as temp:
    work = Path(temp)
    (work / "Check.swift").write_text(program)
    subprocess.run(["xcrun", "clang", "-c", crash / "FRCrashHandler.c", "-o", work / "handler.o"], check=True)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-import-objc-header", crash / "FRCrashHandler.h",
                    work / "Check.swift", work / "handler.o", "-o", work / "check"], check=True)
    for mode in ("signal", "signal-read", "write", "read", "clean"):
        subprocess.run([work / "check", work, mode], check=True)
print("PASS: signing date and plist guards; next-launch crash handoff and issue URL")
