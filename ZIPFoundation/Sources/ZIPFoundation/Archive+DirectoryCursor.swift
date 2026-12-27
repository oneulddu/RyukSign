import Foundation

extension Archive {
    struct DirectoryCursor {
        let archive: Archive
        private let includingEncrypted: Bool
        private let start: UInt64
        private let end: UInt64
        private var offset: UInt64
        private var remaining: UInt64
        private var occupied = IndexSet()
        private(set) var signed = false

        init(_ archive: Archive, includingEncrypted: Bool = false) {
            self.archive = archive
            self.includingEncrypted = includingEncrypted
            start = archive.offsetToStartOfCentralDirectory
            offset = start
            end = start + archive.sizeOfCentralDirectory
            remaining = archive.totalNumberOfEntriesInCentralDirectory
            signed = archive.endOfCentralDirectoryRecord.hasTrailingSignature
        }

        mutating func next() throws -> Entry? {
            let file = archive.archiveFile
            if remaining == 0 {
                if offset != end {
                    guard !signed, Archive.hasDirectorySignature(in: file, from: offset, to: end) else { throw ArchiveError.unreadableArchive }
                    signed = true
                    offset = end
                }
                return nil
            }
            guard let cd: CentralDirectoryStructure = Data.readStruct(from: file, at: offset, before: end),
                  includingEncrypted || !cd.isEncrypted, cd.validFields.isEmpty || cd.zip64ExtendedInformation != nil,
                  cd.diskNumberStart == 0 || (cd.diskNumberStart == .max && cd.zip64ExtendedInformation?.diskNumberStart == 0)
            else { throw ArchiveError.unreadableArchive }
            let localStart = cd.effectiveRelativeOffsetOfLocalHeader
            guard let local: LocalFileHeader = Data.readStruct(from: file, at: localStart, before: start),
                  local.fileNameData == cd.fileNameData, local.compressionMethod == cd.compressionMethod,
                  local.generalPurposeBitFlag == cd.generalPurposeBitFlag else { throw ArchiveError.unreadableArchive }
            let dataStart = localStart + UInt64(LocalFileHeader.size) + UInt64(local.fileNameLength) + UInt64(local.extraFieldLength)
            let compressed = cd.effectiveCompressedSize, plain = cd.effectiveUncompressedSize
            let headerSize = cd.isEncrypted ? UInt64(ZipCrypto.headerSize) : 0
            guard compressed >= headerSize, compressed <= start - dataStart, plain <= UInt64(Int64.max),
                  cd.compressionMethod != CompressionMethod.none.rawValue || compressed - headerSize == plain else { throw ArchiveError.invalidEntrySize }
            let extra = local.extraFields?.compactMap { $0 as? Entry.ZIP64ExtendedInformation }.first
            let lc = local.compressedSize == .max ? extra?.compressedSize : UInt64(local.compressedSize)
            let lu = local.uncompressedSize == .max ? extra?.uncompressedSize : UInt64(local.uncompressedSize)
            let deferred = cd.usesDataDescriptor
            guard lc == compressed || (deferred && lc == 0),
                  lu == plain || (deferred && lu == 0),
                  local.crc32 == cd.crc32 || (deferred && local.crc32 == 0) else { throw ArchiveError.unreadableArchive }
            let dataEnd = dataStart + compressed
            let length = deferred ? try descriptorLength(at: dataEnd, cd: cd, wide: extra != nil || cd.isZIP64) : 0
            let localRange = localStart..<(dataEnd + length)
            let indices = Int(localRange.lowerBound)..<Int(localRange.upperBound)
            guard !occupied.intersects(integersIn: indices) else { throw ArchiveError.unreadableArchive }
            occupied.insert(integersIn: indices)
            remaining -= 1
            offset += UInt64(CentralDirectoryStructure.size) + UInt64(cd.fileNameLength) + UInt64(cd.extraFieldLength) + UInt64(cd.fileCommentLength)
            return Entry(dataOffset: dataStart, localRange: localRange, descriptorLength: length,
                         archiveID: archive.archiveID, centralDirectoryStructure: cd, localFileHeader: local)
        }

        private func descriptorLength(at position: UInt64, cd: CentralDirectoryStructure, wide: Bool) throws -> UInt64 {
            guard fseeko(archive.archiveFile, off_t(position), SEEK_SET) == 0 else { throw ArchiveError.unreadableArchive }
            let count = Int(Swift.min(24, start - position))
            let bytes = try Data.readChunk(of: count, from: archive.archiveFile)
            guard bytes.count == count else { throw ArchiveError.unreadableArchive }
            var matches: [UInt64] = []
            for width in wide ? [8, 4] : [4, 8] {
                for prefix in [4, 0] {
                    let length = prefix + 4 + 2 * width
                    guard count >= length,
                          prefix == 0 || bytes.scanValue(start: 0) == UInt32(dataDescriptorStructSignature),
                          bytes.scanValue(start: prefix) == cd.crc32 else { continue }
                    func size(_ index: Int) -> UInt64 {
                        width == 8 ? bytes.scanValue(start: index) : UInt64(bytes.scanValue(start: index) as UInt32)
                    }
                    if size(prefix + 4) == cd.effectiveCompressedSize && size(prefix + 4 + width) == cd.effectiveUncompressedSize {
                        matches.append(UInt64(length))
                    }
                }
            }
            guard let preferred = matches.first else { throw ArchiveError.unreadableArchive }
            if matches.count > 1 {
                // Empty stored entries can match both widths. Prefer the actual next record boundary.
                for length in matches {
                    let next = position + length
                    if next == start { return length }
                    if start - next >= 4, fseeko(archive.archiveFile, off_t(next), SEEK_SET) == 0 {
                        let tag = try Data.readChunk(of: 4, from: archive.archiveFile)
                        if tag.count == 4, tag.scanValue(start: 0) == UInt32(localFileHeaderStructSignature) { return length }
                    }
                }
            }
            return preferred
        }
    }
}
