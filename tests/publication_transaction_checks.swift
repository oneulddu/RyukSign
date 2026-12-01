import Foundation

@MainActor private enum TransactionChecks {
	static let fm = FileManager.default
	static let center = UNUserNotificationCenter.current()
	static let marker = RevocationJournal.file
	static var widget: UpdatesEnvelope? { UpdatesEntry(date:Date(),display:.live).snapshot }
	static func repo(_ row: AltSource, _ version: String, _ stories: [String], asset: URL) throws -> ASRepository {
		let app: [String:Any] = ["name":row.identifier ?? "Missing","bundleIdentifier":"copy","iconURL":"https://img.example/icon",
			"versions":[["version":version,"downloadURL":asset.absoluteString],["version":"1","downloadURL":asset.absoluteString]]]
		let news = stories.map { ["identifier":$0,"title":(row.identifier ?? "") + $0,"caption":"caption","notify":true,"url":"https://story.example/article"] as [String:Any] }
		let data = try JSONSerialization.data(withJSONObject:["name":"Catalog","apps":[app],"news":news])
		var result = try JSONDecoder().decode(ASRepository.self,from:data)
		result.apps[0].sourceIdentifier = row.identifier
		return result
	}

	static func aliases() async throws {
		let asset = URL(string:"https://files.example/app")!
		let seed = AltSource("Seed","https://tenant.example/catalog"), b = AltSource("https://cdn.example/Y","https://api.github.com/repos/org/X/releases")
		let c = AltSource("C","https://cdn.example/Y"), d = AltSource("D","https://api.github.com/repos/org/D/releases")
		let original = seed.sourceURL!
		let dID = PublicSourceID(d)!, copy = Imported(UUID().uuidString,"copy","1")
		check(!PublicationController().canWitness(dID),"unrecovered controller cannot grant witness")
		Storage.shared.context.imported = [copy]
		let origin = AppOrigin(source:"D",appID:"copy",name:"D",version:"1")
		AppOrigins.shared.set(origin,for:copy.uuid!)
		PublicAcquisition.record(.init(source:dID,origin:origin,asset:asset,catalogPath:[d.sourceURL!],assetPath:[asset]),for:copy.uuid!)
		for mode in ["signed","empty","duplicate","icon","origin","fragment","empty-query","empty-fragment","credentials","temporary","nonordinary"] {
			seed.identifier = mode == "empty" ? "" : "Seed"
			seed.provenance = mode == "nonordinary" ? "verifiedCatalog" : "ordinary"
			seed.iconURL = URL(string:"https://github.com/org/X/releases" + (mode == "icon" ? "?opaque" : ""))
			seed.sourceURL = URL(string:["signed":"https://tenant.example/catalog?X-Amz-Signature=key","fragment":"https://tenant.example/catalog#secret","empty-query":"https://tenant.example/catalog?","empty-fragment":"https://tenant.example/catalog#","credentials":"https://user@tenant.example/catalog"][mode] ?? original.absoluteString)
			Storage.shared.denied = mode == "origin" ? ["https://tenant.example:443"] : []
			seed.objectID.isTemporaryID = mode == "temporary"
			var rows = [c,b,seed,d]
			if mode == "duplicate" { rows.append(AltSource("Seed","https://duplicate.example/x")) }
			if mode == "signed" || mode == "credentials" { rows.append(AltSource("clean twin",original.absoluteString)) }
			var stamp: String?
			for order in [rows,Array(rows.reversed())] {
				Storage.shared.rows = order
				let policy = try PublicCatalog.committed()
				check(policy.sources == [dID],"transitive denial via icon and endpoint: " + mode)
				check(stamp == nil || stamp == policy.stamp,"classification order changed stamp")
				stamp = policy.stamp
				check(!policy.accepts(path:[b.sourceURL!],from:PublicSourceID(b)!), "path cannot admit excluded identity")
				let retired = AltSource("D",d.sourceURL!.absoluteString)
				check(!policy.accepts(path:[d.sourceURL!],from:PublicSourceID(retired)!), "path cannot admit excluded identity")
				let owner = PublicationController()
				await PublicationController.shared.coldLaunch()
				await owner.coldLaunch()
				owner.invalidate(refresh:false)
				for stories in [[],["new"]] {
					let all = try Dictionary(uniqueKeysWithValues:order.map { ($0,try repo($0,"2",stories,asset:asset)) })
					SourcesViewModel.shared.catalogs = all
					for (row,listing) in all {
						check((PublicCatalog.acquisition(listing.apps[0],url:asset,version:nil) != nil) == (row === d),"closure witness isolation")
					}
					let observations = Dictionary(uniqueKeysWithValues:all.map { ($0.key,SourceObservation.verifiedPublic($0.value,[$0.key.sourceURL!])) })
					_ = await owner.beginCheck().settle(observations)
				}
				await owner.drained()
				check(widget?.rows.map(\.name) == ["D"] && center.delivered.values.filter { LocalIntent.alert($0.identifier) != .updates }.map(\.content.title) == ["Dnew"], "only public peer reaches widget and story")
			}
		}
		Storage.shared.denied = []
		seed.objectID.isTemporaryID = false; seed.provenance = "ordinary"; seed.identifier = "Seed"; seed.sourceURL = original
		Storage.shared.rows = [seed,b,c,d]
		let owner = PublicationController.shared
		let repos = try Dictionary(uniqueKeysWithValues:[seed,b,c,d].map { ($0,try repo($0,"2",["linked"],asset:asset)) })
		let observed = Dictionary(uniqueKeysWithValues:repos.map { ($0.key,SourceObservation.verifiedPublic($0.value,[$0.key.sourceURL!])) })
		SourcesViewModel.shared.catalogs = repos
		_ = await owner.beginCheck().settle(observed)
		let stale = owner.beginCheck(), denial = owner.beginCheck()
		denial.deny(seed)
		_ = await stale.settle(observed)
		_ = await owner.beginCheck().settle(observed.filter { $0.key === c || $0.key === d })
		check(PublicCatalog.acquisition(repos[c]!.apps[0],url:asset,version:nil) == nil &&
			  PublicCatalog.acquisition(repos[d]!.apps[0],url:asset,version:nil) != nil,"partial grant cannot revive denied peers")
		_ = await owner.beginCheck().settle(observed)
		check(PublicCatalog.acquisition(repos[c]!.apps[0],url:asset,version:nil) != nil,"new peer verification restores grant")
		await owner.drained()
	}

	static func urlBoundaries() throws {
		let denied = AltSource("Hidden","https://tenant.example/catalog?opaque")
		denied.iconURL = URL(string:"https://github.com/user-attachments/assets/private-id")
		denied.provenance = "verifiedCatalog"
		let publicRow = AltSource("Public","https://public.example/catalog")
		publicRow.iconURL = URL(string:"https://github.com/USER-ATTACHMENTS/assets/public-id")
		Storage.shared.rows = [denied,publicRow]; Storage.shared.denied = ["https://private.example:443"]
		let policy = try PublicCatalog.committed()
		check(policy.sources == [PublicSourceID(publicRow)!] && policy.publicURL(publicRow.iconURL!) && !policy.publicURL(denied.iconURL!),"attachment namespace keeps exact denial")
		check(SourceClassification.repositoryAlias("USER-ATTACHMENTS/assets") == nil &&
			  SourceClassification.repositoryAlias("https://github.com/topics/swift") == nil,"reserved shorthand not a repository")
		for rep in ["owner/repo","https://github.com/Owner/Repo/releases","https://API.GITHUB.COM./repos/%6Fwner/repo/assets","https://raw.githubusercontent.com/owner/repo/main/x"] {
			check(SourceClassification.repositoryAlias(rep) == "owner/repo","shared GitHub namespace extraction")
		}
		for field in ["https://github.com/apps/octoapp","https://github.com/apps/octoapp/installations/new","apps/octoapp"] {
			check(SourceClassification.repositoryAlias(field) == nil,"GitHub App routes are not repositories")
		}
		for repo in ["actions/checkout","cli/cli","desktop/desktop","mobile/example","packages/example","copilot/example","security/example"] {
			for field in [repo,"https://github.com/" + repo,"https://api.github.com/repos/" + repo,"https://raw.githubusercontent.com/" + repo + "/main/file"] {
				check(SourceClassification.repositoryAlias(field) == repo,"real repository owner has one denial alias")
			}
		}
		check(SourceClassification.repositoryAlias("https://github.com/orgs/actions") == nil,"organization directory is not a repository")
		for (path,expected) in [("/a//../b","/a/b"),("/a/b/../c","/a/c"),("/a/./b","/a/b"),("/a//b","/a//b"),
							   ("/a/b/..","/a/"),("/a/.","/a/"),("/a/%2F/%2e%2e/b","/a/b"),("/../../b","/b")] {
			check(SourceURLPolicy.denialComponents(URL(string:"https://tenant.example" + path)!)?.percentEncodedPath == expected,"RFC dot segments respect empty path segments")
		}
		check(!policy.publicURL(URL(string:"https://tenant.example/files/../%63atalog")!) &&
			  policy.publicURL(URL(string:"https://tenant.example/files%2Fcatalog")!), "denial unreserved path normalization")
		check(!policy.publicURL(URL(string:"https://private.example./other")!), "DNS root dot cannot evade origin denial")
		for authority in ["host.example:99999999999","host.example:","host.example:0","host.example:65536","[::1]:65536"] {
			let text = "https://\(authority)/a"
			check(SourceURLPolicy.webURL(text) == nil && URL(string:text).flatMap(SourceURLPolicy.endpointComponents) == nil,"strict explicit port syntax")
		}
		for authority in ["host.example:443","[::1]:443","[::1]"] { check(SourceURLPolicy.webURL("https://\(authority)/a") != nil,"valid HTTPS authority") }
		let plain = URL(string:"https://private.example/catalog")!, rooted = URL(string:"https://private.example./%63atalog")!
		check(SourceURLPolicy.endpointKey(plain) != SourceURLPolicy.endpointKey(rooted) && PremiumOrigin(plain) != PremiumOrigin(rooted),"denial alias is not grant identity")
		let story = PublicProjection.Story(key:"test",source:PublicSourceID(publicRow)!,title:"Update: v2.0 released",caption:"Note: fixed crash",article:nil,notify:true)
		let publicAsset = URL(string:"https://public.example/file")!
		var listing = try repo(publicRow,"2",[],asset:publicAsset).apps[0]; listing.name = story.title
		check(policy.story(story) == story && policy.listing(listing,asset:publicAsset,version:"2"),"prose colon is not a URL scheme")
		check(!policy.publicText("https://example.com/bad space"), "malformed explicit URL cannot be prose")
		Storage.shared.denied = []
	}

	static func proofIO(_ proof: PublicAcquisition, copy: String) async throws {
		let folder = PublicationFiles.directory.appendingPathComponent("Acquisitions")
		let origin = folder.appendingPathComponent(copy), dest = UUID().uuidString
		PublicAcquisition.copy(from:copy,to:dest)
		let previous = try Data(contentsOf:origin)
		try Data("unreadable".utf8).write(to:origin)
		PublicAcquisition.copy(from:copy,to:dest)
		check(PublicAcquisition.read(dest) == proof,"unreadable source cannot erase destination proof")
		do { try PublicAcquisition.prune { ([copy.lowercased(),dest.lowercased()],[proof.source]) }; check(false,"unreadable live proof must be reported") } catch is DecodingError {}
		check(fm.fileExists(atPath:origin.path),"unreadable live proof preserved")
		try previous.write(to:origin)
		let stage = folder.appendingPathComponent(UUID().uuidString + ".stage")
		try Data("staged".utf8).write(to:stage)
		let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
		FixtureIO.prepared = { file in if file == origin { entered.signal(); release.wait() } }
		let writer = Task.detached { PublicAcquisition.record(proof,for:copy) }
		await Task.detached { entered.wait() }.value
		let started = DispatchSemaphore(value:0)
		let pruning = Task.detached {
			started.signal()
			try PublicAcquisition.prune { ([copy.lowercased()],[proof.source]) }
		}
		await Task.detached { started.wait() }.value
		release.signal(); await writer.value; try await pruning.value
		FixtureIO.prepared = nil
		check(fm.fileExists(atPath:stage.path) && PublicAcquisition.read(copy) == proof,"prune isolates staged and live replacement")
		try fm.removeItem(at:stage)
	}

	struct Cut {
		let files: [URL:Data], pending: [String:Request], delivered: [String:Request]
		@MainActor init() throws {
			let group = UpdatesEnvelope.file!.deletingLastPathComponent()
			let urls = try fm.contentsOfDirectory(at:group,includingPropertiesForKeys:nil) + [PublicationLedger.file,marker]
			files = try Dictionary(uniqueKeysWithValues:urls.filter { fm.fileExists(atPath:$0.path) }.map { ($0,try Data(contentsOf:$0)) })
			pending = center.pending; delivered = center.delivered
		}
		@MainActor func restore() throws {
			let urls = try fm.contentsOfDirectory(at:UpdatesEnvelope.file!.deletingLastPathComponent(),includingPropertiesForKeys:nil) + [PublicationLedger.file,marker]
			for url in urls where files[url] == nil && fm.fileExists(atPath:url.path) { try fm.removeItem(at:url) }
			for (url,data) in files { try data.write(to:url,options:.atomic) }
			center.pending = pending; center.delivered = delivered
		}
	}
	static func run() async throws {
		for channel in PublicationConsent.Channel.allCases { Fixture.defaults.set(true,forKey:channel.rawValue) }
		UIApplication.shared.applicationState = .background
		try await aliases()
		try urlBoundaries()
		let a = AltSource("A","https://a.example/catalog"), b = AltSource("B","https://b.example/catalog")
		Storage.shared.rows = [a,b]
		let asset = URL(string:"https://files.example/app")!, copy = Imported(UUID().uuidString,"copy","1")
		Storage.shared.context.imported = [copy]
		let origin = AppOrigin(source:"A",appID:"copy",name:"A",version:"1")
		AppOrigins.shared.set(origin,for:copy.uuid!)
		let proof = PublicAcquisition(source:PublicSourceID(a)!,origin:origin,asset:asset,catalogPath:[a.sourceURL!],assetPath:[asset])
		PublicAcquisition.record(proof,for:copy.uuid!)
		try await proofIO(proof,copy:copy.uuid!)
		func publish(_ owner:PublicationController,_ av:String,_ bv:String,_ stories:[String], partial:Bool = false) async throws -> Bool {
			var input: [AltSource:SourceObservation] = [b:.verifiedPublic(try repo(b,bv,[],asset:asset),[b.sourceURL!])]
			if !partial { input[a] = .verifiedPublic(try repo(a,av,stories,asset:asset),[a.sourceURL!]) }
			return await owner.beginCheck().settle(input)
		}
		let owner = PublicationController()
		_ = try await publish(owner,"2","1",[])
		_ = try await publish(owner,"3","1",["old"])
		await owner.drained()
		let old = try Cut(), oldIDs = Set(center.delivered.keys)
		func restoreOwner() async throws -> PublicationController {
			try old.restore()
			let restored = PublicationController(); await restored.coldLaunch(); return restored
		}
		let oldVersion = widget?.rows.first?.version
		check(oldIDs.count == 2 && oldVersion == "3","crash fixture committed news and aggregate")
		var cuts = [String:Cut]()
		FixtureIO.wrote = { url in
			let phase = url == PublicationLedger.file ? (cuts["commit"] == nil ? "commit" : "ack") : url == UpdatesEnvelope.file ? "selection" : "stage"
			if cuts[phase] == nil { cuts[phase] = try! Cut() }
			if phase == "stage" || phase == "commit" { check(widget?.rows.first?.version == oldVersion,"unselected staging leaked to reader") }
		}
		center.onInvoke = { req in
			if case .news(let token) = LocalIntent.alert(req.identifier) {
				let disk = try! JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))
				check(disk.stories[token]?.phase == .pending && owner.resolve(token)?.title == req.content.title,"first add already owns disk and live route")
			}
		}
		center.onAdd = { if cuts["add"] == nil { cuts["add"] = try! Cut() } }
		_ = try await publish(owner,"4","1",["new"])
		FixtureIO.wrote = nil; center.onAdd = nil; center.onInvoke = nil
		await owner.drained()
		let newIDs = Set(center.delivered.keys)
		for phase in ["stage","commit","selection","add","ack","dismissed","cleared"] {
			try cuts[phase == "dismissed" ? "add" : phase == "cleared" ? "ack" : phase]!.restore()
			if ["dismissed","cleared"].contains(phase) { center.pending = [:]; center.delivered = [:] }
			let cold = PublicationController(); await cold.coldLaunch()
			let after = phase != "stage"
			check(widget?.rows.first?.version == (after ? "4":"3"),"crash cut chose wrong winner at " + phase)
			if !after { check(Set(center.delivered.keys) == oldIDs,"staging cannot retire old alerts"); continue }
			let before = center.invoked.count
			_ = try await publish(cold,"4","1",["new"]); await cold.drained()
			let calls = center.invoked.dropFirst(before)
			check(calls.count == (["add","ack","cleared"].contains(phase) ? 1 : 2) && calls.allSatisfy { newIDs.contains($0.identifier) } &&
				  Set(center.delivered.keys).count == (phase == "cleared" ? 1 : 2),"pending retry uses original token at " + phase)
		}
		try old.restore()
		var live = PublicationController(); await live.coldLaunch()
		FixtureIO.prepared = { url in if url == PublicationLedger.file { throw CocoaError(.fileWriteNoPermission) } }
		let invocations = center.invoked.count
		let metadata = try await publish(live,"4","1",["new"])
		FixtureIO.prepared = nil; await live.drained()
		check(!metadata && center.invoked.count == invocations && widget?.rows.first?.version == "3" && Set(center.delivered.keys) == oldIDs,"metadata failure cannot submit or install ledger")
		FixtureIO.cancelAtReplace = true
		let cancelled = try await publish(live,"4","1",["new"])
		FixtureIO.cancelAtReplace = false; await live.drained()
		check(!cancelled && center.invoked.count == invocations && widget?.rows.first?.version == "3","cancel at atomic replacement prevents publication")
		let committed = try await publish(live,"4","1",["new"])
		FixtureIO.wrote = nil; await live.drained()
		let winner = Set(center.delivered.keys), count = center.added.count
		check(committed && winner.count == 2 && winner.isDisjoint(with:oldIDs) && widget?.rows.first?.version == "4","commit replaces aggregate and news")
		var writes = 0
		FixtureIO.prepared = { url in if url == PublicationLedger.file { writes += 1; throw CocoaError(.fileWriteNoPermission) } }
		for _ in 0..<2 {
			live = PublicationController(); await live.coldLaunch()
			check(writes == 0 && Set(center.delivered.keys) == winner && widget?.rows.first?.version == "4" && center.added.count == count,"unchanged recovery performs zero ledger writes")
		}
		FixtureIO.prepared = nil
		FixtureIO.wrote = { url in if url == PublicationLedger.file { try! fm.setAttributes([.immutable:true],ofItemAtPath:marker.path) } }
		live.beginCheck().deny(a)
		FixtureIO.wrote = nil; await live.drained()
		for _ in 0..<2 { live = PublicationController(); await live.coldLaunch(); check(widget == nil && center.delivered.isEmpty,"targeted revocation remains committed") }
		try fm.setAttributes([.immutable:false],ofItemAtPath:marker.path)
		await live.coldLaunch()
		try old.restore()
		live = PublicationController(); await live.coldLaunch()
		_ = try await publish(live,"1","5",[],partial:true)
		let oldAlert = oldIDs.first { LocalIntent.alert($0) == .updates }!
		check(center.delivered[oldAlert] != nil,"partial peer cannot revoke aggregate")
		center.failNext = true
		_ = try await publish(live,"1","5",["old"])
		check(center.delivered[oldAlert] == nil && center.pending[oldAlert] == nil,"different update cannot renew old aggregate")
		for empty in [false,true] {
			for fault in ["none","unreadable","changed"] {
				live = try await restoreOwner()
				let file = PublicationFiles.directory.appendingPathComponent("Acquisitions/" + copy.uuid!)
				let bytes = try Data(contentsOf:file)
				if fault == "unreadable" { try Data("?".utf8).write(to:file) }
				if fault == "changed" { Fixture.defaults.set(["muted"],forKey:SkippedUpdatesManager.defaultsKey) }
				let other = try repo(b,"1",["partial"],asset:asset)
				_ = await live.beginCheck().settle(empty ? [:] : [b:.verifiedPublic(other,[b.sourceURL!])])
				await live.drained()
				check((widget?.lastChecked == oldVersionDate(old)) == (fault == "none") && (center.delivered[oldAlert] != nil) == (fault == "none") &&
					  (center.pending[oldAlert] != nil) == (fault == "none") && center.delivered.values.contains { $0.content.title == "Aold" } &&
					  (empty || center.delivered.values.contains { $0.content.title == "Bpartial" }),"partial and empty checks validate own stamp " + fault)
				try bytes.write(to:file); Fixture.defaults.removeObject(forKey:SkippedUpdatesManager.defaultsKey)
			}
		}
		live = try await restoreOwner()
		FixtureIO.prepared = { file in if file == UpdatesEnvelope.file { throw CocoaError(.fileWriteNoPermission) } }
		let installed = try await publish(live,"4","1",["new"])
		check(!installed,"selector write failure reported")
		_ = try await publish(live,"4","1",[],partial:true); await live.drained()
		let waiting = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file)).widgetBinding!.selection
		check(fm.fileExists(atPath:waiting.payload(at:UpdatesEnvelope.file!).path),"bound payload survives partial install failure")
		FixtureIO.prepared = nil
		_ = try await publish(live,"4","1",[],partial:true); await live.drained()
		check(widget?.rows.first?.version == "4","partial repairs selection from binding")
		try Data("forged".utf8).write(to:waiting.payload(at:UpdatesEnvelope.file!))
		await live.coldLaunch(); check(widget == nil,"corrupt desired payload never selected")

		live = try await restoreOwner()
		let beforeSiblings = center.invoked.count
		center.failNext = true
		let failed = try await publish(live,"3","1",["one","two"])
		let siblings = Array(center.invoked.dropFirst(beforeSiblings))
		check(!failed && siblings.count == 2,"two pending stories attempted once")
		let successfulID = siblings[1].identifier, failedID = siblings[0].identifier
		center.pending[successfulID] = nil; center.delivered[successfulID] = nil
		let retryStart = center.invoked.count
		_ = try await publish(live,"3","1",["one","two"])
		check(center.invoked.dropFirst(retryStart).map(\.identifier) == [failedID] && center.delivered[successfulID] == nil,"retry retains failed token not cleared accepted sibling")
		live = try await restoreOwner()
		center.onAdd = { FixtureIO.prepared = { file in if file == PublicationLedger.file { throw CocoaError(.fileWriteNoPermission) } } }
		let ackFailed = try await publish(live,"3","1",["ack"])
		center.onAdd = nil; FixtureIO.prepared = nil
		let acceptedCount = center.invoked.count
		check(!ackFailed,"ack write failure leaves pending")
		_ = try await publish(live,"3","1",["ack"])
		check(center.invoked.count == acceptedCount,"already visible intent acknowledged without add")
		for change in ["absent","silent","changed"] {
			live = try await restoreOwner()
			center.failNext = true
			_ = try await publish(live,"3","1",["obsolete"])
			let last = center.invoked.last!.identifier, n = center.invoked.count
			_ = try await publish(live,"3","1",[],partial:true)
			check(center.invoked.count == n,"unobserved source pending story not retried")
			var changed = try repo(a,"3",change == "absent" ? [] : ["obsolete"],asset:asset)
			if change == "silent" { changed.news?[0].notify = false }
			if change == "changed" { changed.news?[0].title = "Different" }
			_ = await live.beginCheck().settle([a:.verifiedPublic(changed,[a.sourceURL!])])
			check(center.invoked.count == n && !((try! JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))).owned.contains(last)),"obsolete pending story never submitted " + change)
		}
		for revoke in [false,true] {
			live = try await restoreOwner()
			let gate = Gate(); center.addGate = gate
			let start = center.invoked.count
			let sending = Task { try await publish(live,"4","1",["held","second"]) }
			await gate.wait()
			let invoked = center.invoked.last!.identifier
			if revoke { live.beginCheck().deny(a) }
			sending.cancel(); gate.release(); let result = try await sending.value
			center.addGate = nil; await live.drained()
			let state = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))
			check(!result && center.invoked.count == start+1 && (center.delivered[invoked] != nil) == !revoke &&
				  (state.content(invoked)?.phase == .accepted) == !revoke && (widget?.rows.first?.version == "4") == !revoke,"cancel after commit preserves only still-owned late success")
		}
		for change in ["unchanged","origin","proof","ignore","pins","legacy","expired"] {
			try old.restore()
			WidgetCenter.groupAvailable = false
			if change == "origin" { AppOrigins.shared.set(nil,for:copy.uuid!) }
			if change == "proof" { PublicAcquisition.record(nil,for:copy.uuid!) }
			if change == "ignore" { Fixture.defaults.set(["copy"],forKey:SkippedUpdatesManager.defaultsKey) }
			if change == "pins" { Fixture.defaults.set(try JSONEncoder().encode(["copy":origin]),forKey:SourcePreferenceKey.updatePins.rawValue) }
			if change == "legacy" || change == "expired" {
				var l = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))
				if change == "legacy" { l.updatesLibraryStamp = nil } else { l.updateIntent?.checked = Date.distantPast }
				try l.save()
			}
			live = PublicationController(); await live.coldLaunch()
			let token = oldIDs.compactMap { id -> UUID? in if case .news(let n) = LocalIntent.alert(id) {return n}; return nil }.first!
			check((center.pending[oldAlert] != nil) == (change == "unchanged") && (center.delivered[oldAlert] != nil) == (change == "unchanged") &&
				  live.resolve(token) != nil, "widgetless independently validates " + change)
			let before = center.added.count
			_ = try await publish(live,"3","1",["old","unseen"])
			check(center.added.dropFirst(before).map(\.content.title) == ["Aunseen"],"widgetless baseline retained")
			WidgetCenter.groupAvailable = true
			await live.coldLaunch()
			check(widget == nil,"returning group cannot adopt abandoned payload")
			AppOrigins.shared.set(origin,for:copy.uuid!); PublicAcquisition.record(proof,for:copy.uuid!)
			Fixture.defaults.removeObject(forKey:SkippedUpdatesManager.defaultsKey); Fixture.defaults.removeObject(forKey:SourcePreferenceKey.updatePins.rawValue)
		}
		let newsToken = oldIDs.compactMap { id -> UUID? in if case .news(let n) = LocalIntent.alert(id) { return n }; return nil }.first!
		for action in ["cancel","deny","evidence","optout"] {
			try old.restore()
			live = PublicationController(); await live.coldLaunch()
			let gate = Gate(); FixtureIO.beforeCommit = gate
			let precommitCount = center.invoked.count
			let queued = Task { try await publish(live,"4","1",["late"]) }
			await gate.wait()
			switch action {
			case "cancel": queued.cancel()
			case "deny": live.beginCheck().deny(b)
			case "evidence": Fixture.defaults.set(["copy"],forKey:SkippedUpdatesManager.defaultsKey)
			default: Fixture.defaults.set(false,forKey:PublicationConsent.Channel.news.rawValue); live.invalidate(refresh:false,channel:.news)
			}
			gate.release()
			let success = try await queued.value
			FixtureIO.beforeCommit = nil; await live.drained()
			check(action == "evidence" || center.invoked.count == precommitCount,"failed admission makes zero add invocations")
			let kept = oldIDs.filter { action == "evidence" ? $0 != oldAlert : action == "optout" ? $0 == oldAlert : true }
			check((action == "evidence" ? success && center.delivered.values.map(\.content.title) == ["Alate"] : !success && Set(center.delivered.keys) == kept && Set(center.pending.keys) == kept) &&
				  (live.resolve(newsToken) != nil) == (action == "cancel" || action == "deny") && (widget?.rows.first?.version == "3") == (action == "cancel" || action == "optout"),"precommit admission " + action)
			Fixture.defaults.set(true,forKey:PublicationConsent.Channel.news.rawValue); Fixture.defaults.removeObject(forKey:SkippedUpdatesManager.defaultsKey)
		}
		try old.restore()
		live = PublicationController(); await live.coldLaunch()
		let enumerating = Gate(); center.enumerationGate = enumerating
		let inCleanup = Task { await live.coldLaunch() }
		await enumerating.wait()
		let queued = Task { try await publish(live,"4","1",["queued"]) }
		center.enumerationGate = nil; enumerating.release(); await inCleanup.value
		let queuedSuccess = try await queued.value; await live.drained()
		check(queuedSuccess && Set(center.delivered.values.map(\.content.title)) == ["Aqueued","App updates available"],"cleanup cannot remove new committed IDs")
		try old.restore()
		var edited = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))
		let originalStory = edited.stories[newsToken]!.story
		edited.stories[newsToken]?.story.article = URL(string:"https://story.example/item?signature=opaque")
		try edited.save(); await live.coldLaunch()
		check(live.resolve(newsToken)?.title == originalStory.title && live.resolve(newsToken)?.article == nil,"cold sanitizer strips only unsafe article")
		edited.stories[newsToken]?.story = .init(key:originalStory.key,source:originalStory.source,title:"https://story.example/private?secret",caption:"caption",article:nil,notify:true)
		try edited.save(); await live.coldLaunch()
		check(live.resolve(newsToken) == nil && center.delivered.keys == center.delivered.filter { LocalIntent.alert($0.key) != .news(newsToken) }.keys,"cold sanitizer drops unsafe displayed text")
		try await scopedJournal(a,b,asset:asset)
		try await pendingAggregate(a,b,asset:asset)
		print("PASS: closure, transaction cuts, cleanup retirement, receipt specificity and widgetless evidence")
	}
	static func oldVersionDate(_ cut: Cut) -> Date? {
		guard let file = UpdatesEnvelope.file, let bytes = cut.files[file], let selection = try? JSONDecoder().decode(UpdatesEnvelope.Selection.self,from:bytes),
			  let payload = cut.files[selection.payload(at:file)] else { return nil }
		return (try? JSONDecoder().decode(UpdatesEnvelope.self,from:payload))?.lastChecked
	}
	static func scopedJournal(_ a: AltSource,_ b: AltSource,asset: URL) async throws {
		let c = AltSource("C","https://c.example/catalog")
		Storage.shared.rows = [a,b,c]
		let owner = PublicationController(); await owner.coldLaunch()
		func feeds(_ ids: [String]) throws -> [AltSource:SourceObservation] {
			try Dictionary(uniqueKeysWithValues:[a,b,c].map { row in (row,.verifiedPublic(try repo(row,"3",ids,asset:asset),[row.sourceURL!])) })
		}
		_ = await owner.beginCheck().settle(try feeds([]))
		_ = await owner.beginCheck().settle(try feeds(["owned"])); await owner.drained()
		let baseline = try Cut(), disk = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file))
		let tokens = Dictionary(uniqueKeysWithValues:disk.stories.map { ($0.value.story.source.identifier,$0.key) })
		let keep = tokens["B"]!, aToken = tokens["A"]!, cToken = tokens["C"]!
		var edit = disk
		edit.stories[aToken]?.story = .init(key:"unsafe",source:PublicSourceID(a)!,title:"https://host/bad space",caption:"text",article:nil,notify:true)
		try edit.save()
		FixtureIO.prepared = { file in if file == PublicationLedger.file { throw CocoaError(.fileWriteNoPermission) } }
		let sanitized = PublicationController(); await sanitized.coldLaunch()
		check(sanitized.resolve(aToken) == nil && sanitized.resolve(keep) != nil && center.delivered["ryuksign.news."+keep.uuidString] != nil,"failed sanitization masks only disallowed route")
		FixtureIO.prepared = nil; await sanitized.coldLaunch()
		check(try! JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file)).stories[aToken] == nil,"sanitization retries persistence")

		try baseline.restore()
		let journalFailure = PublicationController(); await journalFailure.coldLaunch()
		check(widget != nil && center.delivered["ryuksign.news."+aToken.uuidString] != nil && center.pending["ryuksign.news."+aToken.uuidString] != nil,"revocation fixture has visible detail")
		FixtureIO.prepared = { file in if file == marker { throw CocoaError(.fileWriteNoPermission) } }
		journalFailure.beginCheck().deny(a)
		check(widget == nil && journalFailure.resolve(aToken) == nil && center.delivered["ryuksign.news."+aToken.uuidString] == nil &&
			  center.pending["ryuksign.news."+aToken.uuidString] == nil && journalFailure.resolve(keep) != nil &&
			  center.delivered["ryuksign.news."+keep.uuidString] != nil,"failed journal write immediately removes only revoked detail")
		await journalFailure.drained()
		FixtureIO.prepared = nil
		await journalFailure.coldLaunch()
		let afterRetry = PublicationController(); await afterRetry.coldLaunch()
		check(afterRetry.resolve(aToken) == nil && afterRetry.resolve(keep) != nil,"unwritten journal retried")
		try baseline.restore()
		let selector = UpdatesEnvelope.file!
		try fm.setAttributes([.immutable:true],ofItemAtPath:selector.path)
		FixtureIO.prepared = { file in if file == PublicationLedger.file { throw CocoaError(.fileWriteNoPermission) } }
		owner.beginCheck().deny(a); await owner.drained()
		let first = try Cut()
		check(owner.resolve(aToken) == nil && owner.resolve(keep) != nil && widget == nil,"selector failure cannot widen revocation scope")
		owner.beginCheck().deny(c); await owner.drained()
		let second = try Cut()
		try fm.setAttributes([.immutable:false],ofItemAtPath:selector.path)
		FixtureIO.prepared = nil
		try first.restore()
		let parked = Fixture.root.appendingPathComponent("parked-journal")
		try fm.moveItem(at:marker,to:parked)
		try fm.createDirectory(at:marker,withIntermediateDirectories:false)
		let interrupted = PublicationController()
		interrupted.beginCheck().deny(b); await interrupted.drained()
		check(center.delivered["ryuksign.news."+keep.uuidString] == nil && center.delivered["ryuksign.news."+cToken.uuidString] != nil,"cold denial masks B while A's journal is unreadable")
		try fm.removeItem(at:marker)
		try fm.moveItem(at:parked,to:marker)
		await interrupted.coldLaunch()
		let reopened = PublicationController(); await reopened.coldLaunch()
		for controller in [interrupted,reopened] {
			check(controller.resolve(aToken) == nil && controller.resolve(keep) == nil && controller.resolve(cToken) != nil,"recovered union revokes both routes and preserves unrelated route")
		}
		for (cut, both) in [(first,false),(second,true)] {
			try cut.restore()
			let replay = PublicationController(); await replay.coldLaunch()
			check(replay.resolve(aToken) == nil && (replay.resolve(cToken) == nil) == both && replay.resolve(keep) != nil &&
				  center.delivered["ryuksign.news."+keep.uuidString] != nil && widget == nil,"scoped journal union survives pre-save crash")
			let restart = PublicationController(); await restart.coldLaunch()
			check(restart.resolve(aToken) == nil && restart.resolve(keep) != nil && (restart.resolve(cToken) == nil) == both,"applied scope survives post-save crash")
		}
		try baseline.restore()
		let regrant = PublicationController(); await regrant.coldLaunch()
		FixtureIO.wrote = { file in if file == marker { try! fm.setAttributes([.immutable:true],ofItemAtPath:marker.path) } }
		regrant.beginCheck().deny(a); FixtureIO.wrote = nil; await regrant.drained()
		let heldJournal = PublicationController(); await heldJournal.coldLaunch()
		check(heldJournal.resolve(keep) != nil && heldJournal.resolve(aToken) == nil,"matching journal preserves unrelated committed route")
		_ = await regrant.beginCheck().settle(try feeds([]))
		_ = await regrant.beginCheck().settle(try feeds(["again"]))
		guard let reinstated = try JSONDecoder().decode(PublicationLedger.self,from:Data(contentsOf:PublicationLedger.file)).stories.first(where:{ $0.value.story.source == PublicSourceID(a) })?.key else {
			check(false,"applied journal cannot revoke later grant"); return
		}
		let later = PublicationController(); await later.coldLaunch()
		check(later.resolve(reinstated) != nil,"applied journal cannot revoke later grant")
		try fm.setAttributes([.immutable:false],ofItemAtPath:marker.path)
		let coldDenial = PublicationController()
		coldDenial.beginCheck().deny(c)
		await coldDenial.drained()
		let recovered = PublicationController(); await recovered.coldLaunch()
		check(recovered.resolve(reinstated) != nil && center.delivered["ryuksign.news."+reinstated.uuidString] != nil &&
			  !center.delivered.values.contains { $0.content.title == "Cagain" },"cold denial does not restamp consumed scope")
		try baseline.restore()
		var v1 = try JSONSerialization.jsonObject(with:Data(contentsOf:PublicationLedger.file)) as! [String:Any]
		v1.removeValue(forKey:"schema"); v1.removeValue(forKey:"stories"); v1["receipt"] = v1.removeValue(forKey:"updateIntent")
		v1["routes"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(disk.stories.mapValues(\.story)))
		try JSONSerialization.data(withJSONObject:v1).write(to:PublicationLedger.file,options:.atomic)
		let migrated = PublicationController(); await migrated.coldLaunch()
		let count = center.invoked.count
		center.delivered = [:]; center.pending = [:]
		_ = await migrated.beginCheck().settle(try feeds(["owned"]))
		check(center.invoked.count == count && migrated.resolve(keep) != nil,"legacy committed route migrates accepted")
	}

	static func pendingAggregate(_ a:AltSource,_ b:AltSource,asset:URL) async throws {
		Storage.shared.rows = [a,b]; Storage.shared.context.imported = []
		var copies = [Imported]()
		for (row,id) in [(a,"x"),(b,"y"),(b,"z")] {
			let copy = Imported(UUID().uuidString,id,"1"), origin = AppOrigin(source:row.identifier!,appID:id,name:id,version:"1")
			copies.append(copy); AppOrigins.shared.set(origin,for:copy.uuid!)
			PublicAcquisition.record(.init(source:PublicSourceID(row)!,origin:origin,asset:asset,catalogPath:[row.sourceURL!],assetPath:[asset]),for:copy.uuid!)
		}
		Storage.shared.context.imported = copies
		func inputs(_ x:String,_ y:String,_ z:String) throws -> [AltSource:SourceObservation] {
			try Dictionary(uniqueKeysWithValues:[a,b].map { row in
				var listing = try repo(row,"1",[],asset:asset)
				listing.apps = try (row === a ? [("x",x)] : [("y",y),("z",z)]).map { id,version in
					var app = try repo(row,version,[],asset:asset).apps[0]; app.id = id; app.name = id; return app
				}
				return (row,.verifiedPublic(listing,[row.sourceURL!]))
			})
		}
		for available in [true,false] {
			WidgetCenter.groupAvailable = available
			let owner = PublicationController(); await owner.coldLaunch(); owner.invalidate(refresh:false)
			_ = await owner.beginCheck().settle(try inputs("1","1","1"))
			_ = await owner.beginCheck().settle(try inputs("2","1","1"))
			let first = center.added.last!.identifier
			center.failNext = true
			_ = await owner.beginCheck().settle(try inputs("1","2","1"))
			check(center.delivered[first] == nil && center.pending[first] == nil,"obsolete accepted aggregate withdrawn despite failed replacement")
			owner.invalidate(refresh:false)
			_ = await owner.beginCheck().settle(try inputs("1","2","1"))
			_ = await owner.beginCheck().settle(try inputs("2","2","1"))
			let onlyX = center.added.last!.identifier
			_ = await owner.beginCheck().settle(try inputs("1","2","1"))
			check(center.delivered[onlyX] == nil && center.pending[onlyX] == nil,"observed remaining update cannot renew unrelated receipt")
			owner.invalidate(refresh:false)
			_ = await owner.beginCheck().settle(try inputs("1","1","1")); center.failNext = true
			_ = await owner.beginCheck().settle(try inputs("2","2","1"))
			let previous = center.invoked.last!
			_ = await owner.beginCheck().settle(try inputs("1","2","2"))
			let replacement = center.invoked.last!
			check(previous.identifier != replacement.identifier && previous.content.body == "2 new public app updates" &&
				  replacement.content.body == "2 new public app updates" && center.delivered[replacement.identifier] != nil,"replacement keeps surviving pending obligation")
		}
		WidgetCenter.groupAvailable = true
	}
}
