import CoreData
import Darwin

struct DiskRegistry: PremiumRegistryStorage {
	let url = testRoot.appendingPathComponent("keychain.v2")
	static var cut = ""
	func read() throws -> Data? {
		if Self.cut == "unavailable" { throw CocoaError(.fileReadNoPermission) }
		do { return try Data(contentsOf: url) }
		catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
	}
	func write(_ bytes: Data) throws {
		if Self.cut == "before" { _exit(73) }
		if Self.cut == "keychainFailure" || Self.cut == "unavailable" { throw CocoaError(.fileWriteNoPermission) }
		try bytes.write(to: url, options: .atomic)
		if Self.cut == "prepared" { _exit(73) }
		if Self.cut == "saveFailure" { _ = Imported(context: Storage.shared.context) }
	}
	func delete() throws {
		if Self.cut == "keychainFailure" || Self.cut == "unavailable" { throw CocoaError(.fileWriteNoPermission) }
		do { try FileManager.default.removeItem(at: url) }
		catch let e as CocoaError where e.code == .fileNoSuchFile {}
	}
}

enum AuthorityCheck {
	static let a = URL(string: "https://grant.example/first")!, b = URL(string: "https://replacement.example/second")!
	static let alias = URL(string: "https://grant.example/ordinary")!, publicURL = URL(string: "https://public.example/catalog")!
	static func require(_ ok: Bool, _ message: String) {
		if !ok { print("FAIL: " + message); exit(1) }
	}
	static func grant(_ url: URL, identifier: String? = nil) throws {
		let generation = PremiumAuthority.generation
		let token = try PremiumAuthority.beginActivation([url], generation: generation)
		defer { PremiumAuthority.endActivation(token) }
		try Storage.shared.activateSources([url: ASRepository(name:"Verified",id:identifier ?? url.lastPathComponent)],
			catalogs:[url],generation:generation,operationToken:token)
	}
	static func ordinary(_ url: URL, id: String, icon: URL? = nil) throws {
		var error: Error?
		Storage.shared.addSource(url, identifier:id, iconURL:icon) { error = $0 }
		if let error { throw error }
	}
	static func run(_ args: [String]) throws {
		PremiumAuthority.storage = DiskRegistry()
		PremiumAuthority.installationFile = testRoot.appendingPathComponent("installation/id")
		let scenario = args[1], cut = args[2]
		switch args[0] {
		case "seed":
			try ordinary(alias,id:"ordinary-alias")
			if scenario != "activation" { try grant(a) }
		case "change":
			let storage = Storage.shared
			DiskRegistry.cut = cut
			let observer = NotificationCenter.default.addObserver(forName:.NSManagedObjectContextDidSave,object:storage.context,queue:nil) { _ in
				if cut == "saved" { _exit(73) }
			}
			defer { NotificationCenter.default.removeObserver(observer) }
			do {
				switch scenario {
				case "activation": try grant(a)
				case "replacement": try grant(b)
				case "deletion": try storage.deleteSource(for:storage.getSources().first { $0.sourceURL == a }!)
				case "reset": try storage.resetSources(verifiedOnly:true)
				default: fatalError("unknown scenario")
				}
				require(cut == "complete","missed durable boundary \(cut)")
			} catch {
				guard cut == "keychainFailure" || cut == "saveFailure" else { throw error }
				require(!storage.context.hasChanges,"failed transaction left staged objects")
			}
		case "verify":
			let committed = cut == "saved" || cut == "complete"
			let activeA = scenario == "activation" ? committed : (!committed || scenario == "replacement")
			let activeB = committed && scenario == "replacement"
			let grantA = PremiumAuthority.contains(a), roster = PremiumAuthority.roster
			if scenario == "activation" && !committed {
				require(try Storage.shared.committedAuthorityRows().transactionID == nil,"selector saved ahead of rows")
			}
			require(grantA == activeA && PremiumAuthority.contains(b) == activeB,"incorrect selected authority \(scenario) \(cut)")
			let expectedRoster: [URL] = activeB ? [b] : ((scenario == "activation" && !committed || scenario == "reset" && committed) ? [] : [a])
			require(roster == expectedRoster,"uncommitted or lost roster \(scenario) \(cut)")
			let rows = Storage.shared.getSources()
			require(rows.contains { $0.sourceURL == a } == activeA && rows.contains { $0.sourceURL == b } == activeB,"split selector/row save")
			require(rows.contains { $0.sourceURL == alias && $0.provenance == "ordinary" },"lost ordinary alias")
			let exports = BackupPolicy.exportableSources()
			require(exports.contains { $0.url == alias } == (scenario == "activation" && !committed),"lost durable export classification")
		case "batch":
			let db = Storage.shared, urls = [a,b]
			try ordinary(a,id:"old-a"); try ordinary(b,id:"old-b")
			let generation = PremiumAuthority.generation, token = try PremiumAuthority.beginActivation(urls,generation:generation)
			defer {PremiumAuthority.endActivation(token)}
			do {
				try db.activateSources([a:ASRepository(id:"shared-id"), b:ASRepository(id:"shared-id")],
					catalogs:urls,generation:generation,operationToken:token)
				require(false,"two existing URLs claimed one incoming identifier")
			} catch CocoaError.validationMultipleErrors {}
			let rows = db.getSources()
			require(Set(rows.compactMap(\.identifier)) == ["old-a","old-b"] && rows.allSatisfy {$0.provenance == "ordinary"} &&
				PremiumAuthority.roster.isEmpty && BackupPolicy.exportableSources().count == 2,"failed activation partially published")
		case "query":
			let db = Storage.shared, urls = ["A+B","A%2BB"].map { URL(string:"https://feed.example/repo.json?q=" + $0)! }
			let generation = PremiumAuthority.generation, token = try PremiumAuthority.beginActivation(urls,generation:generation)
			defer {PremiumAuthority.endActivation(token)}
			do {
				try db.activateSources([urls[0]:ASRepository(id:"query"),urls[1]:ASRepository(id:"query")],
					catalogs:urls,generation:generation,operationToken:token)
				require(false,"distinct wire queries shared one catalog identifier")
			} catch CocoaError.validationMultipleErrors {}
			require(db.getSources().isEmpty && PremiumAuthority.roster.isEmpty,"query collision published a partial batch")
			let repeated = URL(string:"HTTPS://FEED.EXAMPLE:443/%2F?a=2&b=1&a=1#display")!
			require(SourceURLPolicy.endpointKey(repeated) == "https://feed.example/%2F?a=2&b=1&a=1","catalog identity rewrote path or parameter order")
		case "markers":
			let db = Storage.shared, marker = PremiumAuthority.installationFile
			DiskRegistry.cut = "unavailable"
			try ordinary(alias,id:"ordinary")
			try db.deleteSource(for:db.getSources().first!)
			require(db.getSources().isEmpty && !FileManager.default.fileExists(atPath:marker.path),"ordinary deletion created an installation marker")
			DiskRegistry.cut = ""
			try grant(a)
			let old = try JSONDecoder().decode(UUID.self,from:Data(contentsOf:marker))
			let corrupt = Data("{".utf8)
			try corrupt.write(to:marker)
			require(!PremiumAuthority.contains(a) && PremiumAuthority.roster.isEmpty,"corrupt marker granted authority")
			require(try Data(contentsOf:marker) == corrupt,"authority read repaired corrupt marker")
			try grant(b)
			let fresh = try JSONDecoder().decode(UUID.self,from:Data(contentsOf:marker))
			require(old != fresh && PremiumAuthority.contains(b) && !PremiumAuthority.contains(a) && PremiumAuthority.roster == [b],
					"recovery did not replace the corrupt binding")
		case "idn":
			let catalog = URL(string:"HTTPS://H%C3%BCst.example/repo.json")!
			let alias = URL(string:"https://xn--hst-hoa.example/other.json")!
			try ordinary(publicURL,id:"unrelated")
			try ordinary(alias,id:"alias")
			try grant(catalog)
			require(PremiumAuthority.contains(catalog) && PremiumAuthority.contains(alias) && PremiumAuthority.roster == [catalog],
					"committed IDN catalog could not be read by both host spellings")
			let denied = try Storage.shared.withClassifiedSources { _, origins in origins }
			require(denied == ["https://xn--hst-hoa.example:443"],"IDN deny-set did not persist its ASCII key")
			require(BackupPolicy.exportableSources().map(\.url) == [publicURL],"IDN classification leaked the alias or blocked unrelated backups")
		case "ipv6":
			let catalog = URL(string:"https://[2001:db8::a]/repo.json")!
			try ordinary(publicURL,id:"unrelated")
			try ordinary(URL(string:"https://[2001:0db8:0:0:0:0:0:000a]/other.json")!,id:"alias")
			try grant(catalog)
			require(PremiumAuthority.contains(catalog) && PremiumAuthority.roster == [catalog],"committed IPv6 authority did not round-trip")
			let denied = try Storage.shared.withClassifiedSources { _, origins in origins }
			require(denied == ["https://[2001:db8::a]:443"],"persisted IPv6 deny-set key was not bracketed")
			require(BackupPolicy.exportableSources().map(\.url) == [publicURL],"expanded IPv6 origin escaped backup classification")
		case "classification":
			let modelURL = URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Feather.momd/Feather 2.mom")
			let coordinator = NSPersistentStoreCoordinator(managedObjectModel:NSManagedObjectModel(contentsOf:modelURL)!)
			let old = try coordinator.addPersistentStore(ofType:NSSQLiteStoreType,configurationName:nil,at:storeURL)
			let ctx = NSManagedObjectContext(concurrencyType:.mainQueueConcurrencyType)
			ctx.persistentStoreCoordinator = coordinator
			let unknown = NSEntityDescription.insertNewObject(forEntityName:"AltSource",into:ctx)
			unknown.setValue("legacy",forKey:"identifier"); unknown.setValue(Date(),forKey:"date"); unknown.setValue(b,forKey:"sourceURL")
			try ctx.save(); try coordinator.remove(old)
			let db = Storage.shared
			require(!PremiumAuthority.contains(b) && BackupPolicy.exportableSources().isEmpty,"migrated source granted or exported")
			try ordinary(a,id:"exact"); try grant(a,identifier:"exact")
			try ordinary(a,id:"exact")
			require(db.getSources().first { $0.sourceURL == a }?.provenance == "verifiedCatalog","restore downgraded verified row")
			try ordinary(publicURL,id:"safe",icon:a)
			try ordinary(URL(string:"https://public.example/id")!,id:a.absoluteString)
			try ordinary(alias,id:"alias")
			do {try grant(b,identifier:"exact"); require(false,"identifier collision granted different URL")} catch {}
			do {try grant(URL(string:"https://grant.example/different")!,identifier:"exact"); require(false,"same-origin identifier collision accepted")} catch {}
			require(!PremiumAuthority.contains(b) && PremiumAuthority.roster == [a],"collision altered selected snapshot")
			require(PremiumAuthority.contains(a),"verified row not active")
			try FileManager.default.removeItem(at:PremiumAuthority.installationFile)
			require(!PremiumAuthority.contains(a) && PremiumAuthority.roster.isEmpty,"warm authority masked marker loss")
			try PremiumAuthority.clear()
			let exports = BackupPolicy.exportableSources()
			require(exports.count == 1 && exports[0].url == publicURL && exports[0].iconURL == nil,"protected manifest field escaped")
			DiskRegistry.cut = "keychainFailure"
			do {try ResetCheck.resetSources();require(false,"markerless reset skipped Keychain preparation")} catch CocoaError.fileWriteNoPermission {}
			require(!db.getSources().isEmpty,"failed bulk preparation deleted rows")
			DiskRegistry.cut = ""
			try ResetCheck.resetSources()
			require(db.getSources().isEmpty,"bulk reset left source rows")
			try ordinary(alias,id:"restored")
			require(!PremiumAuthority.contains(alias) && BackupPolicy.exportableSources().isEmpty,"restore erased deny-set")
			try grant(a)
			try close(db)
			require(!PremiumAuthority.hasOrigins && PremiumAuthority.roster.isEmpty && BackupPolicy.exportableSources().isEmpty,"unavailable store trusted cached authority")
		default: fatalError("unknown mode")
		}
	}
}
