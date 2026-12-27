@MainActor func guessedProof(_ uuid: String, _ listings: [PublicSourceID: ASRepository]) -> PublicAcquisition? {
	guard let origin = AppOrigins.shared.all[uuid], let source = listings.keys.first(where: { $0.identifier == origin.source }),
		  let asset = listings[source]?.apps.first?.currentDownloadUrl else { return nil }
	return PublicAcquisition(source: source, origin: origin, asset: asset, catalogPath: [URL(string: source.endpoint)!], assetPath:[asset])
}

@main struct PublicationExercises {
	@MainActor static func run() async throws {
		let storage = Storage.shared, center = UNUserNotificationCenter.current(), controller = PublicationController.shared
		let a = AltSource("A", "https://a.example/catalog"), b = AltSource("B", "https://b.example/catalog")
		let secret = AltSource("Private", "https://denied.example/catalog")
		secret.provenance = "verifiedCatalog"; secret.iconURL = URL(string: "https://github.com/org/secret")
		let alias = AltSource("org/secret", "https://alias.example/catalog")
		storage.rows = [a, b, secret, alias]; storage.denied = ["https://denied.example:443"]
		let title = "Public Listing", asset = URL(string: "https://a.example/app.ipa")!
		func repo(_ source: AltSource, _ name: String = "Public Listing", _ version: String = "2", news: [String] = []) throws -> ASRepository {
			let json: [String: Any] = ["name": name,"iconURL":"https://public.example/icon", "apps": [["name": name, "bundleIdentifier": "test.app", "version": version,
				"versions":[["version":version,"downloadURL":asset.absoluteString],["version":"1","downloadURL":asset.absoluteString],["version":"0","downloadURL":"https://denied.example/old"]],
				"downloadURL": asset.absoluteString, "iconURL": "https://example.invalid/" + name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!]],
				"news": news.map { ["identifier": $0, "title": source.identifier! + "-" + $0, "caption": "story", "notify": $0 != "silent",
					"url": "https://article.example/story", "imageURL": "https://images.example/story.png"] as [String: Any] }]
			var result = try JSONDecoder().decode(ASRepository.self, from: JSONSerialization.data(withJSONObject: json))
			result.apps[0].sourceIdentifier = source.identifier
			return result
		}
		let first = try repo(a)
		let privateListing = try repo(secret, "Secret Library", "90")
		let fixtures = [a: first, b: try repo(b, "B app", "1"), secret: privateListing, alias: try repo(alias, "Restricted Alias", "80")]
		SourcesViewModel.shared.catalogs = fixtures
		func verified(_ repos: [AltSource: ASRepository]) -> [AltSource: SourceObservation] {
			Dictionary(uniqueKeysWithValues: repos.map { ($0.key,.verifiedPublic($0.value,[$0.key.sourceURL!])) })
		}
		func settle(_ repos: [AltSource: ASRepository], _ success: Set<AltSource>? = nil) async {
			_ = await controller.beginCheck().settle(verified(repos.filter { success?.contains($0.key) ?? true }))
		}
		func snapshot() -> UpdatesEnvelope? { UpdatesEntry(date:Date(),display:.live).snapshot }
		let pub = Imported(UUID().uuidString, "test.app", "1"), restricted = Signed(UUID().uuidString, "test.app", "95")
		pub.name = "Local Name"; restricted.name = "Secret Library"
		await controller.coldLaunch()
		let expected = ImportExpectation(bundleIdentifier: "test.app", shortVersion: "1")
		let download = Download(url: asset, origin: AppOrigin(source: "A", appID: "test.app", name: title, version: "1"), expectation: expected)
		let origin = download.libraryOrigin!
		AppOrigins.shared.set(origin, for: pub.uuid!)
		AppOrigins.shared.set(.init(source: "Private", appID: "test.app", name: "Secret Library", version: "95"), for: restricted.uuid!)
		guard let proof = PublicCatalog.acquisition(first.apps[0], url: asset, version: "1", expectation: expected)?.completed(with: [asset, asset]) else {
			fatalError("anonymous download did not receive an import witness")
		}
		PublicAcquisition.record(proof, for: pub.uuid!)
		let witnessPath = PublicationFiles.directory.appendingPathComponent("Acquisitions").appendingPathComponent(pub.uuid!)
		let excludedWitness = try witnessPath.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
		check(excludedWitness == true, "witness file excluded from device backup")
		storage.context.imported = [pub]; storage.context.signed = [restricted]
		AppUpdateChecker.shared.pins = ["test.app": .init(source: "Private", appID: "test.app", name: "Secret Library", version: nil)]
		AppUpdateChecker.shared.updates = AppUpdateChecker._compute(.init(sources: fixtures.map { .init(id: $0.key.identifier!, name: "", repository: $0.value) },
			library: [AppUpdateChecker.LibraryEntry(pub, origins: AppOrigins.shared.all)!], ignored: [], pins: AppUpdateChecker.shared.pins)).updates
		AppUpdateChecker.shared._githubKeys = ["private": "org/secret"]
		await settle(fixtures)
		check(snapshot()?.count == 1, "mixed copies use only eligible versions and pins")
		check(snapshot()?.rows.first?.name == title && snapshot()?.rows.first?.version == "2" && snapshot()?.rows.first?.png == nil, "public candidate display")
		let firstCheck = snapshot()?.lastChecked
		await PublicationController().coldLaunch()
		check(firstCheck != nil && snapshot()?.lastChecked == firstCheck, "clean launch keeps widget with notifications off")
		let forged = UpdatesEnvelope(version:1,lastChecked:firstCheck!,rows:[.init(name:"Different origin",version:"9")],count:1)
		try PublicationFiles.write(JSONEncoder().encode(forged), at:UpdatesEnvelope.file!)
		await PublicationController().coldLaunch()
		check(snapshot()?.rows.first?.name == title, "forged selector repaired from bound payload")
		let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
		func icon(_ bytes: [UInt8]) -> URL {
			let image = CGImage(width: bytes.count / 4, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytes.count, space: rgb,
								bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: CGDataProvider(data: Data(bytes) as CFData)!,
								decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
			return URL(string: "data:image/png;base64," + UIImage(cgImage: image).pngData()!.base64EncodedString())!
		}
		var red = first, blue = privateListing
		red.apps[0].iconURL = icon([255,0,0,255]); blue.apps[0].iconURL = icon([0,0,255,255])
		await settle([a: red, b: fixtures[b]!, secret: blue])
		let color = snapshot()?.rows.first?.png.flatMap { NSBitmapImageRep(data: $0)?.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) }
		check(color?.redComponent == 1 && color?.blueComponent == 0, "only public listing supplies the thumbnail")
		check(PublicCatalog.acquisition(fixtures[alias]!.apps[0], url: asset, version: nil) == nil, "restricted GitHub alias")
		let original = pub.uuid!, signedUUID = UUID().uuidString
		PublicAcquisition.copy(from: original, to: signedUUID)
		check(PublicAcquisition.read(signedUUID) == proof, "signing propagates the acquisition witness")
		check(PublicCatalog.acquisition(first.apps[0], url: asset, version: nil)?.source == proof.source, "anonymous acquisition proves its actual row")
		check(PublicCatalog.acquisition(privateListing.apps[0], url: asset, version: nil) == nil, "restricted acquisition")
		let configured = a.sourceURL!, deniedURL = secret.sourceURL!
		let fetch = try RepositoryRequests(primary: RepositoryAttempt(configured))
		let classification = try PublicCatalog.committed()
		check(CatalogRedirectTrace(fetch.primary).anonymousPath(endingAt: nil) == nil &&
			  !classification.verifies(a, repository:first, path:[configured, URL(string:"http://a.example/catalog")!]) &&
			  !classification.verifies(a, repository:first, path:[configured, URL(string:"https://a.example/private?access_token=secret")!]),
			  "missing, cleartext and unsafe final endpoints cannot witness publication")
		NBFetchService.response = HTTPURLResponse(url: deniedURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
		let redirected = try await fetch.fetch(Int.self)
		SourcesViewModel.shared.acquisitionPaths[a] = redirected.anonymousPath
		check(redirected.finalURL == deniedURL && PublicCatalog.acquisition(first.apps[0], url: asset, version: nil) == nil, "final response provenance refuses denied redirected acquisition")
		_ = await controller.beginCheck().settle([a:.verifiedPublic(first,redirected.anonymousPath!)])
		check(snapshot() == nil, "denied redirect revokes previously visible publication")
		var hop = URLRequest(url: configured); hop.setValue("private", forHTTPHeaderField: "X-API-Key")
		NBFetchService.redirected = hop
		NBFetchService.response = HTTPURLResponse(url: configured, statusCode: 200, httpVersion: nil, headerFields: nil)!
		let viaCredentials = try await fetch.fetch(Int.self)
		check(viaCredentials.anonymousPath == nil, "credentials on intermediate hop")
		NBFetchService.redirected = URLRequest(url:URL(string:"http://unsafe.example/catalog")!)
		do {
			_ = try await fetch.fetch(Int.self)
			check(false,"refused redirect must revoke rather than disappear")
		} catch let failure as RepositoryRequests.Failure {
			check(failure.deniesPublication,"refused redirect must revoke rather than disappear")
		}
		NBFetchService.redirected = URLRequest(url: deniedURL)
		do {
			_ = try await fetch.fetch(ASRepository.self)
			check(false, "malformed response unexpectedly decoded")
		} catch let failure as RepositoryRequests.Failure {
			check(failure.observedPath?.contains(deniedURL) == true, "malformed JSON retains denied intermediate hop")
		}
		NBFetchService.redirected = nil
		SourcesViewModel.shared.acquisitionPaths[a] = nil
		await settle(fixtures)
		check(PublicCatalog.acquisition(first.apps[0],url:deniedURL.deletingLastPathComponent().appendingPathComponent("old"),version:"0") == nil,"denied selected version withheld")
		check(proof.completed(with:[URL(string:"https://other.example/file")!]) == nil,"unrelated transfer withheld")
		let transfer = CatalogRedirectTrace(try RepositoryAttempt(asset))
		transfer.recordHop(from: asset, request: URLRequest(url: deniedURL))
		transfer.recordHop(from: deniedURL, request: URLRequest(url: asset))
		let badCopy = UUID().uuidString
		PublicAcquisition.record(proof.completed(with:transfer.anonymousPath(endingAt:asset)),for:badCopy)
		check(PublicAcquisition.read(badCopy) == nil, "denied asset redirect cannot receive witness")
		let cleanTransfer = CatalogRedirectTrace(try RepositoryAttempt(asset))
		check(proof.completed(with:cleanTransfer.anonymousPath(endingAt:asset)) != nil, "anonymous asset completion verified")
		check(proof.completed(with:cleanTransfer.anonymousPath(endingAt:deniedURL)) == nil && proof.completed(with:cleanTransfer.anonymousPath(endingAt:nil)) == nil, "final asset response requires a public URL")
		cleanTransfer.recordChallenge(NSURLAuthenticationMethodHTTPBasic)
		check(proof.completed(with:cleanTransfer.anonymousPath(endingAt:asset)) == nil, "challenged asset cannot receive witness")
		var oldAsset = proof; oldAsset.assetPath = [asset,deniedURL,asset]
		PublicAcquisition.record(oldAsset,for:pub.uuid!); await settle(fixtures)
		check(snapshot()?.count == 0,"persisted asset chain revalidated")
		PublicAcquisition.record(proof,for:pub.uuid!)
		var poisoned = first
		poisoned.apps[0].iconURL = deniedURL
		await settle([a: poisoned, b: try repo(b,"B listing","5")])
		check(snapshot()?.count == 0, "denied listing cannot witness copy when another source offers an update")
		let oversizedURL = URL(string:"data:image/png;base64," + Data(repeating: 0, count: 192*1024).base64EncodedString())!
		poisoned.apps[0].iconURL = oversizedURL
		await settle([a: poisoned, b: fixtures[b]!])
		check(snapshot()?.rows.first?.name == title && snapshot()?.rows.first?.png == nil, "writer omits oversize source icon, retains row")
		PublicAcquisition.record(nil, for: pub.uuid!)
		await settle(fixtures)
		check(snapshot()?.count == 0, "legacy copy without witness must be withheld")
		PublicAcquisition.record(proof, for: pub.uuid!)
		storage.rows[0] = AltSource("A", "https://a.example/catalog")
		controller.invalidate(refresh: false)
		await settle([storage.rows[0]: first, b: fixtures[b]!])
		check(snapshot()?.count == 0, "reused identifier is a different row")
		storage.rows[0] = a
		controller.invalidate(refresh: false)
		PublicAcquisition.record(proof, for: pub.uuid!)
		let originFile = Fixture.root.appendingPathComponent("AppOrigins.json"), savedOrigins = try Data(contentsOf: originFile)
		try Data("corrupt".utf8).write(to: originFile)
		await settle(fixtures)
		check(snapshot() == nil, "unreadable origin withheld despite a positive witness and warm memory")
		try savedOrigins.write(to: originFile)
		await settle(fixtures)
		storage.unreadable = true
		await settle(fixtures); check(snapshot() == nil, "classification redaction")
		storage.unreadable = false
		let stale = controller.beginCheck()
		controller.start()
		NotificationCenter.default.post(name: RepositoryProvider.didChange, object: nil)
		_ = await stale.settle(verified(fixtures))
		check(snapshot() == nil, "stale generation did not recreate widget")

		Fixture.defaults.set(true, forKey: PublicationConsent.Channel.news.rawValue)
		Fixture.defaults.set(true, forKey: PublicationConsent.Channel.updates.rawValue)
		UIApplication.shared.applicationState = .background
		await settle([a: try repo(a, news: ["old"]), b: try repo(b, news: ["old2"])], [a])
		await settle([a: try repo(a, news: ["old"]), b: try repo(b, news: ["initial"])])
		check(center.added.isEmpty, "per-source seed after first success, no partial observation")
		let both = [a: try repo(a, news: ["old", "same", "silent"]), b: try repo(b, news: ["initial", "same"])]
		await settle(both); await settle(both)
		let news = center.added.filter { $0.identifier.hasPrefix("ryuksign.news.") }
		check(Set(news.map(\.content.title)) == ["A-same", "B-same"] && news.count == 2, "independent public source stories")
		let tokens = news.compactMap { request -> UUID? in if case .news(let id) = LocalIntent.alert(request.identifier) { return id }; return nil }
		check(tokens.count == 2 && Set(tokens.compactMap { controller.resolve($0)?.key }).count == 2, "distinct story keys and opaque routes")
		let cold = PublicationController()
		let checked = snapshot()?.lastChecked
		await cold.coldLaunch()
		check(checked != nil && snapshot()?.lastChecked == checked, "clean launch keeps widget with original check date")
		check(cold.resolve(tokens[0]) != nil, "cold route resolves against committed public row")
		let renderer = ImageRenderer(content: LocalStoryContent(story: cold.resolve(tokens[0])!))
		check(renderer.cgImage != nil && LazyImage.requests.isEmpty, "remote image on news display")
		let excludedLedger = try PublicationFiles.directory.appendingPathComponent("ledger.json").resourceValues(forKeys: [.isExcludedFromBackupKey])
		check(excludedLedger.isExcludedFromBackup == true, "ledger and route file excluded from device backup")
		let bToken = tokens.first { controller.resolve($0)?.source == PublicSourceID(b) }!
		let foreground = [a: try repo(a, news: ["foreground"])]
		UIApplication.shared.applicationState = .inactive; await settle(foreground)
		await settle([secret: privateListing], [])
		check(snapshot()?.lastChecked == checked, "partial runs preserve widget and check date")
		check(controller.resolve(bToken) != nil && center.delivered["ryuksign.news."+bToken.uuidString] != nil, "unrelated source route and alert survive partial run")
		let heldBG = controller.beginCheck()
		_ = controller.beginCheck()
		let backgroundPublished = await heldBG.settle(verified(both))
		check(backgroundPublished && snapshot()?.lastChecked != checked, "cache-only check superseded BG")
		UIApplication.shared.applicationState = .background; await settle(foreground)
		check(center.added.filter { $0.identifier.hasPrefix("ryuksign.news.") }.count == 2, "inactive is seen silently")
		let retained = snapshot()?.lastChecked
		let expireGate = Gate(), countBeforeCancel = center.added.count
		FixtureIO.beforeCommit = expireGate
		let partial = Task { await settle([a:try! repo(a,news:["cancel-one","cancel-two"])]) }
		await expireGate.wait()
		let rollbackEnumeration = Gate()
		center.enumerationGate = rollbackEnumeration
		partial.cancel(); expireGate.release(); await partial.value
		FixtureIO.beforeCommit = nil
		let cancelledAlerts = center.added.dropFirst(countBeforeCancel)
		check(snapshot()?.lastChecked == retained && controller.resolve(bToken) != nil &&
			  center.delivered["ryuksign.news."+bToken.uuidString] != nil, "expired partial delivery preserves unrelated state")
		check(cancelledAlerts.isEmpty, "cancelled run cannot submit uncommitted additions")
		center.enumerationGate = nil; rollbackEnumeration.release(); await controller.drained()
		let mixed = controller.beginCheck()
		mixed.deny(b)
		check(controller.resolve(bToken) == nil && snapshot() == nil && center.delivered["ryuksign.news."+bToken.uuidString] == nil &&
			  center.pending["ryuksign.news."+bToken.uuidString] == nil, "immediate denial revokes source detail")
		func updateIDs() -> [String] { center.added.map(\.identifier).filter { LocalIntent.alert($0) == .updates } }
		let updateCount = updateIDs().count
		_ = await mixed.settle([a:.verifiedPublic(try repo(a,title,"2.5",news:["foreground"]),[configured]), b:.deniedOrAuthenticated])
		check(snapshot()?.count == 1 && snapshot()?.rows.first?.version == "2.5" && updateIDs().count == updateCount + 1, "mixed access publishes verified peer")
		let oldUpdate = updateIDs().last!
		func replacement(_ cancel: Bool) async throws -> Bool {
			let observation: [AltSource:SourceObservation] = [a:.verifiedPublic(try repo(a,title,"2.8",news:["foreground"]),[configured]), b:.deniedOrAuthenticated]
			let gate = Gate(), check = controller.beginCheck()
			FixtureIO.beforeCommit = gate
			let replacing = Task { await check.settle(observation) }
			await gate.wait()
			if cancel { replacing.cancel() } else { controller.beginCheck().deny(b) }
			gate.release()
			defer { FixtureIO.beforeCommit = nil }
			return await replacing.value
		}
		let cancelledReplacement = try await replacement(true)
		check(!cancelledReplacement && center.delivered[oldUpdate] != nil && updateIDs().last == oldUpdate, "cancelled replacement preserves committed alert")
		let replaced = try await replacement(false)
		check(replaced && center.delivered[oldUpdate] == nil && center.delivered[updateIDs().last!] != nil &&
			  snapshot()?.rows.first?.version == "2.8", "untracked denial cannot abort public replacement")
		let beforeUpdate = updateIDs().count
		let newVersion = [a: try repo(a, title, "3", news: ["foreground"]), b: fixtures[b]!]
		await settle(newVersion); await settle(newVersion)
		check(updateIDs().count == beforeUpdate + 1, "new version alerts once")
		await settle([b: fixtures[b]!])
		check(center.delivered[updateIDs().last!] != nil && center.pending[updateIDs().last!] != nil, "partial zero does not retract complete update alert")
		let beforeFailure = center.added.count
		center.failNext = true
		let retries = [a: try repo(a, title, "3", news: ["retry-one", "retry-two"])]
		await settle(retries); await settle(retries); await settle(retries)
		check(center.added.count == beforeFailure + 2 && Set(center.added.suffix(2).map(\.content.title)) == ["A-retry-one", "A-retry-two"], "add failure retries only undelivered items")
		var baseline = FeedBaseline()
		let large = (0..<700).map(String.init)
		check(baseline.observe(large).isEmpty && baseline.observe(large).isEmpty, "oversize replay")
		let gate = Gate()
		center.addGate = gate
		let added = Task { await settle([a: try! repo(a, news: ["held"])]) }
		await gate.wait()
		let unrelated = Request(identifier: "merged_download_progress", content: UNMutableNotificationContent(), trigger: nil)
		center.pending[unrelated.identifier] = unrelated; center.delivered[unrelated.identifier] = unrelated
		NotificationCenter.default.post(name: .init("RyukSign.localPublicationReset"), object: nil)
		check(snapshot() == nil && controller.resolve(tokens[0]) == nil, "revoke before async add completes")
		gate.release(); await added.value
		center.addGate = nil
		await settle([:], [])
		check(center.pending.keys.allSatisfy { !LocalIntent.isScopeAlert($0) } && center.delivered.keys.allSatisfy { !LocalIntent.isScopeAlert($0) }, "late add cleanup")
		check(center.pending[unrelated.identifier] != nil && center.delivered[unrelated.identifier] != nil, "download alert independence")
		let manager = DownloadManager()
		for request in [news[0], unrelated] {
			manager.userNotificationCenter(center, willPresent: .init(request: request)) { options in
				check(options.contains(.banner) == (request.identifier == unrelated.identifier), "foreground alert")
			}
		}
		let tap = news[0], nav = LocalNavigation.shared
		var completions = 0
		manager.userNotificationCenter(center, didReceive: .init(notification: .init(request: tap), actionIdentifier: "dismiss")) { completions += 1 }
		check(completions == 1 && nav.requests.isEmpty, "nondefault response acknowledged without navigation")
		let tapped = Task { @MainActor in
			for await requests in nav.$requests.values {
				if let request = requests.first { return request }
			}
			fatalError("intent stream ended")
		}
		manager.userNotificationCenter(center, didReceive: .init(notification: .init(request: tap), actionIdentifier: UNNotificationDefaultActionIdentifier)) { completions += 1 }
		check(completions == 2, "default response completion does not wait for a scene")
		let received = await tapped.value
		check(received.intent == .news(tokens[0]), "notification tap carries only the opaque token")
		nav.acknowledge(received.id)
		let root = UIViewController(), other = UIViewController()
		root.presentedViewController = other
		check(LocalNavigation.present(from: root, make: UIViewController.init) == nil && root.presentedViewController === other, "foreign modal retains presentation seat")
		root.presentedViewController = nil; root.rejects = true
		check(LocalNavigation.present(from: root, make: UIViewController.init) == nil, "rejected modal does not claim the seat")
		root.rejects = false
		check(LocalNavigation.present(from: root, make: UIViewController.init) != nil, "previously blocked presentation retries when free")
		let seat = SceneSheetSeat.Seat(), window = UIWindow(), routed = UIViewController()
		window.rootViewController = root; seat.window = window
		let pending = LocalNavigation.Request(intent:.updates)
		seat.offer = SceneSheetSeat(choice:.destination(pending), make:{ _,_ in routed }, releasePrompt:{ _ in })
		seat.arm()
		var passes = 0
		let unblock = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1) { _,_ in
			MainActor.assumeIsolated {
				passes += 1
				if passes == 1 {
					root.presentedViewController = nil
					CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {}
					CFRunLoopWakeUp(CFRunLoopGetMain())
				} else { CFRunLoopStop(CFRunLoopGetMain()) }
			}
		}
		CFRunLoopAddObserver(CFRunLoopGetMain(), unblock, .commonModes)
		CFRunLoopRunInMode(.defaultMode, 1, false)
		CFRunLoopObserverInvalidate(unblock)
		seat.disarm()
		check(root.presentedViewController === routed, "release of child modal retries queued destination")

		for intent in [LocalIntent.downloads, .updates, .news(tokens[0])] { nav.enqueue(intent) }
		check(nav.next(ready: false, setup: false, update: true) == nil && nav.next(ready: true, setup: true, update: true) == .onboarding, "readiness and setup before navigation")
		for intent in [LocalIntent.downloads, .updates, .news(tokens[0])] {
			guard case .destination(let request) = nav.next(ready: true, setup: false, update: true) else { check(false, "missing destination"); return }
			check(request.intent == intent && nav.requests.first?.id == request.id, "destination acknowledgement")
			nav.acknowledge(request.id)
		}
		check(nav.next(ready: true, setup: false, update: true) == .release, "passive update last")
		let uuid = tokens[0].uuidString
		var navigated: [LocalIntent] = [], imports: [URL] = []
		for path in ["downloads", "updates", "news/" + uuid, "news/invalid?x", "updates:80/install/a", "import-certificate?p12=x"] {
			LocalIntent.open(URL(string: "feather://" + path)!, navigate: { navigated.append($0) }, handleImport: { imports.append($0) })
		}
		check(navigated == [.downloads,.updates,.news(tokens[0]),.sources] && imports.map(\.host) == ["import-certificate"], "route isolation")
		for bad in ["news/invalid", "news/\(uuid)/", "news/\(uuid)?", "news:80/\(uuid)", "user@news/\(uuid)", "updates#", "downloads/", "downloads:1", "updates?x"] {
			check(LocalIntent.parse(URL(string: "feather://" + bad)!) == nil, "malformed opaque route")
		}
		check(LocalIntent.parse(URL(string: "feather://news/" + uuid)!) == .news(tokens[0]) &&
			  LocalIntent.parse(URL(string: "feather://downloads")!) == .downloads && LocalIntent.parse(URL(string: "feather://updates")!) == .updates, "three exact routes")
		check(OnboardingState.decision(existing: nil, hasContent: { false }) == .fresh && OnboardingState.decision(existing: nil, hasContent: { true }) == .complete, "fresh and upgrade")
		check(OnboardingState.decision(existing: "replay", hasContent: { true }) == .replay, "explicit replay")
		do { _ = try OnboardingState.decision(existing: nil) { throw CocoaError(.fileReadUnknown) }; check(false, "failed counts must defer") } catch {}
		let launch = AppDelegate()
		storage.unreadable = true; launch.prepareInstallation()
		check(!storage.populated && Fixture.defaults.object(forKey: OnboardingState.key) == nil, "pre-import freshness on read failure")
		storage.unreadable = false; launch.prepareInstallation()
		check(storage.populated && Fixture.defaults.string(forKey: OnboardingState.key) == "fresh", "pre-import freshness")
		ResetView.resetUserDefaults()
		launch.prepareInstallation()
		check(Fixture.defaults.string(forKey: OnboardingState.key) == "complete", "settings reset leaves navigation ready")
		let ca = OnDeviceTrust()
		ca.check(method: 1, enabled: true); ca.installProfile(method: 1, enabled: true)
		check(!LocalCertificate.prepared && !LocalCertificateProfileServer.opened, "semi local did not prepare CA")
		for existing in [false, true] {
			if existing { Fixture.defaults.set(false, forKey: LocalCertificate.enabledKey) }
			let method = Fixture.defaults.integer(forKey: "Feather.serverMethod")
			LocalCertificate.prepared = false
			LocalCertificateProfileServer.opened = false
			ca.check(method: method, enabled: LocalCertificate.isEnabled)
			ca.installProfile(method: method, enabled: LocalCertificate.isEnabled)
			check(LocalCertificate.prepared && LocalCertificateProfileServer.opened && !ca.trusted, "Fully Local setup without service: profile is not trust")
		}
		LocalCertificate.isTrusted = true; ca.check(method: 0, enabled: true)
		check(ca.trusted, "return from Settings rechecks actual trust")
		let file = UpdatesEnvelope.file!, now = Date()
		for bad in [UpdatesEnvelope(version: 4, lastChecked: now, rows: [], count: 0),
					UpdatesEnvelope(version: 1, lastChecked: now.addingTimeInterval(-86400), rows: [], count: 0)] {
			try PublicationFiles.write(JSONEncoder().encode(bad), at: file)
			check(UpdatesEnvelope.validated(try! Data(contentsOf:file), now: now) == nil, "unknown or expired envelope")
		}
		try PublicationFiles.write(Data(repeating: 0, count: 192*1024 + 1), at: file)
		check(UpdatesEnvelope.validated(try! Data(contentsOf:file), now: now) == nil, "oversize envelope")
		let bigIcon = UpdatesEnvelope(version: 1, lastChecked: now, rows: [.init(name: "App", version: "2", png: Data(repeating: 0, count: 16385))], count: 1)
		try PublicationFiles.write(JSONEncoder().encode(bigIcon), at: file)
		check(UpdatesEnvelope.validated(try! Data(contentsOf:file), now: now) == nil, "corrupt stored icon exceeds byte budget")
		let wide = icon(Array(repeating: UInt8(255), count: 65 * 4))
		let widePNG = Data(base64Encoded: String(wide.absoluteString.dropFirst("data:image/png;base64,".count)))!
		let truncated = Data(base64Encoded: String(red.apps[0].iconURL!.absoluteString.dropFirst("data:image/png;base64,".count)))!.dropLast(15)
		for png in [Data("not a PNG".utf8), widePNG, Data(truncated)] {
			let bad = UpdatesEnvelope(version: 1, lastChecked: now, rows: [.init(name:"App",version:"2",png:png)], count:1)
			try PublicationFiles.write(JSONEncoder().encode(bad), at:file)
			check(UpdatesEnvelope.validated(try! Data(contentsOf:file), now:now) == nil, "corrupt stored icon is unavailable")
		}
		try PublicationFiles.write(JSONEncoder().encode(UpdatesEnvelope(version:1,lastChecked:now,rows:[.init(name:"App",version:"2")],count:1)), at:file)
		check(snapshot() == nil,"old unselected snapshot unavailable")
		let data = try Data(contentsOf:file), selection = UpdatesEnvelope.Selection(version:1,id:UUID(),digest:Data(SHA256.hash(data:data)))
		try PublicationFiles.write(data,at:selection.payload(at:file))
		try PublicationFiles.write(JSONEncoder().encode(selection),at:file)
		let provider = UpdatesProvider(), context = ContextPreview(isPreview: false)
		var timeline: Timeline<UpdatesEntry>!
		provider.getTimeline(in: context) { timeline = $0 }
		check(timeline.entries.count == 2 && timeline.entries[0].snapshot?.count == 1 && timeline.entries[1].snapshot == nil &&
			  timeline.entries[1].date == now.addingTimeInterval(86400), "only neutral content at expiry")
		try FileManager.default.removeItem(at: file)
		check(timeline.entries[0].snapshot == nil && provider.placeholder(in: context).snapshot != nil, "removed group snapshot cannot render stale detail")
		let permissions = PublicationConsent.shared, permissionGate = Gate()
		center.status = .notDetermined; center.permissionGate = permissionGate
		permissions.set(true, for: .updates)
		await permissionGate.wait()
		let join = Task { await permissions.authorize() }
		permissions.set(false, for: .updates)
		permissionGate.release(); _ = await join.value
		check(center.prompts == 1 && !PublicationConsent.Channel.updates.enabled, "coalesced permission cannot undo opt-out")
		for reedit in [false,true] {
			let oldGate = Gate(); center.status = .notDetermined; center.permissionGate = oldGate
			permissions.set(true,for:.updates)
			let old = FixtureIO.toggle!
			await oldGate.wait()
			ResetView.resetUserDefaults()
			let newGate = Gate()
			if reedit {
				center.permissionGate = newGate
				permissions.set(true,for:.updates)
				await newGate.wait()
			}
			oldGate.release(); await old.value
			check(!PublicationConsent.Channel.updates.enabled && permissions.pending.contains(.updates) == reedit,"reset fences held consent completion")
			if reedit { newGate.release(); await FixtureIO.toggle?.value; check(PublicationConsent.Channel.updates.enabled,"new consent edit survives old completion") }
		}
		center.status = .denied; await permissions.reconcile()
		check(!PublicationConsent.Channel.news.enabled, "denied OS permission clears consent")
		center.status = .authorized
		let task = BGAppRefreshTask(), bg = RefreshCompletion(task), started = Gate(), ended = Gate()
		bg.start { await started.hold(); Task { await ended.hold() }; return true }
		await started.wait(); bg.expire(); started.release(); await ended.wait(); ended.release()
		check(task.outcomes == [false], "expiration completed twice")
		Fixture.defaults.set(true, forKey: PublicationConsent.Channel.news.rawValue)
		await settle([a: try repo(a), b: try repo(b)])
		await settle([a: try repo(a,news:["cold-proof"]), b: try repo(b)])
		let redactionToken = LocalIntent.canonicalUUID(String(center.added.last!.identifier.dropFirst("ryuksign.news.".count)))!
		let marker = RevocationJournal.file
		let immutablePayload = try JSONDecoder().decode(UpdatesEnvelope.Selection.self,from:Data(contentsOf:file)).payload(at:file)
		try FileManager.default.setAttributes([.immutable:true], ofItemAtPath:immutablePayload.path)
		controller.beginCheck().deny(a)
		await controller.drained()
		check(FileManager.default.fileExists(atPath:marker.path) && snapshot() == nil &&
			  controller.resolve(redactionToken) == nil, "failed widget unlink retains cleanup marker")
		try FileManager.default.setAttributes([.immutable:false], ofItemAtPath:immutablePayload.path)
		await settle([a:try repo(a), b:try repo(b)])
		_ = await controller.beginCheck().settle([:])
		check(!FileManager.default.fileExists(atPath:marker.path), "successful cleanup retired checkpoint")
		let countBeforePrivate = center.added.count
		let presigned = URL(string: configured.absoluteString + "?X-Amz-Signature=fixture")!
		_ = await controller.beginCheck().settle([a:.verifiedPublic(try repo(a,news:["presigned"]),[configured,presigned])])
		check(snapshot() == nil && center.added.count == countBeforePrivate, "presigned catalog cannot publish detail or news")
		await settle([a:try repo(a), b:try repo(b)])
		for (name,status,headers,hop) in [("limited",403,["Retry-After":"60"],nil as URL?),
										 ("removed",404,[:],nil), ("malformed",200,[:],deniedURL)] {
			await settle([a:try repo(a,news:[name]), b:try repo(b)])
			let alert = center.added.last!.identifier
			guard case let .news(token) = LocalIntent.alert(alert), controller.resolve(token) != nil,
				  let before = snapshot()?.lastChecked else { check(false,"missing denial fixture"); return }
			NBFetchService.redirected = hop.map { URLRequest(url:$0) }
			NBFetchService.response = HTTPURLResponse(url:configured,statusCode:status,httpVersion:nil,headerFields:headers)!
			do {
				_ = try await fetch.fetch(ASRepository.self)
				check(false,"invalid catalog succeeded")
			} catch let failure as RepositoryRequests.Failure {
				var observations: [AltSource:SourceObservation] = [:]
				observations[a] = try SourcesViewModel.failedObservation(failure,configured:configured)
				_ = await controller.beginCheck().settle(observations)
			}
			let retained = name == "limited"
			check((snapshot()?.lastChecked == before) == retained && (center.delivered[alert] != nil) == retained &&
				  (controller.resolve(token) != nil) == retained, "\(name) catalog failure reconciles committed detail")
			await settle([a:try repo(a), b:try repo(b)])
		}
		NBFetchService.redirected = nil
		await settle([a:try repo(a,news:["cold-restart"]), b:try repo(b)])
		let lastToken = LocalIntent.canonicalUUID(String(center.added.last!.identifier.dropFirst("ryuksign.news.".count)))!
		check(controller.resolve(lastToken) != nil, "cold failure fixture issued a token")
		storage.unreadable = true
		await PublicationController().coldLaunch()
		let directory = PublicationFiles.directory
		storage.unreadable = false
		let recovered = PublicationController()
		check((try? JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:directory.appendingPathComponent("ledger.json"))))?.stories.isEmpty == true && snapshot() == nil, "durable startup revocation")
		await recovered.coldLaunch()
		check(recovered.resolve(lastToken) == nil, "revoked disk token cannot resurrect")
		for operation in ["update","delete"] {
			controller.invalidate(refresh:false)
			await settle([a:try repo(a), b:try repo(b)])
			await settle([a:try repo(a,news:["crash-proof"]), b:try repo(b)])
			let id = LocalIntent.canonicalUUID(String(center.added.last!.identifier.dropFirst("ryuksign.news.".count)))!
			check(snapshot() != nil && controller.resolve(id) != nil, "credential crash fixture has live detail")
			let child = Process()
			child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]); child.arguments = [Fixture.root.path, operation]
			try child.run(); child.waitUntilExit()
			let cut = try String(contentsOf:Fixture.root.appendingPathComponent("keychain-cut"), encoding:.utf8)
			check(child.terminationStatus == 73 && cut == operation,"cut at Keychain mutation")
			let restart = PublicationController(); await restart.coldLaunch()
			check(snapshot() == nil && restart.resolve(id) == nil, "pre-notification crash revoked disk publication")
		}
		SourcesViewModel.shared.catalogs = fixtures
		NotificationCenter.default.post(name:.NSManagedObjectContextDidSave, object:storage.context, userInfo:[NSInsertedObjectsKey:Set<NSManagedObject>([pub])])
		check(PublicCatalog.acquisition(first.apps[0], url:asset, version:nil) != nil, "library save lost acquisition")
		controller.invalidate(refresh:false)
		await settle([a:first,b:fixtures[b]!])
		await settle([a:try repo(a,news:["upgrade"]),b:fixtures[b]!])
		let upgradeToken = LocalIntent.canonicalUUID(String(center.added.last!.identifier.dropFirst("ryuksign.news.".count)))!
		let ledgerFile = PublicationLedger.file
		let saved = try JSONDecoder().decode(PublicationLedger.self, from:Data(contentsOf:ledgerFile))
		let savedWidget = try Data(contentsOf:file)
		var legacy = saved
		let oldRows = storage.rows.map { row in
			PublicProjection.digest(row.objectID.uriRepresentation().absoluteString, row.identifier ?? "", row.sourceURL?.absoluteString ?? "",
									row.provenance ?? "", row.iconURL?.absoluteString ?? "")
		}
		let descriptors = storage.rows.map { row in
			PublicProjection.digest([row.objectID.uriRepresentation().absoluteString,row.identifier,row.sourceURL?.absoluteString,row.iconURL?.absoluteString,row.provenance].map { $0.map { "+" + $0 } ?? "-" })
		}
		let payload = saved.widgetBinding!.selection.payload(at:file), savedPayload = try Data(contentsOf:payload)
		for rows in [oldRows,descriptors] {
			legacy.catalogStamp = try PublicProjection.digest(String(CredentialEpoch.read()), PublicProjection.digest(rows.sorted()), PublicProjection.digest(storage.denied.sorted()))
			try legacy.save(); try savedWidget.write(to:file); try savedPayload.write(to:payload)
			let upgrade = PublicationController(); await upgrade.coldLaunch()
			check(snapshot() == nil && upgrade.resolve(upgradeToken) == nil, "unversioned publication rejected on upgrade")
		}
		a.sourceURL = presigned
		var presignedLedger = saved
		let sourceID = PublicSourceID(a)!, story = saved.stories[upgradeToken]!.story
		presignedLedger.catalogStamp = try PublicCatalog.committed().stamp
		presignedLedger.publishedSources = [sourceID]
		presignedLedger.stories[upgradeToken] = .init(story:.init(key:story.key,source:sourceID,title:story.title,caption:story.caption,article:story.article,notify:true),phase:.accepted)
		try presignedLedger.save()
		try savedWidget.write(to:file)
		let signedURLLaunch = PublicationController()
		await signedURLLaunch.coldLaunch()
		check(snapshot() == nil && signedURLLaunch.resolve(upgradeToken) == nil, "configured presigned row rejected on cold validation")
		_ = await signedURLLaunch.beginCheck().settle([:])
		a.sourceURL = configured
		PublicAcquisition.record(proof, for:pub.uuid!)
		let onlyA: [AltSource:SourceObservation] = [a:.verifiedPublic(first,[configured]), b:.deniedOrAuthenticated]
		let bothRows = verified([a:first,b:try repo(b,"New B","99")])
		_ = await controller.beginCheck().settle(onlyA)
		let beforeFailureDate = snapshot()?.lastChecked
		try FileManager.default.setAttributes([.immutable:true], ofItemAtPath:ledgerFile.path)
		let committed = await controller.beginCheck().settle(bothRows)
		try FileManager.default.setAttributes([.immutable:false], ofItemAtPath:ledgerFile.path)
		check(!committed && snapshot()?.lastChecked == beforeFailureDate && snapshot()?.rows.first?.name != "New B","failed ledger commit cannot expose staged widget")
		await settle([a:first,b:fixtures[b]!])
		await settle([a:try repo(a,news:["interrupted"]),b:fixtures[b]!])
		let interruptedToken = LocalIntent.canonicalUUID(String(center.added.last!.identifier.dropFirst("ryuksign.news.".count)))!
		let interrupted = Process()
		let childRoot = Fixture.root.appendingPathComponent("widget-cut")
		try FileManager.default.createDirectory(at:childRoot,withIntermediateDirectories:false)
		interrupted.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]); interrupted.arguments = [childRoot.path,"widget-cut"]
		try interrupted.run(); interrupted.waitUntilExit()
		check(interrupted.terminationStatus == 74 && UpdatesEnvelope.selected(at:childRoot.appendingPathComponent("group/widget"),now:Date()) == nil, "staged widget invisible before ledger commit")
		let relaunched = PublicationController()
		await relaunched.coldLaunch()
		check(snapshot()?.count == 1 && relaunched.resolve(interruptedToken) != nil, "interrupted publication retains previous commit")
		_ = await relaunched.beginCheck().settle([:])
		WidgetCenter.groupAvailable = false
		var widgetless = PublicationController()
		await widgetless.coldLaunch()
		_ = await widgetless.beginCheck().settle(verified([a:first,b:fixtures[b]!]))
		for (seen,unseen) in [("seed","widgetless-one"),("widgetless-one","widgetless-two")] {
			let before = center.added.count
			widgetless = PublicationController()
			await widgetless.coldLaunch()
			_ = await widgetless.beginCheck().settle(verified([a:try repo(a,news:seen == "seed" ? [unseen] : [seen,unseen]),b:fixtures[b]!]))
			check(snapshot() == nil && center.added.count == before + 1 && center.added.last?.content.title == "A-" + unseen,
				  "widgetless launches preserve notification history")
		}
		print("PASS: projection, generation, per-source delivery, cold navigation, expiry, consent and BG completion")
	}
	@MainActor static func main() async throws {
		if CommandLine.arguments.count == 3 {
			if CommandLine.arguments[2] == "transactions" { try await TransactionChecks.run(); return }
			if CommandLine.arguments[2] == "widget-cut" {
				let row = AltSource("Writer","https://writer.example/catalog")
				Storage.shared.rows = [row]
				let repo = try JSONDecoder().decode(ASRepository.self,from:Data(#"{"name":"Writer","apps":[{"name":"Example","bundleIdentifier":"writer.test","iconURL":"https://writer.example/icon"}]}"#.utf8))
				_ = await PublicationController.shared.beginCheck().settle([row:.verifiedPublic(repo,[row.sourceURL!])])
				return
			}
			try await RepositoryProvider.github.setToken(CommandLine.arguments[2] == "update" ? "fixture" : nil)
		} else { try await run() }
	}
}
