//
//  Archive.swift
//  ZIPFoundation
//
//  Copyright © 2017-2025 Thomas Zoechling, https://www.peakstep.com and the ZIP Foundation project authors.
//  Released under the MIT License.
//
//  See https://github.com/weichsel/ZIPFoundation/blob/master/LICENSE for license information.
//

import Foundation

/// The default chunk size when reading entry data from an archive.
public let defaultReadChunkSize = Int(16*1024)
/// The default chunk size when writing entry data to an archive.
public let defaultWriteChunkSize = defaultReadChunkSize
/// The default permissions for newly added entries.
public let defaultFilePermissions = UInt16(0o644)
/// The default permissions for newly added directories.
public let defaultDirectoryPermissions = UInt16(0o755)
let defaultPOSIXBufferSize = defaultReadChunkSize
let defaultDirectoryUnitCount = Int64(1)
let minEndOfCentralDirectoryOffset = Int64(22)
let endOfCentralDirectoryStructSignature = 0x06054b50
let localFileHeaderStructSignature = 0x04034b50
let dataDescriptorStructSignature = 0x08074b50
let centralDirectoryStructSignature = 0x02014b50
let memoryURLScheme = "memory"

/// A sequence of uncompressed or compressed ZIP entries.
///
/// You use an `Archive` to create, read or update ZIP files.
/// To read an existing ZIP file, you have to pass in an existing file `URL` and `AccessMode.read`:
///
///     var archiveURL = URL(fileURLWithPath: "/path/file.zip")
///     var archive = Archive(url: archiveURL, accessMode: .read)
///
/// An `Archive` is a sequence of entries. You can
/// iterate over an archive using a `for`-`in` loop to get access to individual `Entry` objects:
///
///     for entry in archive {
///         print(entry.path)
///     }
///
/// Each `Entry` in an `Archive` is represented by its `path`. You can
/// use `path` to retrieve the corresponding `Entry` from an `Archive` via subscripting:
///
///     let entry = archive['/path/file.txt']
///
/// To create a new `Archive`, pass in a non-existing file URL and `AccessMode.create`. To modify an
/// existing `Archive` use `AccessMode.update`:
///
///     var archiveURL = URL(fileURLWithPath: "/path/file.zip")
///     var archive = Archive(url: archiveURL, accessMode: .update)
///     try archive?.addEntry("test.txt", relativeTo: baseURL, compressionMethod: .deflate)
public final class Archive: Sequence {

    typealias LocalFileHeader = Entry.LocalFileHeader
    var archiveID = UUID()
    typealias CentralDirectoryStructure = Entry.CentralDirectoryStructure

    /// An error that occurs during reading, creating or updating a ZIP file.
    public enum ArchiveError: Error {
        /// Thrown when an archive file is either damaged or inaccessible.
        case unreadableArchive
        /// Thrown when an archive is either opened with AccessMode.read or the destination file is unwritable.
        case unwritableArchive
        /// Thrown when the path of an `Entry` cannot be stored in an archive.
        case invalidEntryPath
        /// Thrown when an `Entry` can't be stored in the archive with the proposed compression method.
        case invalidCompressionMethod
        /// Thrown when the stored checksum of an `Entry` doesn't match the checksum during reading.
        case invalidCRC32
        case wrongPassword
        /// Thrown when an extract, add or remove operation was canceled.
        case cancelledOperation
        /// Thrown when an extract operation was called with zero or negative `bufferSize` parameter.
        case invalidBufferSize
        /// Thrown when uncompressedSize/compressedSize exceeds `Int64.max` (Imposed by file API).
        case invalidEntrySize
        /// Thrown when the offset of local header data exceeds `Int64.max` (Imposed by file API).
        case invalidLocalHeaderDataOffset
        /// Thrown when the size of local header exceeds `Int64.max` (Imposed by file API).
        case invalidLocalHeaderSize
        /// Thrown when the offset of central directory exceeds `Int64.max` (Imposed by file API).
        case invalidCentralDirectoryOffset
        /// Thrown when the size of central directory exceeds `UInt64.max` (Imposed by ZIP specification).
        case invalidCentralDirectorySize
        /// Thrown when number of entries in central directory exceeds `UInt64.max` (Imposed by ZIP specification).
        case invalidCentralDirectoryEntryCount
        /// Thrown when an archive does not contain the required End of Central Directory Record.
        case missingEndOfCentralDirectoryRecord
        /// Thrown when an entry contains a symlink pointing to a path outside the destination directory.
        case uncontainedSymlink
    }

    /// The access mode for an `Archive`.
    public enum AccessMode: UInt {
        /// Indicates that a newly instantiated `Archive` should create its backing file.
        case create
        /// Indicates that a newly instantiated `Archive` should read from an existing backing file.
        case read
        /// Indicates that a newly instantiated `Archive` should update an existing backing file.
        case update

        /// Indicates that the archive can be written to.
        var isWritable: Bool { self != .read }
    }

    /// The version of an `Archive`
    enum Version: UInt16 {
        /// The minimum version for deflate compressed archives
        case v20 = 20
        /// The minimum version for archives making use of ZIP64 extensions
        case v45 = 45
    }

    struct EndOfCentralDirectoryRecord: DataSerializable {
        var hasTrailingSignature = false
        let endOfCentralDirectorySignature = UInt32(endOfCentralDirectoryStructSignature)
        let numberOfDisk: UInt16
        let numberOfDiskStart: UInt16
        let totalNumberOfEntriesOnDisk: UInt16
        let totalNumberOfEntriesInCentralDirectory: UInt16
        let sizeOfCentralDirectory: UInt32
        let offsetToStartOfCentralDirectory: UInt32
        let zipFileCommentLength: UInt16
        let zipFileCommentData: Data
        static let size = 22
    }

    /// URL of an Archive's backing file.
    public let url: URL
    /// Access mode for an archive file.
    public let accessMode: AccessMode
    struct BackingRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: time_t
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            #if canImport(Darwin)
            let modified = info.st_mtimespec
            #else
            let modified = info.st_mtim
            #endif
            seconds = modified.tv_sec
            nanoseconds = modified.tv_nsec
        }
    }
    var backingRevision: BackingRevision?
    private var directoryValidated: Bool
    var archiveFile: FILEPointer {
        willSet {
            invalidateDirectoryValidation()
            fclose(self.archiveFile)
        }
    }
    var endOfCentralDirectoryRecord: EndOfCentralDirectoryRecord
    var zip64EndOfCentralDirectory: ZIP64EndOfCentralDirectory?
    var pathEncoding: String.Encoding?

    var totalNumberOfEntriesInCentralDirectory: UInt64 {
        zip64EndOfCentralDirectory?.record.totalNumberOfEntriesInCentralDirectory
        ?? UInt64(endOfCentralDirectoryRecord.totalNumberOfEntriesInCentralDirectory)
    }
    var sizeOfCentralDirectory: UInt64 {
        zip64EndOfCentralDirectory?.record.sizeOfCentralDirectory
        ?? UInt64(endOfCentralDirectoryRecord.sizeOfCentralDirectory)
    }
    var offsetToStartOfCentralDirectory: UInt64 {
        zip64EndOfCentralDirectory?.record.offsetToStartOfCentralDirectory
        ?? UInt64(endOfCentralDirectoryRecord.offsetToStartOfCentralDirectory)
    }

    /// Initializes a new ZIP `Archive`.
    ///
    /// You can use this initalizer to create new archive files or to read and update existing ones.
    /// The `mode` parameter indicates the intended usage of the archive: `.read`, `.create` or `.update`.
    /// - Parameters:
    ///   - url: File URL to the receivers backing file.
    ///   - mode: Access mode of the receiver.
    ///   - pathEncoding: Encoding for entry paths. Overrides the encoding specified in the archive.
    ///                   This encoding is only used when _decoding_ paths from the receiver.
    ///                   Paths of entries added with `addEntry` are always UTF-8 encoded.
    /// - Returns: An archive initialized with a backing file at the passed in file URL and the given access mode
    ///   or `nil` if the following criteria are not met:
    /// - Note:
    ///   - The file URL _must_ point to an existing file for `AccessMode.read`.
    ///   - The file URL _must_ point to a non-existing file for `AccessMode.create`.
    ///   - The file URL _must_ point to an existing file for `AccessMode.update`.
    public init(url: URL, accessMode mode: AccessMode, pathEncoding: String.Encoding? = nil) throws {
        self.url = url
        self.accessMode = mode
        self.pathEncoding = pathEncoding
        let (config, openedRevision) = try Archive.makeBackingConfiguration(for: url, mode: mode)
        self.backingRevision = openedRevision
        self.directoryValidated = mode == .create
        self.archiveFile = config.file
        self.endOfCentralDirectoryRecord = config.endOfCentralDirectoryRecord
        self.zip64EndOfCentralDirectory = config.zip64EndOfCentralDirectory
        setvbuf(self.archiveFile, nil, _IOFBF, Int(defaultPOSIXBufferSize))
    }

    #if swift(>=5.0)
    var memoryFile: MemoryFile?

    /// Initializes a new in-memory ZIP `Archive`.
    ///
    /// You can use this initalizer to create new in-memory archive files or to read and update existing ones.
    ///
    /// - Parameters:
    ///   - data: `Data` object used as backing for in-memory archives.
    ///   - mode: Access mode of the receiver.
    ///   - pathEncoding: Encoding for entry paths. Overrides the encoding specified in the archive.
    ///                   This encoding is only used when _decoding_ paths from the receiver.
    ///                   Paths of entries added with `addEntry` are always UTF-8 encoded.
    /// - Returns: An in-memory archive initialized with passed in backing data.
    /// - Note:
    ///   - The backing `data` _must_ contain a valid ZIP archive for `AccessMode.read` and `AccessMode.update`.
    ///   - The backing `data` _must_ be empty (or omitted) for `AccessMode.create`.
    public init(data: Data = Data(), accessMode mode: AccessMode, pathEncoding: String.Encoding? = nil) throws {
        let url = URL(string: "\(memoryURLScheme)://")!
        self.url = url
        self.accessMode = mode
        self.pathEncoding = pathEncoding
        let config = try Archive.makeBackingConfiguration(for: data, mode: mode)
        self.directoryValidated = mode == .create
        self.archiveFile = config.file
        self.memoryFile = config.memoryFile
        self.endOfCentralDirectoryRecord = config.endOfCentralDirectoryRecord
        self.zip64EndOfCentralDirectory = config.zip64EndOfCentralDirectory
    }
    #endif

    deinit {
        fclose(self.archiveFile)
    }

    func entryCountForAppend(diskFD: Int32?) throws -> UInt64 {
        let revision = try diskFD.map { try BackingRevision(checkedDestination($0)) }
        if let revision, revision != backingRevision {
            invalidateDirectoryValidation()
            archiveID = UUID()
            // Another handle may have rewritten bytes still in the stdio read buffer.
            #if canImport(Darwin)
            guard fpurge(archiveFile) == 0 else { throw ArchiveError.unreadableArchive }
            #else
            guard fflush(archiveFile) == 0 else { throw ArchiveError.unreadableArchive }
            #endif
            guard let records = Self.scanForEndOfCentralDirectoryRecord(in: archiveFile) else {
                throw ArchiveError.missingEndOfCentralDirectoryRecord
            }
            (endOfCentralDirectoryRecord, zip64EndOfCentralDirectory) = records
            backingRevision = revision
        }
        let (count, overflow) = totalNumberOfEntriesInCentralDirectory.addingReportingOverflow(1)
        guard !overflow else { throw ArchiveError.invalidCentralDirectoryEntryCount }
        if !directoryValidated {
            var cursor = DirectoryCursor(self)
            while try cursor.next() != nil {}
            try requireRewritableDirectory(cursor)
            directoryValidated = true
        }
        return count
    }

    func invalidateDirectoryValidation() {
        directoryValidated = false
        backingRevision = nil
    }

    static func descriptorStat(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ArchiveError.unwritableArchive }
        return info
    }

    func checkedDestination(_ fd: Int32) throws -> stat {
        let info = try Self.descriptorStat(fd)
        var target = stat()
        guard lstat(url.path, &target) == 0, target.st_mode & S_IFMT == S_IFREG,
              target.st_dev == info.st_dev, target.st_ino == info.st_ino else { throw ArchiveError.unwritableArchive }
        return info
    }

    func recordFlushedRevision(_ diskFD: Int32?) throws {
        backingRevision = try diskFD.map { try BackingRevision(Self.descriptorStat($0)) }
    }

    public func forEachEntry(includingEncrypted: Bool = false, _ body: (Entry) throws -> Void) throws {
        var cursor = DirectoryCursor(self, includingEncrypted: includingEncrypted)
        while let entry = try cursor.next() { try body(entry) }
    }

    public func makeIterator() -> AnyIterator<Entry> {
        var cursor = DirectoryCursor(self)
        return AnyIterator { try? cursor.next() }
    }

    /// Retrieve the ZIP `Entry` with the given `path` from the receiver.
    ///
    /// - Note: The ZIP file format specification does not enforce unique paths for entries.
    ///   Therefore an archive can contain multiple entries with the same path. This method
    ///   always returns the first `Entry` with the given `path`.
    ///
    /// - Parameter path: A relative file path identifying the corresponding `Entry`.
    /// - Returns: An `Entry` with the given `path`. Otherwise, `nil`.
    public subscript(path: String) -> Entry? {
        if let encoding = self.pathEncoding {
            return self.first { $0.path(using: encoding) == path }
        }
        return self.first { $0.path == path }
    }

    // MARK: - Helpers

    static func hasDirectorySignature(in file: FILEPointer, from start: UInt64, to end: UInt64) -> Bool {
        guard start <= end, end - start >= 6, fseeko(file, off_t(start), SEEK_SET) == 0,
              let header = try? Data.readChunk(of: 6, from: file), header.count == 6 else { return false }
        return header.scanValue(start: 0) == UInt32(0x05054b50) && UInt64(header.scanValue(start: 4) as UInt16) == end - start - 6
    }

    static func scanForEndOfCentralDirectoryRecord(in file: FILEPointer)
    -> EndOfCentralDirectoryStructure? {
        guard fseeko(file, 0, SEEK_END) == 0 else { return nil }
        let archiveLength = Int64(ftello(file))
        guard archiveLength >= minEndOfCentralDirectoryOffset else { return nil }
        let tailSize = Int(Swift.min(archiveLength, Int64(UInt16.max) + minEndOfCentralDirectoryOffset))
        let base = archiveLength - Int64(tailSize)
        guard fseeko(file, base, SEEK_SET) == 0, let tail = try? Data.readChunk(of: tailSize, from: file),
              tail.count == tailSize else { return nil }
        for i in 0...(tailSize - EndOfCentralDirectoryRecord.size) {
            if tail.scanValue(start: i) == UInt32(endOfCentralDirectoryStructSignature) {
                let eocdOffset = UInt64(base) + UInt64(i)
                let comment: UInt16 = tail.scanValue(start: i + 20)
                guard i + EndOfCentralDirectoryRecord.size + Int(comment) == tailSize,
                      var eocd: EndOfCentralDirectoryRecord = Data.readStruct(from: file, at: eocdOffset, before: UInt64(archiveLength)),
                      eocd.numberOfDisk == 0, eocd.numberOfDiskStart == 0,
                      eocd.totalNumberOfEntriesOnDisk == eocd.totalNumberOfEntriesInCentralDirectory else { continue }
                var zip64EOCD: ZIP64EndOfCentralDirectory?
                var directoryLimit = eocdOffset
                let locatorSize = UInt64(ZIP64EndOfCentralDirectoryLocator.size)
                if eocdOffset >= locatorSize,
                   let locator: ZIP64EndOfCentralDirectoryLocator = Data.readStruct(from: file, at: eocdOffset - locatorSize, before: eocdOffset) {
                    let offset = locator.relativeOffsetOfZIP64EOCDRecord
                    guard offset <= eocdOffset - locatorSize,
                          UInt64(ZIP64EndOfCentralDirectoryRecord.size) <= eocdOffset - locatorSize - offset,
                          locator.numberOfDiskWithZIP64EOCDRecordStart == 0, locator.totalNumberOfDisk == 1,
                          let record: ZIP64EndOfCentralDirectoryRecord = Data.readStruct(from: file, at: offset, before: eocdOffset - locatorSize),
                          record.sizeOfZIP64EndOfCentralDirectoryRecord == eocdOffset - locatorSize - offset - 12,
                          record.numberOfDisk == 0, record.numberOfDiskStart == 0,
                          record.totalNumberOfEntriesOnDisk == record.totalNumberOfEntriesInCentralDirectory,
                          eocd.totalNumberOfEntriesInCentralDirectory == .max || UInt64(eocd.totalNumberOfEntriesInCentralDirectory) == record.totalNumberOfEntriesInCentralDirectory,
                          eocd.sizeOfCentralDirectory == .max || UInt64(eocd.sizeOfCentralDirectory) == record.sizeOfCentralDirectory,
                          eocd.offsetToStartOfCentralDirectory == .max || UInt64(eocd.offsetToStartOfCentralDirectory) == record.offsetToStartOfCentralDirectory else { continue }
                    zip64EOCD = ZIP64EndOfCentralDirectory(record: record, locator: locator)
                    directoryLimit = offset
                }
                let start = zip64EOCD?.record.offsetToStartOfCentralDirectory ?? UInt64(eocd.offsetToStartOfCentralDirectory)
                let size = zip64EOCD?.record.sizeOfCentralDirectory ?? UInt64(eocd.sizeOfCentralDirectory)
                guard start <= directoryLimit, size <= directoryLimit - start else { continue }
                if size != directoryLimit - start {
                    guard hasDirectorySignature(in: file, from: start + size, to: directoryLimit) else { continue }
                    eocd.hasTrailingSignature = true
                }
                return (eocd, zip64EOCD)
            }
        }
        return nil
    }

}

extension Archive.EndOfCentralDirectoryRecord {

    var data: Data {
        var endOfCDSignature = self.endOfCentralDirectorySignature
        var numberOfDisk = self.numberOfDisk
        var numberOfDiskStart = self.numberOfDiskStart
        var totalNumberOfEntriesOnDisk = self.totalNumberOfEntriesOnDisk
        var totalNumberOfEntriesInCD = self.totalNumberOfEntriesInCentralDirectory
        var sizeOfCentralDirectory = self.sizeOfCentralDirectory
        var offsetToStartOfCD = self.offsetToStartOfCentralDirectory
        var zipFileCommentLength = self.zipFileCommentLength
        var data = Data()
        withUnsafePointer(to: &endOfCDSignature, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &numberOfDisk, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &numberOfDiskStart, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &totalNumberOfEntriesOnDisk, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &totalNumberOfEntriesInCD, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &sizeOfCentralDirectory, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &offsetToStartOfCD, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        withUnsafePointer(to: &zipFileCommentLength, { data.append(UnsafeBufferPointer(start: $0, count: 1))})
        data.append(self.zipFileCommentData)
        return data
    }

    init?(data: Data, additionalDataProvider provider: (Int) throws -> Data) {
        guard data.count == Archive.EndOfCentralDirectoryRecord.size else { return nil }
        guard data.scanValue(start: 0) == endOfCentralDirectorySignature else { return nil }
        self.numberOfDisk = data.scanValue(start: 4)
        self.numberOfDiskStart = data.scanValue(start: 6)
        self.totalNumberOfEntriesOnDisk = data.scanValue(start: 8)
        self.totalNumberOfEntriesInCentralDirectory = data.scanValue(start: 10)
        self.sizeOfCentralDirectory = data.scanValue(start: 12)
        self.offsetToStartOfCentralDirectory = data.scanValue(start: 16)
        self.zipFileCommentLength = data.scanValue(start: 20)
        guard let commentData = try? provider(Int(self.zipFileCommentLength)) else { return nil }
        guard commentData.count == Int(self.zipFileCommentLength) else { return nil }
        self.zipFileCommentData = commentData
    }

    init(record: Archive.EndOfCentralDirectoryRecord,
         numberOfEntriesOnDisk: UInt16,
         numberOfEntriesInCentralDirectory: UInt16,
         updatedSizeOfCentralDirectory: UInt32,
         startOfCentralDirectory: UInt32) {
        self.numberOfDisk = record.numberOfDisk
        self.numberOfDiskStart = record.numberOfDiskStart
        self.totalNumberOfEntriesOnDisk = numberOfEntriesOnDisk
        self.totalNumberOfEntriesInCentralDirectory = numberOfEntriesInCentralDirectory
        self.sizeOfCentralDirectory = updatedSizeOfCentralDirectory
        self.offsetToStartOfCentralDirectory = startOfCentralDirectory
        self.zipFileCommentLength = record.zipFileCommentLength
        self.zipFileCommentData = record.zipFileCommentData
    }
}
