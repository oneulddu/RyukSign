"""Exercise the production catalog boundaries with host Swift and no network."""
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HARNESS = r'''
import Foundation

typealias Service = AppStoreCatalogService
let defaults = UserDefaults.standard
let before = defaults.persistentDomain(forName: ProcessInfo.processInfo.processName) as NSDictionary?
let query = "C++ & 50% / # 한글"
let url = try CatalogEndpoint.search(query).url(country: "JP", limit: 100)
let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
let items = Dictionary(uniqueKeysWithValues: parts.queryItems!.map { ($0.name, $0.value!) })
precondition(parts.scheme == "https" && parts.host == "itunes.apple.com" && parts.path == "/search")
precondition(items == ["term": query, "country": "jp", "limit": "25", "entity": "software"])
precondition(!url.absoluteString.contains("+"))
let lookup = try CatalogEndpoint.lookup("test.id").url(country: "../us", limit: 0)
precondition(lookup.absoluteString == "https://itunes.apple.com/lookup?bundleId=test.id&country=kr&entity=software&limit=1")
for region: String? in [nil, "", "K", "123", "ßa", "KR"] { precondition(Service.storefront(region) == "kr") }
for link in [url, lookup, URL(string: "https://itunes.apple.com:443/search")!] {
    precondition(CatalogResource.catalog.allows(link))
}
for bad in ["http://itunes.apple.com/search", "https://itunes.apple.com.evil/search",
            "https://user@itunes.apple.com/search", "https://:pass@itunes.apple.com/lookup",
            "https://itunes.apple.com:444/lookup", "https://itunes.apple.com/search/other",
            "https://itunes.apple.com/%73earch"] {
    precondition(!CatalogResource.catalog.allows(URL(string: bad)!))
}
for i in 1...5 { precondition(CatalogResource.artwork.allows(URL(string: "https://is\(i)-ssl.mzstatic.com/icon")!)) }
for bad in ["https://is6-ssl.mzstatic.com/i", "http://is1-ssl.mzstatic.com/i",
            "https://is1-ssl.mzstatic.com.evil/i", "https://evil@is1-ssl.mzstatic.com/i",
            "https://is2-ssl.mzstatic.com:81/i", "https://itunes.apple.com/icon"] {
    precondition(!CatalogResource.artwork.allows(URL(string: bad)!))
}
let rows = try JSONDecoder().decode([CatalogApp].self, from: Data(#"""
[{"bundleId":"wrong","trackId":123},{"bundleId":"test.id","trackId":42,"trackViewUrl":"https://evil.example/a"},
 {"bundleId":"invalid","trackId":0}]
"""#.utf8))
precondition(AppStoreHelper.lookupLink(rows, bundleId: "test.id", country: "US")?.absoluteString == "https://apps.apple.com/us/app/id42")
for missing in ["Test.ID", "other", "invalid"] { precondition(AppStoreHelper.lookupLink(rows, bundleId: missing, country: "us") == nil) }
precondition(AppStoreHelper.link(trackId: -1, country: "kr") == nil)
precondition(Service.matches("new", identifier: "new", originalIdentifier: "old"))
precondition(Service.matches("old", identifier: "new", originalIdentifier: "old"))
precondition(!Service.matches("OLD", identifier: "new", originalIdentifier: "old"))
var generation = CatalogGeneration()
let first = generation.advance()
let second = generation.advance()
precondition(!generation.accepts(first) && generation.accepts(second))

let session = URLSession(configuration: .ephemeral)
let task = session.dataTask(with: url)
func response(_ code: Int, _ url: URL) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
}
let denied = CatalogTransfer(resource: .catalog) { result in
    guard case .failure(let error) = result, error as? CatalogFailure == .status(429) else { fatalError("status lost") }
}
denied.urlSession(session, task: task, willPerformHTTPRedirection: response(302, url),
                  newRequest: URLRequest(url: lookup)) { precondition($0 == nil) }
denied.urlSession(session, dataTask: task, didReceive: response(429, url)) { precondition($0 == .cancel) }
denied.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
for (resource, cap, address) in [(CatalogResource.catalog, 2097152, url),
                                 (.artwork, 1048576, URL(string: "https://is1-ssl.mzstatic.com/i")!)] {
    for overflow in [false, true] {
        let transfer = CatalogTransfer(resource: resource) { result in
            if overflow {
                guard case .failure(let error) = result, error as? CatalogFailure == .oversized else { fatalError("overflow accepted") }
            } else {
                guard case .success(let data) = result, data.count == cap else { fatalError("at-limit data refused") }
            }
        }
        let receipt = session.dataTask(with: address)
        transfer.urlSession(session, dataTask: receipt, didReceive: response(200, address)) { precondition($0 == .allow) }
        transfer.urlSession(session, dataTask: receipt, didReceive: Data(count: cap - 8))
        transfer.urlSession(session, dataTask: receipt, didReceive: Data(count: overflow ? 9 : 8))
        transfer.urlSession(session, task: receipt, didCompleteWithError: nil)
    }
}
session.invalidateAndCancel()
precondition(before == defaults.persistentDomain(forName: ProcessInfo.processInfo.processName) as NSDictionary?)
'''


class AppStoreCatalogTests(unittest.TestCase):
    def test_catalog_contract(self):
        with tempfile.TemporaryDirectory() as folder:
            main = Path(folder) / "main.swift"
            main.write_text(HARNESS)
            program = Path(folder) / "catalog-contract"
            subprocess.run([
                "swiftc", "-target", f"{platform.machine()}-apple-macos13",
                ROOT / "RyukSign/Backend/AppStore/AppStoreCatalogService.swift",
                ROOT / "RyukSign/Utilities/AppStoreHelper.swift", main, "-o", program,
            ], check=True)
            subprocess.run([program], check=True)


if __name__ == "__main__":
    unittest.main()
