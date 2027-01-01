"""Exercise production download lifecycle methods with a real loopback URLSession."""
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import subprocess
import tempfile
import threading
import time
import sys
from test_source_updates import declaration, production, network_sources

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
source = (root / 'RyukSign/Backend/Observable/DownloadManager.swift').read_text()

def between(first, following):
    start = source.index(first)
    return source[start:source.index(following, start)]

methods = between('\tfunc startDownload(', '\n\tfunc startArchive(')
methods = methods[:methods.index('\t@MainActor func startGitHubDownload')]
methods += between('\tfunc getDownloadTask(', '\n\tvar nonManualDownloads:')
methods += between('\tfunc pauseDownload(', '\n\tfunc pauseAllDownloads(')
methods += '\n' + declaration(source,'func resumeDownload(') + '\n'
methods += between('\tprivate func flushPendingProgress(', '\n\tprivate func sampleDownloadSpeed(')
methods += between('\tfunc getDownloadIndex(', '\n\tfunc getDownloadTask(')
methods += between('\tfunc handlePackageFile(', '\n}\n\n// MARK: - Source Apps')
delegates = (root / 'RyukSign/Backend/Observable/DownloadManager+Delegates.swift').read_text()
first = delegates.index('\tfunc urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo')
last = delegates.index('\tfunc urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError', first)
callbacks = delegates[first:last]
terminal = declaration(delegates, '\tfunc urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError')
callbacks += terminal.replace('func urlSession(', 'func terminalCompletion(', 1)
callbacks += "\n" + "\n".join(declaration(delegates, signature) for signature in
                              ("func handleFailure(", "private func retry(", "func pauseForNetworkError("))
auto_sign = (root / 'RyukSign/Backend/Observable/AutoSignManager.swift').read_text().replace('import SwiftUI', '')
batch_sign = production('RyukSign/Backend/Observable/BatchJobRunner.swift', ('SwiftUI',))
fr = production('RyukSign/Utilities/FR.swift')
signing = fr[fr.index('\t@MainActor static func signPackageFile('):fr.index('\tstatic func handleCertificateFiles(')]
download_model = (root / 'RyukSign/Backend/Observable/Download.swift').read_text()
phase = declaration(production('RyukSign/Backend/Observable/DownloadProgressAttributes.swift'), 'enum DownloadPhase:')
eligibility = '\n'.join([declaration(download_model, 'var phase: DownloadPhase'), declaration(download_model, 'var canPause:'),
                         declaration(production('RyukSign/Views/Download/DownloadPhaseStyle.swift'), 'var canCancel:')])
progress = download_model[download_model.index('private var pendingProgress:'):download_model.index('/// Owned by this Download instance')]
staging = download_model[download_model.index('\t/// Owned by this Download instance'):download_model.index('\tlet id: String')]
staging += declaration(download_model, '\tfunc stageFile(').replace('func stageFile(', 'func stageAfterLookup(')
staging += '\n' + declaration(download_model, '\tfunc removeStagedFiles(')
request_records = tempfile.TemporaryDirectory(prefix='ryuksign-download-requests-')
record_directory = Path(request_records.name)

payload = b"PK" + (bytes(range(256)) * 256)[2:]
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        (record_directory / self.path.strip('/')).touch()
        if self.path == '/remaining-primary':
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        try:
            for i in range(0, len(payload), 1024):
                self.wfile.write(payload[i:i+1024]); self.wfile.flush()
                if self.path == '/slow': time.sleep(.01)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *args): pass

program = (root / 'tests/job_activity_fixture.swift').read_text() + r'''
import Foundation
import Combine
// Production cancelDownload removes saved resume data from Documents. Keep that I/O isolated.
final class FileManager {
 static let `default`=FileManager()
 func urls(for directory:Foundation.FileManager.SearchPathDirectory,in domain:Foundation.FileManager.SearchPathDomainMask)->[URL] {
  [URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)]
 }
 func removeItem(at url:URL) throws {try Foundation.FileManager.default.removeItem(at:url)}
 func fileExists(atPath path:String)->Bool {Foundation.FileManager.default.fileExists(atPath:path)}
 var downloadStaging:URL {URL(fileURLWithPath:CommandLine.arguments[2]).appendingPathComponent("staging")}
 func createDirectory(at url:URL,withIntermediateDirectories make:Bool) throws {
  try Foundation.FileManager.default.createDirectory(at:url,withIntermediateDirectories:make)
 }
 func moveItem(at url:URL,to dst:URL) throws {try Foundation.FileManager.default.moveItem(at:url,to:dst)}
}
final class Pulse { func send() {} }
struct UIBackgroundTaskIdentifier: Equatable { static let invalid=UIBackgroundTaskIdentifier() }
final class UIApplication {
 static let shared=UIApplication(); var delegate:AnyObject?=AppDelegate()
 func beginBackgroundTask(_ handler:()->Void)->UIBackgroundTaskIdentifier { .invalid }
 func endBackgroundTask(_ id:UIBackgroundTaskIdentifier) {}
}
final class UNUserNotificationCenter {
 static let shared=UNUserNotificationCenter(); static func current()->UNUserNotificationCenter {shared}
 func removeDeliveredNotifications(withIdentifiers:[String]) {}
}
final class AppDelegate { static var submissions=0; func submitContinuedProcessingTask() {Self.submissions+=1} }
enum RyukSignAPI { static func applyAuthHeaders(to request: inout URLRequest) {}; static func isPremiumSource(_ url:URL)->Bool {false} }
enum UserAgentSettings { static func value(forSource source:String?)->String? {nil} }
enum GitHubAppInfo {static func learn(from app:AppInfoPresentable,download:Download) {}}
enum GitHubSource {
''' + declaration(production("RyukSign/Utilities/GitHub/GitHubSource.swift"), "static func isNightly(") + r'''
 static let nightlyPath = "actions"
}
struct AppOrigin {let source:String; let appID:String?; let name:String?; let version:String?}
struct AppInfoPresentable {
 let version: String
 var name: String? { version }; var uuid: String? { version }; var isSigned: Bool { false }
}
typealias Signed = AppInfoPresentable
typealias UIImage = URL
struct CertificatePair {}
struct Options {
 var escapeScan = true
 enum SigningOption {case `default`, custom}
 let signingOption = SigningOption.custom
 let post_installAppAfterSigned = true
 let post_deleteAppAfterSigned = false
 static let batchBase = Options()
 func resolved(for app:AppInfoPresentable)->Self {self}
}
class OptionsManager {static let shared = OptionsManager(); let options = Options()}
class Storage {
 func committedAuthorityRows() throws -> PremiumAuthority.Rows { .init(transactionID:nil,witnesses:[]) }
 static let shared = Storage()
 func selectedCertificate()->CertificatePair? {nil}
 func deleteApp(for app:AppInfoPresentable) {}
}
class InstallQueue {
 static let shared = InstallQueue()
 var installs:[String] = []
 func enqueue(_ app:Signed) {installs.append(app.version)}
}
struct BackgroundTaskManager {
 let taskName:String, expirationTitle:String, expirationBody:String
 func start() {}; func stop() {}
}
struct SigningLog {
 static let shared = Self()
 func reset() {}; func error(_ msg:String) {}; func success(_ msg:String) {}; func info(_ msg:String) {}
}
struct AppCompatibilityError: Error { let issues:[AppCompatibility.Issue] }
enum AppCompatibility {
 struct Issue { let message:String; func isBlocking(for option: Options.SigningOption)->Bool { false } }
 static func issues(for app:AppInfoPresentable, certificate:CertificatePair?, options:Options) async -> [Issue] { [] }
}
enum SigningFileHandlerError: Error { case appNotFound }
enum LibraryReplacement {
 static func signingIsDurable(_ app:AppInfoPresentable)->Bool { app.version == "held-batch" }
}
@MainActor final class SigningHandler {
 static var priorCopies = Set(["v2","held-sign","live-sign","held-batch"])
 static var signs:[String] = []
 static var releaseCleanup:CheckedContinuation<Void,Never>?
 let app:AppInfoPresentable; var signedApp:Signed?; var appCertificate:CertificatePair?; var appIcon:UIImage?
 init(app:AppInfoPresentable,options:Options,escapeReview:EscapeScanGate.Review) { self.app = app }
 func copy() async throws {}
 func modify() async throws { Self.signs.append(app.version); signedApp = app }
 func clean() async throws {
  if app.version.hasPrefix("held-") { await withCheckedContinuation { Self.releaseCleanup = $0 } }
 }
 func commitDurableOutput(_ app:Signed) { Self.priorCopies.remove(app.version) }
}
struct AppInstaller {
 enum Outcome { case cancelled }
 let app:AppInfoPresentable
 func stop() {}; func start(remaining:Int,completion:(Result<Outcome,Error>)->Void) { fatalError("Cancelled batch installed an app") }
}
enum InstallCleanup { static func stage(_ app:AppInfoPresentable) {} }
enum FR {
''' + signing + r'''
 enum Policy {case userImport}
 static func handlePackageFile(_ url:URL, policy:Policy, download:Download, completion:@escaping (Result<AppInfoPresentable,Error>)->Void) {
  do { download.importedBytes = try Data(contentsOf:url) } catch { completion(.failure(error)); return }
  let app = AppInfoPresentable(version:download.fileName)
  download.importSucceeded = { completion(.success(app)) }
  download.importFailed = { completion(.failure(NSError(domain:"fixture", code:1, userInfo:[NSLocalizedDescriptionKey:"sensitive expected/actual metadata"]))) }
 }
}
''' + auto_sign + batch_sign + r'''
enum Toast {
 enum Duration { case sticky }
 static func success(_ value:String,systemImage:String) {}
 static func error(_ value:String,duration:Duration) {}
}
extension String { static func localized(_ value:String, arguments:CVarArg...)->String {value} }
class UINotificationFeedbackGenerator { enum Kind { case error }; func notificationOccurred(_ kind:Kind) {} }
class ErrorDelegate { func showUIErrorMessage(title:String,message:String) {} }
struct PublicAcquisition: Equatable {}
struct ImportExpectation: Equatable {}
struct HeldApps {
 static let shared = Self()
 func add(_ app:AppInfoPresentable, report:EscapeReport, installs:Bool) { fatalError("Unexpected held app") }
}
struct PublicCatalog {
 static func committed() throws -> Self { Self() }
 func publicPath(_ path:[URL]) -> Bool { path.allSatisfy { $0.scheme == "https" } }
}
''' + phase + r'''
var uptime: TimeInterval = 0
final class Download {
''' + progress.replace("ProcessInfo.processInfo.systemUptime", "uptime") + r'''
 var isPausedByUser = false
 var note:String?, retries=0, bytesWhenLost:Int64=0, repositoryGeneration:UUID?
 let onlyArchiving = false
''' + eligibility + r'''
 var origin: AppOrigin?
 let expectation: ImportExpectation?
 var acquisition:PublicAcquisition?
 var assetTrace:CatalogRedirectTrace?, completedAssetPath:[URL]?
 var premiumAttempt:PremiumAuthority.AttemptKind?
 let id: String; let url: URL; var isActive=false; var isPaused=false; var task:URLSessionDownloadTask?
 var action: AutoSignManager.Action?; var isImporting=false; var isSigning=false; var pendingFileURL:URL?
 var importedBytes:Data?; var importSucceeded:(()->Void)?, importFailed:(()->Void)?
 var fileName:String { url.lastPathComponent }
 var resumeData:Data?
 let resumeID=UUID()
 var freshOnResume=false, resumeClosed=false
 var browserDownloadURL:URL?, nextRequests:RepositoryRequests?, resumedRequests:RepositoryRequests?, resumedReleaseLookup:RepositoryRequests?, preparation:Task<Void,Never>?
 var beforeStaging:(()->Void)?
''' + staging + "\n" + declaration(download_model, "func recordAssetHop(") + r'''
 var byteWrites=0, totalWrites=0, progressWrites=0
 var bytesDownloaded:Int64=0 {didSet {byteWrites+=1}}
 var totalBytes:Int64=0 {didSet {totalWrites+=1}}
 var progress:Double=0 {didSet {progressWrites+=1}}
 var unpackageProgress:Double=0
 func stageFile(at location:URL,suggestedFilename:String?) throws ->URL {
  beforeStaging?()
  return try stageAfterLookup(at:location,suggestedFilename:suggestedFilename)
 }
 init(id:String,url:URL,appName:String?,appDescription:String?,expectation:ImportExpectation? = nil) { self.id=id; self.url=url; self.expectation=expectation }
}
final class DownloadManager:NSObject,URLSessionDownloadDelegate,@unchecked Sendable {
 enum Outcome { case failed, signed, imported }
 func record(_ download:Download, outcome:Outcome, error:Error? = nil, app:AppInfoPresentable? = nil) {}
 func adopt(_ task:URLSessionDownloadTask) -> Download? { nil }
 func finishBackgroundEvents() {}
 func requestNotificationPermissions() {}
 var downloads:[Download]=[]; var liveStarts=0; var isAppInBackground=false; let objectWillChange=Pulse()
 var _foregroundSession:URLSession!; var _backgroundSession:URLSession!
 let completed=DispatchSemaphore(value:0)
 var onCompletion:(()->Void)?
 let lock=NSLock(); var failure:Error?
 var completedDownloadNames:[String]=[]; var errorDelegate:ErrorDelegate?
 var downloadActivity:Any?; var finishedDownloadingIDs=Set<String>(); var allActivityDownloads:[String:Int]=[:]
 var lastUpdateTime=Date(); var updateThrottle:TimeInterval=2
 var activeNetworkDownloads:[Download] {downloads.filter(\.isActive)}
 var processingDownloads:[Download]=[], _pausedSince:Date?, backgroundTaskManager:BackgroundTaskManager?
 func sampleDownloadSpeed() {}; func endProgressTimer() {}; func updateMergedProgressNotification() {}
 func tick() {handleProgressTick()}
 let resumeStore=DownloadResumeStore(caches:URL(fileURLWithPath:CommandLine.arguments[2]),documents:URL(fileURLWithPath:CommandLine.arguments[2]))
''' + declaration(source,"func saveResumeData(") + "\n" + declaration(source,"func closeResumeData(") + r'''
 func releaseKeepAliveIfIdle() {}
 func endLiveActivity() {}
 func forceNextProgressUpdate() {}
 func updateLiveActivity(activeDownloads:[Download]) {}
 func sendCompletionNotification(for download:Download,status:String,alert:DownloadAlert = .finished) {}
 var notifications:[(String,String)] = []
 func sendSystemNotification(title:String,body:String,identifier:String) {notifications.append((title,body))}
 func updateLiveActivityWithPausedState(activeDownloads:[Download]) {}
 func showUIErrorMessage(for download:Download,error:NSError) {}
 func beginImport(for download:Download) {download.isImporting=true}
 func endImport(for download:Download) {download.isImporting=false;download.pendingFileURL=nil}
 func dismissLiveActivityImmediately() {}
 override init() {
  super.init()
  let c=URLSessionConfiguration.ephemeral
  c.timeoutIntervalForRequest=5; c.timeoutIntervalForResource=10
  _foregroundSession=URLSession(configuration:c,delegate:self,delegateQueue:nil)
  _backgroundSession=_foregroundSession
 }
 func startProgressTimer() {}; func ensureKeepAlive() {}; func startLiveActivityIfNeeded() { liveStarts+=1 }
''' + methods + '\n' + callbacks + r'''
 func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
  terminalCompletion(session,task:task,didCompleteWithError:error)
  lock.lock(); failure=error; lock.unlock(); completed.signal()
  onCompletion?()
 }
}
let base=CommandLine.arguments[1]
let records=CommandLine.arguments[2]
let expected=Data("PK".utf8) + Data((2..<65536).map {UInt8($0 % 256)})
var failures=0
func write(_ manager:DownloadManager,_ task:URLSessionDownloadTask,_ bytes:Int64,_ total:Int64 = -1) {
 manager.urlSession(manager._foregroundSession,downloadTask:task,didWriteData:1,totalBytesWritten:bytes,totalBytesExpectedToWrite:total)
}
do {
 let m=DownloadManager(), url=URL(string:base+"/progress")!
 let d=Download(id:"progress",url:url,appName:nil,appDescription:nil)
 let task=m._foregroundSession.downloadTask(with:url)
 m.downloads=[d]; d.isActive=true; d.task=task
 write(m,task,1,100000)
 precondition(d.bytesDownloaded == 1 && d.progress == 0.00001)
 for n in 2...2500 {write(m,task,Int64(n),100000)}
 precondition(d.byteWrites == 3 && d.totalWrites == 1 && d.progressWrites == 3,"bounded one-percent updates")
 uptime=0.09
 write(m,task,2501)
 precondition(d.bytesDownloaded == 2501 && d.totalBytes == 100000)
 write(m,task,2502,200000); write(m,task,2503,0)
 uptime=1; m.tick()
 precondition(d.bytesDownloaded == 2503 && d.progress == 2503.0/200000,"flush stalled tail with last known total")
 write(m,task,2504); m.pauseDownload(d)
 write(m,task,2505); m.tick()
 precondition(d.isPaused && d.bytesDownloaded == 2504 && d.progress == 2504.0/200000)
 m.resumeDownload(d)
 d.preparation?.cancel()
 let replacement=m._foregroundSession.downloadTask(with:url)
 d.task=replacement
 write(m,task,9000)
 precondition(d.bytesDownloaded == 2504 && d.totalBytes == 200000 && d.progress == 2504.0/200000)
 write(m,replacement,2505)
 precondition(d.bytesDownloaded == 2505 && d.progress == 2505.0/200000,"first resumed callback publishes immediately")
 m._foregroundSession.invalidateAndCancel()
}
do {
 let m=DownloadManager(), url=URL(string:base+"/last-chunk")!
 let d=Download(id:"last-chunk",url:url,appName:nil,appDescription:nil)
 let task=m._foregroundSession.downloadTask(with:url)
 m.downloads=[d]; d.isActive=true; d.task=task
 write(m,task,995,1000)
 write(m,task,997)
 d.isActive=false
 m.pauseDownload(d)
 precondition(d.bytesDownloaded == 995 && d.progress == 0.995,"inactive pause must not publish")
 d.isActive=true
 write(m,task,1000)
 precondition(d.progress == 1 && !d.canPause && !d.canCancel,"the last chunk is published at once")
 m.pauseDownload(d)
 precondition(d.isActive && !d.isPaused && d.bytesDownloaded == 1000 && d.progress == 1 && d.phase == .importing)
 let temp=URL(fileURLWithPath:records+"/last-chunk-temp")
 try expected.write(to:temp)
 m.urlSession(m._foregroundSession,downloadTask:task,didFinishDownloadingTo:temp)
 precondition(d.importedBytes == expected,"refused pause must still allow completion")
 m._foregroundSession.invalidateAndCancel()
}
for path in ["fast", "slow"] {
 let manager=DownloadManager()
 let d=manager.startDownload(from:URL(string:base+"/"+path)!)
 // Keep main occupied while a real delegate queue and network can run.
 Thread.sleep(forTimeInterval:0.3)
 let early=FileManager.default.fileExists(atPath:records+"/"+path)
 if early { print("FAIL \(path): server received a request before registration"); failures+=1 }
 let limit=Date().addingTimeInterval(8)
 var done=false
 while Date()<limit {
  RunLoop.main.run(until:Date().addingTimeInterval(0.02))
  if manager.completed.wait(timeout:.now()) == .success {done=true;break}
 }
 manager.lock.lock()
 let ok=done && manager.failure == nil && d.progress==1 && d.importedBytes==expected && d.bytesDownloaded==Int64(expected.count)
 print("\(ok ? "PASS" : "FAIL") \(path): progress=\(d.progress), bytes=\(d.bytesDownloaded)")
 manager.lock.unlock()
 if !ok {failures+=1}
 if !manager.downloads.contains(where:{$0 === d}) {failures+=1}
 manager._foregroundSession.invalidateAndCancel()
}

// A returned task may be canceled or paused before the queued registration runs.
for paused in [false,true] {
 let manager=DownloadManager()
 let d=manager.startDownload(from:URL(string:base+"/"+(paused ? "paused":"cancelled"))!)
 let oldSubmissions=AppDelegate.submissions
 if paused {manager.pauseDownload(d)} else {manager.cancelDownload(d)}
 RunLoop.main.run(until:Date().addingTimeInterval(0.2))
 let listed=manager.downloads.contains{$0 === d}
 let requested=FileManager.default.fileExists(atPath:records+"/"+(paused ? "paused":"cancelled"))
 let ok=listed == paused && !d.isActive && d.isPaused == paused && !requested && (paused || (manager.liveStarts==0 && AppDelegate.submissions==oldSubmissions))
 print("\(ok ? "PASS":"FAIL") pre-registration \(paused ? "pause":"cancel"): retained=\(listed), active=\(d.isActive)")
 if !ok { failures+=1 }
 manager._foregroundSession.invalidateAndCancel()
}
// Release import completions explicitly after the staged bytes have been copied.
// One cancelled job and two versions of one listing share the real completion path.
do {
 let manager=DownloadManager()
 func version(_ name:String, _ id:String)->Download {
  let url=URL(string:base+"/"+name)!
  let d=Download(id:id,url:url,appName:nil,appDescription:nil)
  d.isActive=true
  d.task=manager._foregroundSession.downloadTask(with:url)
  manager.downloads.append(d)
  return d
 }
 let cancelled=version("cancelled-import","cancel")
 let first=version("v1","listing")
 let second=version("v2","listing")
 cancelled.action = .install
 second.action = .install
 let staged=URL(fileURLWithPath:records+"/fast")
 try manager.handlePackageFile(url:staged,dl:cancelled)
 try manager.handlePackageFile(url:staged,dl:second)
 manager.cancelDownload(cancelled)
 cancelled.importSucceeded?()
 second.importSucceeded?()
 let deadline=Date().addingTimeInterval(5)
 while !manager.completedDownloadNames.contains("v2") && Date()<deadline {
  RunLoop.main.run(until:Date().addingTimeInterval(0.02))
 }
 let actionsOK=InstallQueue.shared.installs == ["v2"] && manager.completedDownloadNames == ["v2"]
 let ownersOK=manager.downloads.count == 1 && manager.getDownloadTask(by:first.task!) === first
 print("\(actionsOK ? "PASS":"FAIL") cancelled import did not dispatch install; installs=\(InstallQueue.shared.installs)")
 print("\(ownersOK ? "PASS":"FAIL") finishing the second version retained the first version's task owner")
 if !actionsOK || !ownersOK {failures+=1}

 func waitFor(_ predicate:()->Bool) -> Bool {
  let deadline=Date().addingTimeInterval(4)
  while !predicate() && Date()<deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.01)) }
  return predicate()
 }
 let held=version("held-sign","held"), queued=version("queued-sign","queued"), live=version("live-sign","live")
 for d in [held,queued,live] {
  d.action = .install
  try manager.handlePackageFile(url:staged,dl:d)
  d.importSucceeded?()
 }
 let queuedBehindSigner=waitFor { MainActor.assumeIsolated { SigningHandler.releaseCleanup != nil } && queued.isSigning && live.isSigning }
 manager.cancelDownload(held)
 manager.cancelDownload(queued)
 MainActor.assumeIsolated { SigningHandler.releaseCleanup!.resume(); SigningHandler.releaseCleanup = nil }
 let drained=waitFor {manager.completedDownloadNames.contains("live-sign")}
 let signOK=queuedBehindSigner && drained && MainActor.assumeIsolated {
  SigningHandler.signs == ["v2","held-sign","live-sign"] && SigningHandler.priorCopies == ["held-sign","held-batch"]
 } && InstallQueue.shared.installs == ["v2","live-sign"]
 print("\(signOK ? "PASS":"FAIL") cancellation during cleanup preserved the prior copy and skipped install")
 if !signOK {failures+=1}

 let batch = MainActor.assumeIsolated {
  BatchJobRunner(apps:[AppInfoPresentable(version:"held-batch")],mode:.signAndInstall,options:Options(),certificate:nil)
 }
 Task { @MainActor in await batch.run() }
 precondition(waitFor { MainActor.assumeIsolated { SigningHandler.releaseCleanup != nil } })
 MainActor.assumeIsolated {
  batch.cancel()
  SigningHandler.releaseCleanup!.resume()
  SigningHandler.releaseCleanup = nil
 }
 precondition(waitFor { MainActor.assumeIsolated { batch.isFinished } })
 MainActor.assumeIsolated {
  precondition(batch.items[0].state == .skipped && SigningHandler.priorCopies.contains("held-batch"),
               "Cancelled batch committed the signed result")
 }

 let privateImport=version("private-filename","verification")
 manager.isAppInBackground=true
 try manager.handlePackageFile(url:staged,dl:privateImport)
 privateImport.importFailed?()
 precondition(manager.notifications.contains { !$0.0.isEmpty && !($0.0+$0.1).contains("sensitive") && !($0.0+$0.1).contains("private-filename") },
              "Background import failure exposed metadata or had no notification")
 manager.isAppInBackground=false

 let delayed = version("delayed","retry")
 manager.terminalCompletion(manager._foregroundSession,task:delayed.task!,didCompleteWithError:URLError(.networkConnectionLost))
 precondition(delayed.isPaused && delayed.note != nil)
 let retry = delayed.preparation!
 manager.cancelDownload(delayed)
 var settled = false
 Task { @MainActor in await retry.value; settled = true }
 precondition(waitFor {settled} && !delayed.isActive && delayed.task == nil && !FileManager.default.fileExists(atPath:records+"/delayed"),
              "cancelled download was revived by a lost-connection retry")
 for code in [URLError.cannotFindHost, .badServerResponse] {
  let failed=version("failed","listing")
  if code == .cannotFindHost { failed.retries = 1 }
  manager.terminalCompletion(manager._foregroundSession,task:failed.task!,didCompleteWithError:URLError(code))
  let keptOwner=waitFor {manager.downloads.count == 1} && manager.getDownloadTask(by:first.task!) === first
  print("\(keptOwner ? "PASS":"FAIL") terminal \(code): sibling task remains registered")
  if !keptOwner {failures+=1}
 }

 let racing=version("finished-but-cancelled","racing")
 write(manager,racing.task!,1,100000)
 write(manager,racing.task!,2)
 racing.beforeStaging={manager.cancelDownload(racing)}
 let temp=URL(fileURLWithPath:records+"/delegate-temp")
 try expected.write(to:temp)
 manager.urlSession(manager._foregroundSession,downloadTask:racing.task!,didFinishDownloadingTo:temp)
 precondition(racing.bytesDownloaded == 2 && racing.progress == 0.00002,"flush before staging")
 let cleaned = !FileManager.default.fileExists(atPath:racing.stagingDirectory.path) && racing.importedBytes == nil
 print("\(cleaned ? "PASS":"FAIL") cancel after task lookup leaves no staged payload")
 if !cleaned {failures+=1}
 manager._foregroundSession.invalidateAndCancel()
}
let resumedManager=DownloadManager()
let original=URL(string:base+"/already-denied")!
let resumedDownload=Download(id:"resume",url:original,appName:nil,appDescription:nil)
let priorTask=resumedManager._foregroundSession.downloadTask(with:original)
resumedDownload.task=priorTask; resumedDownload.isActive=true
resumedManager.downloads=[resumedDownload]
write(resumedManager,priorTask,1,100000)
write(resumedManager,priorTask,2)
resumedManager.terminalCompletion(resumedManager._foregroundSession,task:priorTask,didCompleteWithError:URLError(.timedOut))
precondition(resumedDownload.isPaused && resumedDownload.bytesDownloaded == 2 && resumedDownload.progress == 0.00002)
resumedDownload.resumedRequests=try RepositoryRequests(primary:RepositoryAttempt(URL(string:base+"/remaining-primary")!,cacheable:false),
                                                       fallbacks:[RepositoryAttempt(URL(string:base+"/remaining-tail")!,cacheable:false)])
resumedManager.onCompletion={
 DispatchQueue.main.async {
  precondition(resumedDownload.bytesDownloaded == 65536 && resumedDownload.totalBytes == 65536 && resumedDownload.progress == 1)
  let ok = resumedDownload.importedBytes == expected && !FileManager.default.fileExists(atPath:records+"/already-denied")
  print("\(ok ? "PASS":"FAIL") paused transfer resumes the suffix without restarting the original URL")
  resumedManager._foregroundSession.invalidateAndCancel()
  exit(failures==0 && ok ? 0:1)
 }
}
resumedManager.resumeDownload(resumedDownload)
write(resumedManager,priorTask,3)
precondition(resumedDownload.bytesDownloaded == 2 && resumedDownload.totalBytes == 100000 && resumedDownload.progress == 0.00002)
RunLoop.main.run()
'''
server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
try:
    with tempfile.TemporaryDirectory(prefix='ryuksign-download-start-') as directory:
        work = Path(directory)
        network = network_sources() + [production("NimbleKit/Sources/NimbleJSON/NBFetchService.swift"),
             production("RyukSign/Backend/Observable/DownloadFailure.swift", ("NimbleJSON",)),
             production("RyukSign/Backend/GitHub/GitHubClient.swift", ("NimbleJSON",)),
             production("RyukSign/Backend/GitHub/DownloadTransport.swift", ("NimbleJSON",)),
             production("RyukSign/Backend/GitHub/DownloadResumeStore.swift").replace("FileManager.default","Foundation.FileManager.default")]
        (work / 'Check.swift').write_text("\n".join(network + [program]))
        subprocess.run(['swiftc', '-swift-version', '5', str(work / 'Check.swift'), '-o', str(work / 'check')], check=True)
        subprocess.run([str(work / 'check'), f'http://127.0.0.1:{server.server_port}', str(record_directory)], check=True, timeout=25)
finally:
    server.shutdown(); server.server_close(); request_records.cleanup()
