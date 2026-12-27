"""Verify shipped Core Data model migrations, UUID cert selection persistence,
reorder/add/delete/reopen invariants, self-update override, and Signed.certificate relationships."""
from pathlib import Path
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]
model_path = root / "RyukSign/Backend/Storage/Feather.xcdatamodeld"
current_model = plistlib.loads((model_path / ".xccurrentversion").read_bytes())["_XCCurrentVersionName"]
assert current_model == "Feather 3.xcdatamodel", f"unexpected current model: {current_model}"
contents_file = next((model_path / current_model).glob("[Cc]ontents"))
model = ET.parse(contents_file).getroot()
types = {"String": "String?", "Date": "Date?", "URI": "URL?", "Boolean": "Bool", "Integer 32": "Int32"}
classes = []
for entity in model.findall("entity"):
    name = entity.attrib["name"]
    properties = [f"@NSManaged var {a.attrib['name']}: {types[a.attrib['attributeType']]}" for a in entity.findall("attribute")]
    for relationship in entity.findall("relationship"):
        typ = "NSSet?" if relationship.get("toMany") == "YES" else relationship.get("destinationEntity") + "?"
        properties.append(f"@NSManaged var {relationship.get('name')}: {typ}")
    classes.append(f'''@objc({name}) class {name}: NSManagedObject {{
    {chr(10).join(properties)}
    @nonobjc class func fetchRequest() -> NSFetchRequest<{name}> {{ NSFetchRequest(entityName: "{name}") }}
}}''')


def source(name):
    return (root / "RyukSign/Backend/Storage" / name).read_text().replace("import UIKit.UIImpactFeedbackGenerator", "")


storage = source("Storage.swift").replace("NSPersistentContainer(name: _name)", "makeContainer()").replace("UserDefaults.standard", "testDefaults")
certificate = source("Storage+Certificate.swift").replace("import Zsign\n", "").replace("UserDefaults.standard", "testDefaults")
rev_start = certificate.index("\n\tfunc revokagedCertificate")
all_start = certificate.index("\n\tfunc getAllCertificates")
certificate = certificate[:rev_start] + certificate[all_start:]

program = r'''
import Foundation
import CoreData
import Combine
import OSLog
enum CertificateReminders { static func reschedule() {} }

extension Logger { static let misc = Logger(subsystem: "CertMigrationTest", category: "test") }
struct UIImpactFeedbackGenerator {
    enum Style { case light }
    init(style: Style) {}
    func impactOccurred() {}
}

let testRoot = URL(fileURLWithPath: CommandLine.arguments[1])
let defaultsName = "RyukSignCertMigration-" + UUID().uuidString
let testDefaults = UserDefaults(suiteName: defaultsName)!
let v1Model = NSManagedObjectModel(contentsOf: testRoot.appendingPathComponent("Feather.mom"))!
let currentModel = NSManagedObjectModel(contentsOf: testRoot.appendingPathComponent("Feather.momd"))!
let storeURL = testRoot.appendingPathComponent("library.sqlite")

func makeContainer() -> NSPersistentContainer {
    let container = NSPersistentContainer(name: "Feather", managedObjectModel: currentModel)
    let desc = NSPersistentStoreDescription(url: storeURL)
    desc.shouldMigrateStoreAutomatically = true
    desc.shouldInferMappingModelAutomatically = true
    container.persistentStoreDescriptions = [desc]
    return container
}

extension FileManager {
    var certificates: URL { testRoot.appendingPathComponent("Certificates") }
    func certificates(_ id: String) -> URL { certificates.appendingPathComponent(id) }
}
''' + "\n".join(classes) + storage + certificate + r'''
extension Storage {
    func revokagedCertificate(for cert: CertificatePair) {}
    func getUuidDirectory(for cert: CertificatePair) -> URL? {
        cert.uuid.map { FileManager.default.certificates($0) }
    }
}

func seedLegacyV1Store() throws {
    precondition(v1Model.entitiesByName["CertificatePair"]!.attributesByName["sortIndex"] == nil,
                 "Shipped V1 certificates predate sortIndex")
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: v1Model)
    try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
    let ctx = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    ctx.persistentStoreCoordinator = coordinator

    func insertCert(uuid: String, name: String, ts: TimeInterval) -> NSManagedObject {
        let obj = NSEntityDescription.insertNewObject(forEntityName: "CertificatePair", into: ctx)
        obj.setValue(uuid, forKey: "uuid")
        obj.setValue(name, forKey: "nickname")
        obj.setValue(Date(timeIntervalSince1970: ts), forKey: "date")
        obj.setValue(Date(timeIntervalSince1970: ts + 86400 * 365), forKey: "expiration")
        obj.setValue(false, forKey: "ppQCheck")
        return obj
    }

    // Legacy date-desc order: cert-newest (0), cert-middle (1), cert-oldest (2)
    let oldest = insertCert(uuid: "cert-oldest", name: "Oldest", ts: 1000)
    let middle = insertCert(uuid: "cert-middle", name: "Middle", ts: 2000)
    let newest = insertCert(uuid: "cert-newest", name: "Newest", ts: 3000)
    _ = newest

    let signed = NSEntityDescription.insertNewObject(forEntityName: "Signed", into: ctx)
    signed.setValue("app-1", forKey: "uuid")
    signed.setValue("TestApp", forKey: "name")
    signed.setValue("com.example.test", forKey: "identifier")
    signed.setValue("com.example.test", forKey: "originalIdentifier")
    signed.setValue("1.0", forKey: "version")
    signed.setValue(Date(timeIntervalSince1970: 2500), forKey: "date")
    signed.setValue(middle, forKey: "certificate")

    let signed2 = NSEntityDescription.insertNewObject(forEntityName: "Signed", into: ctx)
    signed2.setValue("app-2", forKey: "uuid")
    signed2.setValue("OldApp", forKey: "name")
    signed2.setValue("com.example.old", forKey: "identifier")
    signed2.setValue("com.example.old", forKey: "originalIdentifier")
    signed2.setValue("1.0", forKey: "version")
    signed2.setValue(Date(timeIntervalSince1970: 1500), forKey: "date")
    signed2.setValue(oldest, forKey: "certificate")

    try ctx.save()
    for store in coordinator.persistentStores {
        try coordinator.remove(store)
    }

    // Legacy UserDefaults: selectedCert = 1 (cert-middle), selfUpdateCertIndex = 2 (cert-oldest)
    testDefaults.set(1, forKey: Storage.selectedCertIndexKey)
    testDefaults.set(2, forKey: Storage.selfUpdateCertIndexKey)
}

@main struct Check {
    static func main() throws {
        defer { testDefaults.removePersistentDomain(forName: defaultsName) }
        let migratedURL = testRoot.appendingPathComponent("v2.sqlite")
        let shipped = NSManagedObjectModel(contentsOf:testRoot.appendingPathComponent("Feather.momd/Feather 2.mom"))!
        let previous = NSPersistentStoreCoordinator(managedObjectModel:shipped)
        let oldStore = try previous.addPersistentStore(ofType:NSSQLiteStoreType, configurationName:nil, at:migratedURL)
        let old = NSManagedObjectContext(concurrencyType:.mainQueueConcurrencyType)
        old.persistentStoreCoordinator = previous
        let legacy = NSEntityDescription.insertNewObject(forEntityName:"AltSource",into:old)
        legacy.setValue(Date(),forKey:"date"); legacy.setValue("pre-existing",forKey:"identifier")
        legacy.setValue(URL(string:"https://legacy.example/feed")!,forKey:"sourceURL")
        try old.save(); try previous.remove(oldStore)
        let migrated = NSPersistentStoreCoordinator(managedObjectModel:currentModel)
        let current = try migrated.addPersistentStore(ofType:NSSQLiteStoreType, configurationName:nil, at:migratedURL,
          options:[NSMigratePersistentStoresAutomaticallyOption:true,NSInferMappingModelAutomaticallyOption:true])
        let ctx = NSManagedObjectContext(concurrencyType:.mainQueueConcurrencyType); ctx.persistentStoreCoordinator=migrated
        let rows = try ctx.fetch(AltSource.fetchRequest())
        precondition(rows.count == 1 && rows[0].identifier == "pre-existing" && rows[0].provenance == nil,"migration classified legacy source")
        precondition(try! ctx.count(for:PremiumAuthoritySelector.fetchRequest()) == 0)
        try migrated.remove(current)
        try seedLegacyV1Store()

        // Open the migrated legacy certificate store via Storage.
        let storage = Storage()
        precondition(storage.isReady, "Storage failed to open migrated store")

        let initial = storage.getAllCertificates()
        precondition(initial.map { $0.uuid } == ["cert-newest", "cert-middle", "cert-oldest"], "unexpected initial order: \(initial.map { $0.uuid ?? "" })")
        precondition(initial.map { $0.sortIndex } == [0, 1, 2], "sortIndex not backfilled deterministically")

        // Legacy indices resolved to UUIDs before manual sorting
        precondition(storage.selectedCertificate()?.uuid == "cert-middle", "selectedCert migration failed")
        precondition(testDefaults.string(forKey: Storage.selectedCertUUIDKey) == "cert-middle")
        precondition(storage.selfUpdateCertificate()?.uuid == "cert-oldest", "selfUpdateCert migration failed")
        precondition(testDefaults.string(forKey: Storage.selfUpdateCertUUIDKey) == "cert-oldest")

        // Signed.certificate relationship preserved across migration
        let signedApps = try storage.context.fetch(Signed.fetchRequest())
        precondition(signedApps.count == 2)
        let app1 = signedApps.first { $0.uuid == "app-1" }!
        precondition(app1.certificate?.uuid == "cert-middle", "Signed->Certificate relationship lost")

        // 2. Reorder: move cert-oldest (index 2) to top (index 0)
        storage.moveCertificates(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        let reordered = storage.getAllCertificates()
        precondition(reordered.map { $0.uuid } == ["cert-oldest", "cert-newest", "cert-middle"])
        precondition(storage.selectedCertificate()?.uuid == "cert-middle", "reorder drifted selectedCert")
        precondition(testDefaults.integer(forKey: Storage.selectedCertIndexKey) == 2)
        precondition(storage.selfUpdateCertificate()?.uuid == "cert-oldest", "reorder drifted selfUpdateCert")
        precondition(testDefaults.integer(forKey: Storage.selfUpdateCertIndexKey) == 0)

        // 3. Add a new certificate (prepended at top): selectedCert and selfUpdateCert must NOT drift!
        var addErr: Error?
        storage.addCertificate(uuid: "cert-added", nickname: "Added", expiration: Date()) { addErr = $0 }
        precondition(addErr == nil)
        let afterAdd = storage.getAllCertificates()
        precondition(afterAdd.map { $0.uuid } == ["cert-added", "cert-oldest", "cert-newest", "cert-middle"])
        precondition(storage.selectedCertificate()?.uuid == "cert-middle", "addCertificate drifted selectedCert")
        precondition(testDefaults.integer(forKey: Storage.selectedCertIndexKey) == 3)
        precondition(storage.selfUpdateCertificate()?.uuid == "cert-oldest", "addCertificate drifted selfUpdateCert")
        precondition(testDefaults.integer(forKey: Storage.selfUpdateCertIndexKey) == 1)

        // 4. Delete a non-selected certificate (cert-newest): selections stay pinned
        let newestObj = afterAdd.first { $0.uuid == "cert-newest" }!
        storage.deleteCertificate(for: newestObj)
        let afterDelOther = storage.getAllCertificates()
        precondition(afterDelOther.map { $0.uuid } == ["cert-added", "cert-oldest", "cert-middle"])
        precondition(storage.selectedCertificate()?.uuid == "cert-middle")
        precondition(testDefaults.integer(forKey: Storage.selectedCertIndexKey) == 2)
        precondition(storage.selfUpdateCertificate()?.uuid == "cert-oldest")
        precondition(testDefaults.integer(forKey: Storage.selfUpdateCertIndexKey) == 1)

        // 5. Reopen fresh Storage instance: manual order, UUID selection, and Signed relationships survive restart
        for store in storage.container.persistentStoreCoordinator.persistentStores {
            try storage.container.persistentStoreCoordinator.remove(store)
        }
        let reopened = Storage()
        precondition(reopened.isReady)
        precondition(reopened.getAllCertificates().map { $0.uuid } == ["cert-added", "cert-oldest", "cert-middle"])
        precondition(reopened.selectedCertificate()?.uuid == "cert-middle")
        precondition(reopened.selfUpdateCertificate()?.uuid == "cert-oldest")
        let reopenedApp1 = try reopened.context.fetch(Signed.fetchRequest()).first { $0.uuid == "app-1" }!
        precondition(reopenedApp1.certificate?.uuid == "cert-middle")

        // 6. Delete selected certificate (cert-middle): falls back cleanly to first cert, Signed.certificate nullified
        let selectedObj = reopened.getAllCertificates().first { $0.uuid == "cert-middle" }!
        reopened.deleteCertificate(for: selectedObj)
        precondition(reopened.selectedCertificate()?.uuid == "cert-added")
        precondition(reopenedApp1.certificate == nil)

        for store in reopened.container.persistentStoreCoordinator.persistentStores {
            try reopened.container.persistentStoreCoordinator.remove(store)
        }
        print("PASS: Feather and Feather 2 migrations to Feather 3, unknown source provenance, certificate selection and relationships")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="ryuksign-cert-migration-") as directory:
    tmp = Path(directory)
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    subprocess.run(["xcrun", "momc", "--sdkroot", sdk, str(model_path / "Feather.xcdatamodel"), str(tmp / "Feather.mom")], check=True)
    subprocess.run(["xcrun", "momc", "--sdkroot", sdk, str(model_path), str(tmp / "Feather.momd")], check=True)
    swift = tmp / "check.swift"
    swift.write_text(program)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", str(swift), "-o", str(tmp / "check")], check=True)
    subprocess.run([str(tmp / "check"), directory, "-com.apple.CoreData.ConcurrencyDebug", "1"], check=True)
