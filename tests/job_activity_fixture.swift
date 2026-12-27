struct EscapeReport {}
enum EscapeScanGate {
    enum Review { case ask, hold }
    struct Held: Error { let report: EscapeReport }
}
struct JobActivity {
    static let shared = Self()
    enum Phase { case installing, signing }
    enum Outcome { case done, failed, needsReview([String]) }
    func begin(_ phase: Phase, _ name: String, remaining: Int) {}
    func extendInstall(remaining: Int) {}
    func finish(_ phase: Phase, _ result: Outcome) {}
}
enum DownloadAlert {
    case finished, problem
    static func reportSigning(signed: [String], failed: [String], held: [String]) {}
}
struct InstallHistory {
    static let shared = Self()
    enum Event { case installed, signed }
    func record(_ app: AppInfoPresentable, _ event: Event) {}
}
