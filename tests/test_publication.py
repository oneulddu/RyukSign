"""Run the Swift publication, delivery, intent and onboarding owners against isolated OS boundaries."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from test_source_updates import ROOT, SUPPORT, STUBS, declaration, production, repository, github_repository_parser, ranking, update_dependencies


def sources(exercises=None):
    observable = "RyukSign/Backend/Observable/"
    storage = "RyukSign/Backend/Storage/"
    checker = production(observable + "AppUpdateChecker.swift")
    model = production("RyukSign/Views/Sources/SourcesViewModel.swift")
    catalog = production(storage + "PublicCatalog.swift", ("AltSourceKit", "CoreData", "UIKit"))
    # The host has neither the app's sandbox nor iOS file protection; redirect only its file boundary.
    catalog = (catalog.replace("URL.applicationSupportDirectory", "Fixture.root")
               .replace("attributes: [.protectionKey: protection]", "attributes: nil")
               .replace("let protection = FileProtectionType.completeUntilFirstUserAuthentication", "")
               .replace("try fm.setAttributes([.protectionKey: protection], ofItemAtPath: directory.path)", "")
               .replace("[.atomic, .completeFileProtectionUntilFirstUserAuthentication]", ".atomic"))
    anchor = 'guard rename(staged.path, url.path) == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }'
    assert catalog.count(anchor) == 1
    catalog = catalog.replace('func replace() throws {', 'try FixtureIO.prepared?(url)\nif FixtureIO.cancelAtReplace { gate?.cancel() }\nfunc replace() throws {').replace(anchor, anchor + '\nFixtureIO.wrote?(url)\nif CommandLine.arguments.last == "widget-cut", url.deletingLastPathComponent().lastPathComponent == "group" { _exit(74) }')
    envelope = production(observable + "UpdatesEnvelope.swift")
    envelope = envelope.replace(declaration(envelope, "static var file:"), 'static var file: URL? { WidgetCenter.groupAvailable ? Fixture.root.appendingPathComponent("group/widget") : nil }')
    delegates = production(observable + "DownloadManager+Delegates.swift")
    nav = production("RyukSign/Views/TabView/RootPresentation.swift")
    onboarding = production("RyukSign/Views/Settings/LocalOnboarding.swift")
    certificate = production("RyukSign/Backend/Server/LocalCertificate.swift")
    launch = production("RyukSign/RyukSignApp.swift")
    controller = production(observable + "PublicationController.swift", ("UIKit", "CoreData", "UserNotifications", "BackgroundTasks", "WidgetKit", "AltSourceKit"))
    controller = controller.replace("let fresh = try? PublicProjection.Library().stamp","await FixtureIO.beforeCommit?.hold()\nlet fresh = try? PublicProjection.Library().stamp")
    consent = production("RyukSign/Views/Settings/PublicationConsent.swift", ("SwiftUI", "UserNotifications"))
    consent = consent.replace("pending.insert(channel)\n\t\t\tTask {", "pending.insert(channel)\n\t\t\tFixtureIO.toggle = Task {")
    widget = production("RyukSignWidgetExtension/UpdatesWidget.swift")
    auth = production("RyukSign/Backend/GitHub/RepositoryAuth.swift")
    parser = github_repository_parser()
    parser = parser.replace(declaration(parser, "enum AuthRedirectPolicy"), production("NimbleKit/Sources/NimbleJSON/AuthRedirectPolicy.swift"))
    parser = parser.replace(declaration(parser, "enum RepositoryError:"), declaration(auth, "enum RepositoryError:"))
    reset = declaration(production("RyukSign/Views/Settings/Reset/ResetView.swift"), "static func resetUserDefaults()").replace("Bundle.main.bundleIdentifier!", "Fixture.defaultsName")
    set_token = "\n".join(declaration(auth, name) for name in
                          ("static func validateToken(", "@MainActor func setToken(", "@MainActor private func write("))
    for call in ["SecItemUpdate", "SecItemAdd", "SecItemDelete"]:
        set_token = set_token.replace(call + "(", "CrashKeychain." + call + "(")
    return "\n".join([
        SUPPORT, repository(), STUBS[:STUBS.index("final class Storage:")].replace("class Context:", "class LibraryContext:"),
        (ROOT / "tests/publication_boundaries.swift").read_text(),
        declaration(model, "enum SourceObservation {"), "extension SourcesViewModel {" + declaration(model, "static func listing(") + "\n" + declaration(model, "@MainActor static func failedObservation(") + "}",
        declaration(production("RyukSign/Backend/GitHub/PremiumOrigin.swift"), "enum CredentialEpoch {"),
        "extension RepositoryProvider {" + set_token + "}",
        production(storage + "AppOrigins.swift").replace("URL.applicationSupportDirectory", "Fixture.root"),
        declaration(production("RyukSign/Utilities/ImportVerification.swift"), "struct ImportExpectation:"),
        "struct Download { let url: URL, origin: AppOrigin?, expectation: ImportExpectation?; let onlyArchiving = false\n" +
        declaration(production(observable + "Download.swift"), "var libraryOrigin:") + "\n}",
        parser, production("RyukSign/Backend/GitHub/SourceURLPolicy.swift"),
        declaration(auth, "struct RepositoryAttempt {"), declaration(auth, "struct RepositoryRequests {"), declaration(auth, "final class CatalogRedirectTrace:"),
        "@MainActor enum ResetView {" + reset + "}",
        declaration(production("RyukSign/Backend/GitHub/PremiumOrigin.swift"), "struct PremiumOrigin:"),
        production(storage + "SourceClassification.swift"), declaration(production(observable + "SkippedUpdatesManager.swift"),"final class SkippedUpdatesManager"),
        declaration(checker, "struct AppUpdate:"), "@MainActor final class AppUpdateChecker { static let shared = AppUpdateChecker(); var pins:[String:AppOrigin]=[:]; var updates:[AppUpdate]=[]; var _githubKeys:[String:String]=[:]",
        declaration(checker, "var updateCount:"),
        "var _task: Task<Void,Never>?, _byLibraryUUID = [String:Int](), _githubByUUID = [String:Int](), libraryKeys = Set<String>(); let _trigger = PassthroughSubject<Void,Never>()",
        declaration(checker,"static func persistedPins("), declaration(checker,"func reloadPreferences("),
        ranking(checker), update_dependencies(), "extension PremiumAuthority { static var hasOrigins:Bool { false } }",
        "extension String { static func localized(_ key: String, arguments: CVarArg...) -> String { key } }",
        catalog, envelope, controller, consent[:consent.index("struct PublicationToggle")],
        production("RyukSign/Utilities/LocalIntent.swift"), "struct CrashReport: Equatable {}", declaration(nav, "@MainActor final class LocalNavigation"),
        delegates[delegates.index("extension DownloadManager: UNUserNotificationCenterDelegate"):],
        declaration(onboarding, "enum OnboardingState:"), declaration(onboarding, "@MainActor final class OnDeviceTrust:"),
        "extension LocalCertificate {\n" + certificate[certificate.index("static let enabledKey"):certificate.index("static var chainURL:")] + "}",
        declaration(nav, "private struct SceneSheetSeat:"), declaration(nav, "struct LocalStoryContent:"),
        "@MainActor class AppDelegate {var preparedInstallation = false\n" + declaration(launch, "func prepareInstallation()") + "\n}",
        declaration(widget, "private struct UpdatesEntry:"), declaration(widget, "private struct UpdatesProvider:"),
        (ROOT / "tests/publication_transaction_checks.swift").read_text(), (ROOT / "tests/publication_checks.swift").read_text() if exercises is None else exercises
    ]).replace("UserDefaults.standard", "Fixture.defaults")


MUTATIONS = [
    ("witness", "let proof = local.proofs[uuid],",
     "let proof = local.proofs[uuid] ?? guessedProof(uuid, eligible),", "legacy copy"),
    ("rank before filter", "let ranked = AppUpdateChecker._compute(.init(sources: sources, library: library,",
     "let ranked = AppUpdateChecker._compute(.init(sources: sources, library: copies.compactMap { AppUpdateChecker.LibraryEntry($0, origins: origins) },", "mixed copies"),
    ("filter update.best", "updates = ranked.updates.compactMap", "updates = AppUpdateChecker.shared.updates.filter { candidate in eligible.keys.contains { $0.identifier == candidate.best.sourceID } }.compactMap", "mixed copies"),
    ("group top name", "name: Self.text(name, bytes: 400)", "name: Self.text(result.name, bytes: 400)", "public candidate display"),
    ("in-app count", "count: projection.updates.count)", "count: AppUpdateChecker.shared.updateCount)", "mixed copies"),
    ("stale fetch", "epoch == generation && !Task.isCancelled", "!Task.isCancelled", "stale generation"),
    ("error redaction", "catch { revokeAll(); return false }",
     "catch { return false }", "classification redaction"),
    ("global seed", "news[source, default:", "news[projection.feeds.keys.sorted { $0.identifier < $1.identifier }.first!, default:", "per-source seed"),
    ("news ID only", "source.row.absoluteString, source.identifier, source.endpoint, news.id", "news.id", "distinct story"),
    ("ledger eviction", "seen = current.count > Self.capacity ? nil : current", "if current.count > Self.capacity { seen = Set(current.sorted().prefix(Self.capacity)); return previous.map { current.subtracting($0) } ?? [] }; seen = current", "oversize replay"),
    ("foreground presentation", "LocalIntent.isScopeAlert(notification.request.identifier) ? [] : [.banner, .sound, .badge]", "[.banner, .sound, .badge]", "foreground alert"),
    ("BG double completion", "defer { task = nil; work = nil }", "defer { work = nil }", "expiration completed twice"),
    ("drop on inspection", "if let request = requests.first { return .destination(request) }",
     "if !requests.isEmpty { return .destination(requests.removeFirst()) }", "destination acknowledgement"),
    ("general URL handler", "if let intent = parse(url) { navigate(intent); return }", "if parse(url) != nil { handleImport(url); return }", "route isolation"),
    ("late freshness", "let state = try OnboardingState.decision", "CertificateAutoImporter.shared.importBundledCertificatesIfNeeded(); let state = try OnboardingState.decision", "pre-import freshness"),
    ("trust on profile tap", "try LocalCertificateProfileServer.open()", "try LocalCertificateProfileServer.open(); trusted = true", "profile is not trust"),
    ("remote image on display", "Text(verbatim: story.title).font", "LazyImage(url: story.article); Text(verbatim: story.title).font", "remote image on news display"),
    ("configured not final", "trace.anonymousPath(endingAt: http.url)", "trace.anonymousPath(endingAt: request.url)", "final response provenance"),
    ("credentialed hop", "!AuthRedirectPolicy.credentialHeaders.union([\"proxy-authorization\"]).contains(where: { request.value(forHTTPHeaderField: $0) != nil })", "true", "credentials on intermediate hop"),
    ("unfiltered witness listing", "publicIcon(app.iconURL) && publicURL(asset)", "publicURL(asset)", "denied listing cannot witness"),
    ("volatile cold revocation", "catch { revokeAll(); return }\n\t\tdo {", "catch { ready = false; return }\n\t\tdo {", "durable startup revocation"),
    ("partial widget", "complete: Set(accepted.keys).union(revoked) == catalog.sources", "complete: revoked.isEmpty", "partial runs preserve widget"),
    ("erase other routes", "guard projection.feeds[old.story.source] != nil else { return old }", "guard projection.feeds[old.story.source] != nil else { return nil }", "unrelated source route"),
    ("cache claim supersedes BG", "guard current(epoch) else", "guard current(epoch), check == revision else", "cache-only check superseded BG"),
    ("blank on launch", "if let file = UpdatesEnvelope.file, library == w.libraryStamp", "if let file = UpdatesEnvelope.file, false", "clean launch keeps widget"),
    ("unbound cold snapshot", "if (try? Self.load(UpdatesEnvelope.Selection.self,at:file)) != selection", "if !FileManager.default.fileExists(atPath:file.path)", "forged selector repaired from bound payload"),
    ("ignore modal conflict", "guard root.presentedViewController == nil else { return nil }", "", "foreign modal"),
    ("claim rejected presentation", "return root.presentedViewController === sheet ? sheet : nil", "return sheet", "rejected modal"),
    ("abandon blocked presentation", "}) else { return }\n\t\t\towned = sheet", "}) else { disarm(); return }\n\t\t\towned = sheet", "release of child modal retries queued destination"),
    ("unset onboarding", "Fixture.defaults.set(OnboardingState.complete.rawValue, forKey: OnboardingState.key)", "", "settings reset leaves navigation ready"),
    ("accept invalid persisted icon", " && ($0.png.map(validIcon) ?? true)", "", "corrupt stored icon"),
    ("erase acquisition on save", "invalidateFetchKey(clearProvenance: !librarySave && channel == nil)", "invalidateFetchKey(clearProvenance: true)", "library save lost acquisition"),
    ("denial keeps route", "do { self.revoke(try PublicCatalog.committed().peers(of:id), at:check) } catch { self.revokeAll() }", "return", "immediate denial revokes source detail"),
    ("credentialed source blocks peer", "complete: Set(accepted.keys).union(revoked) == catalog.sources", "complete: Set(accepted.keys) == catalog.sources", "mixed access publishes verified peer"),
    ("unvalidated asset redirects", "policy.publicPath(path),", "policy.publicPath([asset]),", "denied asset redirect cannot receive witness"),
    ("trust asset challenge", "if method != NSURLAuthenticationMethodServerTrust { lock.withLock { hops = nil } }", "return", "challenged asset cannot receive witness"),
    ("ignore stored asset path", "proof.assetPath.first == proof.asset, catalog.publicPath(proof.assetPath),", "proof.assetPath.first == proof.asset,", "persisted asset chain revalidated"),
    ("no pre-keychain fence", "try CredentialEpoch.advance()", "", "pre-notification crash revoked disk publication"),
    ("cancel clears unrelated detail", "guard current(epoch), authority == denialRevision, ready,", "if Task.isCancelled { revokeAll() }; guard current(epoch), authority == denialRevision, ready,", "expired partial delivery preserves unrelated state"),
    ("opaque catalog query", "&& url.query == nil && url.fragment == nil &&", "&&", "presigned catalog cannot publish"),
    ("lost failed redirect", "failure.observedPath = observedPath", "failure.observedPath = []", "malformed JSON retains denied intermediate hop"),
    ("retire before payload cleanup", "guard clean, committed == ledger, !journalDirty", "guard committed == ledger, !journalDirty", "failed widget unlink retains cleanup marker"),
    ("reuse update identifier", "nil : .init(token:UUID(),keys:delta", 'nil : .init(token:UUID(uuidString:"00000000-0000-0000-0000-000000000001")!,keys:delta', "untracked denial cannot abort public replacement"),
    ("no-op denial fence", "if active { denialRevision += 1 }", "denialRevision += 1", "untracked denial cannot abort public replacement"),
    ("unversioned ledger", "digest(policyVersion, String(epoch)", "digest(String(epoch)", "unversioned publication rejected on upgrade"),
    ("unsafe configured member", "let url = descriptor.endpoint, catalog.publicURL(url)", "descriptor.endpoint != nil", "configured presigned row rejected on cold validation"),
    ("unbound transfer", "path.first == asset, let policy", "!path.isEmpty, let policy", "unrelated transfer withheld"),
    ("one-pass closure", "while let next = queue.popLast()", "if let next = queue.popLast()", "transitive denial via icon and endpoint"),
    ("skip icon alias", "identifier, endpoint?.absoluteString, icon?.absoluteString].compactMap", "identifier, endpoint?.absoluteString].compactMap", "transitive denial via icon and endpoint"),
    ("path grants membership", "sources.contains(source) && path.first.map", "path.first.map", "path cannot admit excluded identity"),
    ("asset checked as prose", "publicIcon(app.iconURL) && publicURL(asset)", "publicIcon(app.iconURL) && !asset.absoluteString.isEmpty", "denied selected version withheld"),
    ("widgetless retains receipt", "if library == nil || ledger.updatesLibraryStamp != library", "if UpdatesEnvelope.file != nil && (library == nil || ledger.updatesLibraryStamp != library)", "widgetless independently validates origin"),
    ("marker resets committed ledger", "if let previous = ledger.catalogStamp, previous != catalog.stamp { ledger.revoke(.all) }", "if let j = journal, j.id == disk.lastAppliedRevocationID { ledger.revoke(.all) }; if let previous = ledger.catalogStamp, previous != catalog.stamp { ledger.revoke(.all) }", "matching journal preserves unrelated committed route"),
    ("postcommit cleanup rolls back", 'catch { Logger.misc.error("Publication reconciliation pending") }', 'catch { ledger = PublicationLedger(); ready = false }', "matching journal preserves unrelated committed route"),
    ("any update renews receipt", "let survives = old.keys.allSatisfy { $0.value.isSubset(of:currentKeys[$0.key] ?? []) }", "let survives = currentKeys.values.contains { !$0.isEmpty }", "observed remaining update cannot renew unrelated receipt"),
    ("expose before commit", "try PublicationFiles.write(bytes, at:selection.payload(at:file))", "try PublicationFiles.write(JSONEncoder().encode(selection),at:file); try PublicationFiles.write(bytes, at:selection.payload(at:file))", "unselected staging leaked to reader"),
]

INTENT_MUTATIONS = [
    ("attachment repo alias","!reserved.contains(owner.lowercased()), isURL","true, isURL","attachment namespace keeps exact denial"),
    ("reserved shorthand","!reserved.contains(String(owner)) else","true else","reserved shorthand not a repository"),
    ("noncanonical repository host","let parts = SourceURLPolicy.denialComponents(url), let host = parts.host else", "let parts = SourceURLPolicy.endpointComponents(url), let host = parts.host else","shared GitHub namespace extraction"),
    ("repair URL prose","tail.hasPrefix(\"//\") ||", "true || tail.hasPrefix(\"//\") ||","prose colon is not a URL scheme"),
    ("allow malformed prose URL","guard let url = SourceURLPolicy.webURL(field)", "guard let url = URL(string:field)", "malformed explicit URL cannot be prose"),
    ("encoded path bypass","decoded.append(octet)","decoded.append(contentsOf:bytes[i...i+2])","denial unreserved path normalization"),
    ("root dot bypass","if host.hasSuffix(\".\") { host.removeLast() }","if false { host.removeLast() }","shared GitHub namespace extraction"),
    ("unchecked authority port","guard validAuthority(url.absoluteURL.absoluteString), var parts","guard var parts","strict explicit port syntax"),
    ("prune staging files","guard UUID(uuidString:uuid)?.uuidString == uuid else { continue }","","prune isolates staged and live replacement"),
    ("erase proof on read error","try store(persisted(uuid), for:destination)","try store(read(uuid), for:destination)","unreadable source cannot erase destination proof"),
    ("prune unreadable as absent","if let proof = try persisted(uuid), !sources.contains(proof.source)", "if (try? persisted(uuid)).map({ !sources.contains($0.source) }) != false", "unreadable live proof must be reported"),
    ("no bootstrap fence","private var ready = false","private var ready = true","unrecovered controller cannot grant witness"),
    ("submit before durable commit","try PublicationFiles.write(JSONEncoder().encode(self), at:Self.file,gate:gate,admitting:admitting)","if gate != nil { return }; try PublicationFiles.write(JSONEncoder().encode(self), at:Self.file,gate:gate,admitting:admitting)","first add already owns disk and live route"),
    ("cancellation not linearized","guard !cancelled else { throw CancellationError() }","","cancel at atomic replacement prevents publication"),
    ("unconditional recovery write","ledger.schema = 2", "try ledger.save(); ledger.schema = 2","unchanged recovery performs zero ledger writes"),
    ("drop unrelated on sanitize failure","} catch {\n\t\t\t_ = reconcile()\n\t\t\treturn false", "} catch {\n\t\t\tledger = PublicationLedger(); _ = reconcile()\n\t\t\treturn false","failed sanitization masks only disallowed route"),
    ("retry accepted","if case let .news(token) = LocalIntent.alert(id) { ack.stories[token]?.phase = .accepted }","if case let .news(token) = LocalIntent.alert(id) { ack.stories[token]?.phase = .pending }","pending retry uses original token at cleared"),
    ("skip center acknowledgement","if !(requests + delivered).contains(where:", "if true || !(requests + delivered).contains(where:","pending retry uses original token at add"),
    ("ring unobserved pending story","intent.phase == .pending && projection.feeds[intent.story.source] != nil","intent.phase == .pending","unobserved source pending story not retried"),
    ("send obsolete silent story","guard let story = current[old.story.key], story.notify,","guard let story = current[old.story.key],","obsolete pending story never submitted silent"),
    ("discard surviving obligation","if old.phase == .pending {","if false {","replacement keeps surviving pending obligation"),
    ("undo committed cancellation","return await drain(pending) && clean && !Task.isCancelled","let sent = await drain(pending); if Task.isCancelled { revokeAll() }; return sent && clean && !Task.isCancelled","cancel after commit preserves only still-owned late success"),
    ("partial skips retention","restrictUpdates(catalog,library:try? PublicProjection.Library().stamp)\n\t\t\tguard flushRestrictions()", "if accepted.count == catalog.sources.count { restrictUpdates(catalog,library:try? PublicProjection.Library().stamp) }\n\t\t\tguard flushRestrictions()", "partial and empty checks validate own stamp"),
    ("prune desired on selector error","} catch { clean = false }\n\t\t\tdo {","} catch { kept = nil; clean = false }\n\t\t\tdo {","bound payload survives partial install failure"),
    ("selector coupled to transaction","if (try? Self.load(UpdatesEnvelope.Selection.self,at:file)) != selection", "if selection.id == ledger.transactionID && (try? Self.load(UpdatesEnvelope.Selection.self,at:file)) != selection","partial repairs selection from binding"),
    ("overwrite journal","var record = journal.flatMap { $0.id != committed.lastAppliedRevocationID ? $0 : nil } ?? RevocationJournal()", "var record = RevocationJournal()", "scoped journal union survives pre-save crash"),
    ("escalate targeted denial","if !s.sources.isEmpty { value.revoke(.sources(s.sources)) }","if !s.sources.isEmpty { value.revoke(.all) }","partial grant cannot revive denied peers"),
    ("replay applied denial","guard value.lastAppliedRevocationID != id else { return }","","applied journal cannot revoke later grant"),
    ("legacy becomes pending","mapValues { .init(story:$0,phase:.accepted) }","mapValues { .init(story:$0,phase:.pending) }","legacy committed route migrates accepted"),
    ("ignore warm restore input","storedIgnored = try? SkippedUpdatesManager.persistedIDs()", "storedIgnored = Optional(SkippedUpdatesManager.shared.bundleIDs)","partial and empty checks validate own stamp changed"),
    ("stale pin read","storedPins = try? AppUpdateChecker.persistedPins()", "storedPins = Optional(AppUpdateChecker.shared.pins)","widgetless independently validates pins"),
]
ROUND_ONE_MUTATIONS = [
    ("skip cleanup on journal error", "remove(Array(previous.owned.subtracting(ledger.owned)))", "if journalDirty { return }; remove(Array(previous.owned.subtracting(ledger.owned)))", "failed journal write immediately removes only revoked detail"),
    ("restamp consumed disk journal", "if let saved, saved.id != committed.lastAppliedRevocationID", "if let saved", "cold denial does not restamp consumed scope"),
    ("reserve repository owners", '"user-attachments orgs organizations settings', '"actions cli desktop user-attachments orgs organizations settings', "real repository owner has one denial alias"),
    ("collapse empty dot segments", "while !input.isEmpty {", 'while !input.isEmpty { if input.hasPrefix("//") { input = input.dropFirst(); continue }', "RFC dot segments respect empty path segments"),
]
INTENT_MUTATIONS.extend(ROUND_ONE_MUTATIONS)
ROUND_TWO_MUTATIONS = [
    ("reuse merged journal ID", "mutating func merge(_ previous: Self) {\n\t\tid = UUID()", "mutating func merge(_ previous: Self) {", "recovered union revokes both routes and preserves unrelated route"),
    ("treat GitHub Apps as repositories", 'watching sponsors apps".split', 'watching sponsors".split', "GitHub App routes are not repositories"),
]
INTENT_MUTATIONS.extend(ROUND_TWO_MUTATIONS)
MUTATIONS.extend(INTENT_MUTATIONS)
MUTATIONS.append(("authorization outlives reset","PublicationConsent.shared.reset()\n\t\tFixture.defaults.removePersistentDomain","Fixture.defaults.removePersistentDomain","reset fences held consent completion"))

def test_publication(mutations=False, round_one=False, round_two=False):
    base = sources()
    cases = [(None, base, None)]
    selected = ROUND_TWO_MUTATIONS if round_two else ROUND_ONE_MUTATIONS if round_one else MUTATIONS if mutations else []
    if selected:
        cases = []
        for name, old, new, failure in selected:
            assert base.count(old) == 1, name
            cases.append((name, base.replace(old, new), failure))
    with tempfile.TemporaryDirectory(prefix="publication-") as root:
        work = Path(root)
        survivors = []
        for name, code, failure in cases:
            case = Path(tempfile.mkdtemp(dir=work))
            swift, binary = work / "Check.swift", work / "check"
            swift.write_text(code)
            subprocess.run(["swiftc", "-parse-as-library", str(swift), "-o", str(binary)], check=True, timeout=90)
            transactions = {"one-pass closure","skip icon alias","path grants membership","widgetless retains receipt",
                            "marker resets committed ledger","postcommit cleanup rolls back","any update renews receipt","expose before commit"}
            transactions.update(case[0] for case in INTENT_MUTATIONS)
            modes = [["transactions"]] if name in transactions else [[]]
            if name is None:
                modes.append(["transactions"])
            for args in modes:
                root = Path(tempfile.mkdtemp(dir=case))
                run = subprocess.run([str(binary), str(root), *args], text=True, capture_output=True,
                                     env={**os.environ, "CFFIXED_USER_HOME": str(root)}, timeout=20)
                if not failure:
                    print(run.stdout, end="")
                    if run.returncode:
                        sys.stderr.write(run.stderr)
                        run.check_returncode()
            if failure:
                if run.returncode == 1 and failure in run.stdout:
                    print("KILLED:", name, flush=True)
                else:
                    survivors.append(name)
                    print("NOT KILLED:", name, run.returncode, run.stdout, run.stderr[:300], flush=True)
        assert not survivors, survivors


if __name__ == "__main__":
    test_publication("--mutations" in sys.argv, "--mutate-escalation2-round1" in sys.argv, "--mutate-escalation2-round2" in sys.argv)
