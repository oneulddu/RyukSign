import Foundation

extension Storage {
	private var selectorFile: URL {
		URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixture-selector.json")
	}
	func committedAuthorityRows() throws -> PremiumAuthority.Rows {
		do { return try JSONDecoder().decode(PremiumAuthority.Rows.self, from: Data(contentsOf: selectorFile)) }
		catch let error as CocoaError where error.code == .fileReadNoSuchFile { return .init(transactionID: nil, witnesses: []) }
	}
	func saveFixture(_ change: PremiumAuthority.Change, witnesses: Set<String>, saving: () throws -> Void = {}) throws {
		let next = PremiumAuthority.Rows(transactionID: UUID(), witnesses: witnesses)
		try PremiumAuthority.commit(change, before: committedAuthorityRows(), transactionID: next.transactionID!, witnesses: witnesses) {
			try saving()
			try JSONEncoder().encode(next).write(to: selectorFile, options: .atomic)
		}
	}
	func grantFixture(_ urls: [URL]) throws {
		let generation = PremiumAuthority.generation
		let token = try PremiumAuthority.beginActivation(urls, generation: generation)
		defer { PremiumAuthority.endActivation(token) }
		try saveFixture(.activate(urls, generation: generation, operationToken: token),
						witnesses: committedAuthorityRows().witnesses.union(urls.compactMap { PremiumOrigin($0)?.key }))
	}
	func revokeFixture(_ url: URL) throws {
		try saveFixture(.remove, witnesses: committedAuthorityRows().witnesses.subtracting([PremiumOrigin(url)!.key]))
	}
}
