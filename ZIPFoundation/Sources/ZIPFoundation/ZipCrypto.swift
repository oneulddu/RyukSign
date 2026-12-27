import Foundation
#if canImport(zlib)
import zlib
#else
import CZlib
#endif

// Traditional PKWARE encryption (APPNOTE §6.1), for interoperability only.
struct ZipCrypto {
    static let headerSize = 12
    private let table = get_crc_table()!
    private var key0: UInt32 = 0x12345678
    private var key1: UInt32 = 0x23456789
    private var key2: UInt32 = 0x34567890

    init(password: String) {
        for byte in password.utf8 { update(byte) }
    }

    private mutating func update(_ byte: UInt8) {
        key0 = (key0 >> 8) ^ UInt32(table[Int((key0 ^ UInt32(byte)) & 0xff)])
        key1 = (key1 &+ (key0 & 0xff)) &* 134775813 &+ 1
        key2 = (key2 >> 8) ^ UInt32(table[Int((key2 ^ (key1 >> 24)) & 0xff)])
    }

    mutating func transform(_ input: Data, decrypt: Bool) -> Data {
        var data = input
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in bytes.indices {
                let byte = bytes[index]
                let temp = key2 | 2
                let result = byte ^ UInt8(truncatingIfNeeded: (temp &* (temp ^ 1)) >> 8)
                update(decrypt ? result : byte)
                bytes[index] = result
            }
        }
        return data
    }

    mutating func header(checksum: CRC32) -> Data {
        var bytes = Data((1..<Self.headerSize).map { _ in UInt8.random(in: .min ... .max) })
        bytes.append(UInt8(checksum >> 24))
        return transform(bytes, decrypt: false)
    }
}
