import Foundation

public enum ArchiveAdmissionError: LocalizedError {
    case limit(String), capacityUnavailable, insufficientSpace

    public var errorDescription: String? {
        switch self {
        case .limit(let dimension): return "Archive exceeds the \(dimension) limit."
        case .capacityUnavailable: return "Cannot determine free space on the destination volume."
        case .insufficientSpace: return "Not enough free space to import while retaining 256 MiB of headroom."
        }
    }
}

public enum ArchiveImportPolicy {
    case userImport, remoteCLI
    public static let wireBytes: UInt64 = 512 << 20
    private static let expandedBytes: UInt64 = 4 << 30
    private static let reserveBytes: Int64 = 256 << 20

    public func checkCompressed(_ bytes: UInt64) throws {
        if self == .remoteCLI && bytes > Self.wireBytes { throw ArchiveAdmissionError.limit("compressed size") }
    }

    public func checkExpanded(_ bytes: UInt64) throws {
        if self == .remoteCLI && bytes > Self.expandedBytes { throw ArchiveAdmissionError.limit("expanded size") }
    }

    public func requireSpace(_ bytes: UInt64, available: Int64?) throws {
        _ = try checkedSurplus(for: bytes, available: available)
    }

    private func checkedSurplus(for bytes: UInt64, available: Int64?) throws -> UInt64? {
        guard let available, available >= 0 else {
            if self == .remoteCLI { throw ArchiveAdmissionError.capacityUnavailable }
            return nil
        }
        guard available >= Self.reserveBytes, bytes <= UInt64(available - Self.reserveBytes) else {
            throw ArchiveAdmissionError.insufficientSpace
        }
        return UInt64(available - Self.reserveBytes)
    }

    public struct SpaceBudget {
        static let sliceBytes = UInt64(reserveBytes) / 4
        private let policy: ArchiveImportPolicy
        private let unit: UInt64
        private let capacity: () -> Int64?
        private var remaining: UInt64 = 0

        public init(policy: ArchiveImportPolicy, unit: UInt64, requiredBytes: UInt64,
                    availableCapacity: @escaping () -> Int64?) throws {
            self.policy = policy
            self.unit = unit
            capacity = availableCapacity
            try refresh(for: requiredBytes)
        }

        private mutating func refresh(for bytes: UInt64) throws {
            let surplus = try policy.checkedSurplus(for: bytes, available: capacity())
            remaining = min(Self.sliceBytes, surplus ?? Self.sliceBytes)
        }

        private mutating func charge(_ bytes: UInt64) throws {
            if bytes > remaining { try refresh(for: bytes) }
            guard bytes <= remaining else { throw ArchiveAdmissionError.limit("allocation size") }
            remaining -= bytes
        }

        public mutating func chargeNode() throws { try charge(unit) }

        public mutating func chargeData(_ count: UInt64, at offset: UInt64) throws {
            let partial = offset % unit
            let prepaid = partial == 0 ? 0 : unit - partial
            if count > prepaid { try charge(allocatedBytes(count - prepaid, unit: unit)) }
        }

        public func verifyReserve() throws {
            try policy.requireSpace(0, available: capacity())
        }
    }

    public static func availableBytes(at url: URL) -> Int64? {
        guard let location = existingVolumeLocation(url) else { return nil }
        #if canImport(Darwin)
        if #available(macOS 10.13, iOS 11, tvOS 11, watchOS 4, *),
           let n = try? location.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           n >= 0 { return n }
        #endif
        return (try? FileManager.default.attributesOfFileSystem(forPath: location.path)[.systemFreeSize] as? NSNumber)?.int64Value
    }

    private static func existingVolumeLocation(_ url: URL) -> URL? {
        var path = url.path
        var info = stat()
        while stat(path, &info) != 0 {
            guard errno == ENOENT, path != "/", !path.isEmpty else { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
        return URL(fileURLWithPath: path)
    }

    public static func allocationUnit(at url: URL) -> UInt64 {
        #if canImport(Darwin)
        var info = statfs()
        if let location = existingVolumeLocation(url), statfs(location.path, &info) == 0, info.f_bsize > 0 { return UInt64(info.f_bsize) }
        #endif
        return 4096
    }

    public static func allocatedBytes(_ dataBytes: UInt64, nodes: UInt64 = 0, unit: UInt64) throws -> UInt64 {
        let blocks = dataBytes / unit + (dataBytes % unit == 0 ? 0 : 1)
        let (count, added) = blocks.addingReportingOverflow(nodes)
        let (bytes, multiplied) = count.multipliedReportingOverflow(by: unit)
        guard !added, !multiplied else { throw ArchiveAdmissionError.limit("allocation size") }
        return bytes
    }
}

public struct ArchiveMetadataLimits {
    public var entries: Int, nodes: Int, nameBytes: Int, pathBytes: Int, components: Int
    public init(entries: Int = 100_000, nodes: Int = 125_000, nameBytes: Int = 16 << 20,
                pathBytes: Int = 4096, components: Int = 128) {
        self.entries = entries; self.nodes = nodes; self.nameBytes = nameBytes
        self.pathBytes = pathBytes; self.components = components
    }
}
