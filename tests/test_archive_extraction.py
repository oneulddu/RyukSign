"""Offline archive-boundary checks using pinned, locally cached dependencies.

Run on macOS; optionally pass --checkouts /path/to/SourcePackages/checkouts.
Everything compiled or extracted is kept in one disposable temporary directory.
"""
import argparse
import io
import gzip
import lzma
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import zipfile
import struct
import zlib
import random
import plistlib
from test_source_updates import declaration

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--checkouts', type=Path,
                    default=Path(tempfile.gettempdir()) / 'ryuksign-packaging-build/SourcePackages/checkouts')
args = parser.parse_args()
pins = json.loads((root / 'RyukSign.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved').read_text())['pins']
for name in ['BitByteData', 'SWCompression']:
    package = args.checkouts / name
    revision = next(p['state']['revision'] for p in pins if p['identity'] == name.lower())
    assert subprocess.check_output(['git', '-C', str(package), 'rev-parse', 'HEAD'], text=True).strip() == revision
    assert not subprocess.check_output(['git', '-C', str(package), 'status', '--porcelain'], text=True).strip()

def verify(work, optimized):
    optimization = ['-O'] if optimized else []
    # Synthetic archives only; no user data or credentials.
    valid = [('Payload/Test.app/', b''), ('Payload/Test.app/file', b'hello')]
    def zip_fixture(name, entries):
        with zipfile.ZipFile(work / name, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            for path, data in entries:
                archive.writestr(path, data)
    zip_fixture('valid.ipa', valid)
    zip_fixture('shared.ipa', valid + [('Payload/Test.app/Info.plist', plistlib.dumps({'CFBundleIdentifier':'org.fixture.shared','CFBundleName':'Test'}))])
    zip_fixture('prefixes.zip', [('a/./b//c', b''), ('a/b/', b''), ('a/b/d', b'')])
    zip_fixture('empty-files.zip', [(f'files/{i}', b'') for i in range(4000)])
    large = bytes(range(256)) * 4097
    zip_fixture('large.ipa', [('Payload/Test.app/file', large)])
    with zipfile.ZipFile(work / 'capacity.ipa', 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        with archive.open('Payload/Test.app/file', 'w') as member:
            for _ in range(65):
                member.write(bytes(1 << 20))
    with zipfile.ZipFile(work / 'mixed.zip', 'w') as archive:
        for index in range(8):
            archive.writestr(f'stored-{index}', b'x' * (index + 1), compress_type=zipfile.ZIP_STORED)
        archive.writestr('large-deflated', large, compress_type=zipfile.ZIP_DEFLATED)
    def raw_fixture(name, data, payload=None, declared_size=None):
        compressor = zlib.compressobj(wbits=-15)
        compressed = compressor.compress(data) + compressor.flush() if payload is None else payload
        size = len(data) if declared_size is None else declared_size
        crc = zlib.crc32(data)
        filename = b'file'
        header = struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, 0, 8, 0, 0, crc, len(compressed), size, len(filename), 0) + filename
        central = struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 20, 20, 0, 8, 0, 0, crc, len(compressed), size, len(filename), 0, 0, 0, 0, 0, 0) + filename
        end = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 1, 1, len(central), len(header)+len(compressed), 0)
        (work/name).write_bytes(header+compressed+central+end)
        return compressed
    fixture_data = random.Random(42).randbytes(1024 * 1024 + 17)
    (work/'fixture-data').write_bytes(fixture_data)
    compressed = raw_fixture('random.zip', fixture_data)
    raw_fixture('empty.zip', b'')
    raw_fixture('truncated.zip', fixture_data, payload=compressed[:-7])
    raw_fixture('trailing.zip', fixture_data, payload=compressed+b'junk')
    raw_fixture('invalid-deflate.zip', fixture_data, payload=b'\x07' * 20)
    raw_fixture('size-small.zip', fixture_data, payload=compressed, declared_size=len(fixture_data)-1)
    raw_fixture('size-large.zip', fixture_data, payload=compressed, declared_size=len(fixture_data)+1)
    class Unseekable(io.BytesIO):
        def seekable(self): return False
        def seek(self, *args): raise OSError('not seekable')
    for use_zip64 in [False, True]:
        for descriptor in [False, True]:
            stream = Unseekable() if descriptor else io.BytesIO()
            with zipfile.ZipFile(stream, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
                with archive.open('file', 'w', force_zip64=use_zip64) as entry:
                    entry.write(fixture_data)
            (work / f'compat-{int(use_zip64)}-{int(descriptor)}.zip').write_bytes(stream.getvalue())
    def zip64_sizes(name, sizes):
        body = bytearray(); central = bytearray()
        for index, size in enumerate(sizes):
            filename = f'file-{index}'.encode()
            packed = b'\x03\x00'  # Empty raw DEFLATE.
            extra = struct.pack('<HHQQ', 1, 16, size, len(packed))
            offset = len(body)
            body += struct.pack('<IHHHHHIIIHH', 0x04034b50, 45, 0, 8, 0, 0, 0, 0xffffffff, 0xffffffff, len(filename), len(extra)) + filename + extra + packed
            central += struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 45, 45, 0, 8, 0, 0, 0, 0xffffffff, 0xffffffff, len(filename), len(extra), 0, 0, 0, 0, offset) + filename + extra
        end = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, len(sizes), len(sizes), len(central), len(body), 0)
        end64 = struct.pack('<IQHHIIQQQQ', 0x06064b50, 44, 45, 45, 0, 0, len(sizes), len(sizes), len(central), len(body))
        locator = struct.pack('<IIQI', 0x07064b50, 0, len(body)+len(central), 1)
        (work/name).write_bytes(body+central+end64+locator+end)
    zip64_sizes('zip64-central.zip', [0])
    zip64_sizes('zip64-admission.zip', [2**32 + 1])
    extended = bytearray((work / 'zip64-central.zip').read_bytes())
    sector = b'extra'
    struct.pack_into('<Q', extended, extended.index(b'PK\x06\x06') + 4, 44 + len(sector))
    locator = extended.index(b'PK\x06\x07')
    extended[locator:locator] = sector
    (work / 'extended-sector.zip').write_bytes(extended)
    zip64_sizes('oversized.zip', [2**63])
    zip64_sizes('overflow-total.zip', [2**62, 2**62])
    zip_fixture('valid.tipa', valid)
    zip_fixture('backup.zip', [('Backup/manifest.json', b'{}')])
    zip_fixture('tweak.zip', [('Example.framework/file', b'hello')])
    zip_fixture('bad.zip', valid + [('../sentinel', b'changed')])
    zip_fixture('collision.zip', [('input.zip', b'changed')])
    zip_fixture('duplicate.zip', [('file', b'first'), ('./file', b'second')])
    zip_fixture('duplicate-dir.zip', [('folder/', b''), ('./folder/', b'')])
    link = zipfile.ZipInfo('link')
    link.create_system = 3
    link.external_attr = 0o120777 << 16
    zip_fixture('safe-link.zip', [('folder/file', b'hello'), (link, b'folder/file')])
    zip_fixture('bad-link.zip', [(link, b'../sentinel')])
    zip_fixture('existing-link.zip', [('redirect/sentinel', b'changed')])
    zip_fixture('late-existing-link.zip', [('safe/file', b'hello'), ('redirect/sentinel', b'changed')])
    zip_fixture('link-target.zip', [(link, b'redirect/new-file')])
    inconsistent_link = bytearray((work / 'link-target.zip').read_bytes())
    struct.pack_into('<I', inconsistent_link, 18, os.pathconf(work, 'PC_PATH_MAX') + 1)
    (work / 'inconsistent-link.zip').write_bytes(inconsistent_link)
    zip_fixture('long-link.zip', [(link, b'x' * (os.pathconf(work, 'PC_PATH_MAX') + 1))])
    zip_fixture('dir-alias.zip', [('alias/child/', b''), ('folder/child/', b'')])
    zip64 = (work / 'zip64-central.zip').read_bytes()
    full_count = bytearray(zip64)
    struct.pack_into('<QQ', full_count, zip64.index(b'PK\x06\x06') + 24, 2**64 - 1, 2**64 - 1)
    struct.pack_into('<HH', full_count, zip64.index(b'PK\x05\x06') + 8, 0xffff, 0xffff)
    (work / 'full-count.zip').write_bytes(full_count)
    invalid_locator = bytearray(zip64)
    struct.pack_into('<Q', invalid_locator, zip64.index(b'PK\x06\x07') + 8, 2**63)
    (work / 'invalid-locator.zip').write_bytes(invalid_locator)
    missing_record = bytearray(zip64)
    struct.pack_into('<QQ', missing_record, zip64.index(b'PK\x06\x06') + 24, 2, 2)
    (work / 'missing-record.zip').write_bytes(missing_record)
    damaged = bytearray((work / 'valid.ipa').read_bytes())
    damaged[damaged.rindex(b'PK\x01\x02')] = 0
    (work / 'damaged-header.zip').write_bytes(damaged)
    with zipfile.ZipFile(work / 'stored.zip', 'w') as archive:
        archive.writestr('file', b'five!')
    with zipfile.ZipFile(work / 'short-read.zip', 'w') as archive:
        archive.writestr('file', large)
    mismatch = bytearray((work / 'stored.zip').read_bytes())
    struct.pack_into('<I', mismatch, 18, 4)
    struct.pack_into('<I', mismatch, mismatch.index(b'PK\x01\x02') + 20, 4)
    (work / 'stored-mismatch.zip').write_bytes(mismatch)
    # Stored bytes are changed after ZIP creation to verify CRC rejection.
    with zipfile.ZipFile(work / 'crc.zip', 'w') as archive:
        archive.writestr('file', b'hello' + large)
    corrupt = (work / 'crc.zip').read_bytes().replace(b'hello', b'jello', 1)
    (work / 'crc.zip').write_bytes(corrupt)
    for name, paths in [('valid.tar', ['./', './Library/', './Library/file']),
                        ('bad.tar', ['./Library/file', '../sentinel'])]:
        with tarfile.open(work / name, 'w', format=tarfile.USTAR_FORMAT) as archive:
            for path in paths:
                entry = tarfile.TarInfo(path)
                if path.endswith('/'):
                    entry.type = tarfile.DIRTYPE
                    archive.addfile(entry)
                else:
                    entry.size = 5
                    archive.addfile(entry, io.BytesIO(b'hello'))
    (work / 'compressed.tar.gz').write_bytes(gzip.compress((work / 'valid.tar').read_bytes()))
    (work / 'compressed.tar.xz').write_bytes(lzma.compress((work / 'valid.tar').read_bytes()))
    def ar_fixture(name, member):
        header = f'{member:<16}{0:<12}{0:<6}{0:<6}{644:<8}{5:<10}`\n'.encode('ascii')
        (work / name).write_bytes(b'!<arch>\n' + header + b'hello\n')
    ar_fixture('valid.deb', 'data.tar')
    ar_fixture('bad.deb', '../sentinel')

    def symlink(name, target):
        info = zipfile.ZipInfo(name)
        info.create_system = 3
        info.external_attr = 0o120777 << 16
        return info, target.encode()

    zip_fixture('unicode.zip', [('./', b''), ('folder/\u0301leaf', b'utf8'), ('folder//./nested', b'normal'), ('folder/', b'')])
    zip_fixture('unicode-duplicate.zip', [('folder/\u0301leaf', b'a'), ('./folder//\u0301leaf', b'b')])
    framework_links = [symlink('F.framework/Versions/Current', 'A'),
                       symlink('F.framework/Headers', 'Versions/Current/Headers')]
    header = [('F.framework/Versions/A/Headers/h.h', b'header')]
    zip_fixture('links-first.zip', framework_links + header)
    zip_fixture('links-last.zip', header + framework_links)
    zip_fixture('parent-link.zip', [('sibling', b'ok'), symlink('inner/link', '../sibling')])
    zip_fixture('requires-dir.zip', [symlink('link', 'file/'), ('file', b'file')])
    zip_fixture('cycle.zip', [symlink('closing', 'first')])
    zip_fixture('depth.zip', [symlink('new-link', 'link0')])
    zip_fixture('forward-depth.zip', [symlink(f'link{i}', f'link{i+1}') for i in range(33)])
    zip_fixture('forward-file.zip', [symlink('first', 'later/child'), ('later', b'file')])
    zip_fixture('compressed-root.zip', [('./', b'')])
    root_stream = bytearray((work / 'compressed-root.zip').read_bytes())
    root_stream[30 + len('./')] = 7
    (work / 'invalid-compressed-root.zip').write_bytes(root_stream)
    root_crc = bytearray((work / 'compressed-root.zip').read_bytes())
    for offset in [14, root_crc.index(b'PK\x01\x02') + 16]:
        struct.pack_into('<I', root_crc, offset, 1)
    (work / 'bad-root-crc.zip').write_bytes(root_crc)
    zip_fixture('occupied.zip', [('dangling', b'file')])
    zip_fixture('reverse-alias.zip', [('folder/child/', b''), ('alias/child/', b'')])
    zip_fixture('normalization.zip', [('caf\u00e9/', b''), ('cafe\u0301/', b'')])
    zip_fixture('one-name.zip', [('q', b'encoded')])
    custom_name = bytearray((work/'one-name.zip').read_bytes())
    custom_name[30] = custom_name[custom_name.index(b'PK\x01\x02') + 46] = 0xe9
    (work/'encoding.zip').write_bytes(custom_name)
    zip_fixture('external-write.zip', [symlink('external', str(work)), ('external/sentinel', b'not written')])
    for mode in range(3):
        spelling = work / f'root-{mode}'
        zip_fixture(f'absolute-{mode}.zip', [('value', b'absolute'),
                    symlink('short', str(spelling / 'value')), symlink('physical', str(spelling.resolve() / 'value'))])
    zip_fixture('zero.zip', [])

    # Independently encode the four descriptor layouts, keeping the local and CD order different.
    def descriptor_zip(wide, signed, content):
        body = bytearray()
        records = []
        local = {}
        for name, data in [(b'drop', b'x'), (b'keep', content), (b'tail', b'y')]:
            offset = len(body)
            desc = name == b'keep'
            flags = 8 if desc else 0
            crc = zlib.crc32(data)
            size = len(data)
            local64 = desc and wide
            version = 45 if local64 else 20
            extra = struct.pack('<HHQQ', 1, 16, 0, 0) if local64 else b''
            raw = 0xffffffff if local64 else (0 if desc else size)
            body += struct.pack('<IHHHHHIIIHH', 0x04034b50, version, flags, 0, 0, 33,
                                0 if desc else crc, raw, raw, len(name), len(extra)) + name + extra + data
            if desc:
                if signed: body += b'PK\x07\x08'
                body += struct.pack('<IQQ' if wide else '<III', crc, size, size)
            local[name] = bytes(body[offset:])
            opaque = struct.pack('<HH', 0xbeef, len(name)) + name
            cd_offset = offset
            if name == b'tail':
                opaque += struct.pack('<HHQ', 1, 8, offset)
                cd_offset = 0xffffffff
            records.append(struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 0x0314, 45 if name == b'tail' else 20, flags, 0, 0, 33,
                                       crc, size, size, len(name), len(opaque), len(name), 0, 0, 0o100644 << 16, cd_offset)
                           + name + opaque + name)
        central = b''.join(reversed(records))
        comment = b'archive comment'
        end = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 3, 3, len(central), len(body), len(comment))
        return bytes(body + central + end + comment), local

    signature_crc_data = bytes.fromhex('ac0a7ad5')
    assert zlib.crc32(signature_crc_data) == 0x08074b50
    descriptor_files = {}
    for wide in range(2):
        for signed in range(2):
            for kind, content in [('empty', b''), ('crc', signature_crc_data)]:
                name = f'desc-{wide}-{signed}-{kind}'
                data, local = descriptor_zip(wide, signed, content)
                (work / (name + '.zip')).write_bytes(data)
                descriptor_files[name] = (content, local)

    clean = (work / 'desc-0-1-crc.zip').read_bytes()
    with zipfile.ZipFile(io.BytesIO(clean)) as archive:
        cd = archive.start_dir
        keep = archive.getinfo('keep').header_offset
    eocd = clean.index(b'PK\x05\x06', cd)
    comment = b'fixture: ' + struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 0, 0, 0, 0, 0)
    (work/'comment-signature.zip').write_bytes(clean[:eocd+20] + struct.pack('<H', len(comment)) + comment)
    last_cd = clean.rindex(b'PK\x01\x02')
    descriptor = keep + 30 + len('keep') + len(signature_crc_data)
    for name, changes in {
        'under-count': [(eocd+8, '<HH', (2, 2))],
        'cd-gap': [(eocd+8, '<HHI', (2, 2, last_cd-cd))],
        'local-crc': [(14, '<I', (0,))],
        'local-size': [(keep+18, '<I', (7,))],
        'local-flag': [(keep+6, '<H', (0,))],
        'option-flag': [(keep+6, '<H', (10,))],
        'overlap': [(18, '<II', (2, 2)), (last_cd+20, '<II', (2, 2))],
        'descriptor-crc': [(descriptor+4, '<I', (0,))],
        'descriptor-size': [(descriptor+8, '<I', (3,))],
        'descriptor-plain': [(descriptor+12, '<I', (3,))],
        'late-record': [(last_cd, '<I', (0,))]
    }.items():
        data = bytearray(clean)
        for index, fmt, fields in changes: struct.pack_into(fmt, data, index, *fields)
        (work / (name+'.zip')).write_bytes(data)
    sig = struct.pack('<IH', 0x05054b50, 3) + b'sig'
    signed_cd = bytearray(clean[:eocd] + sig + clean[eocd:])
    struct.pack_into('<I', signed_cd, eocd + len(sig) + 12, eocd-cd+len(sig))
    (work/'signed-cd.zip').write_bytes(signed_cd)
    (work/'trailing-signature.zip').write_bytes(clean[:eocd] + sig + clean[eocd:])

    # Compile source modules directly: no SwiftPM resolution, scripts, or network.
    for name in ['ZIPFoundation', 'BitByteData', 'SWCompression']:
        source_dir = (root / name if name == 'ZIPFoundation' else args.checkouts / name) / 'Sources'
        if name == 'ZIPFoundation':
            source_dir /= name
        sources = sorted(p for p in source_dir.rglob('*.swift') if 'swcomp' not in p.parts)
        subprocess.run(['swiftc', *optimization, *(['-enable-testing'] if name == 'ZIPFoundation' else []),
                        '-swift-version', '5', '-emit-library', '-emit-module',
                        '-module-name', name, '-I', str(work), '-L', str(work),
                        *(['-lBitByteData'] if name == 'SWCompression' else []),
                        *map(str, sources), '-o', str(work / f'lib{name}.dylib'),
                        '-emit-module-path', str(work / f'{name}.swiftmodule')], check=True)
    main = work / 'Check.swift'
    main.write_text(r'''
import Foundation
@testable import ZIPFoundation

enum TweakHandlerError: Error { case unsupportedFileExtension(String) }
final class CommitProgress: Progress, @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    override var isCancelled: Bool {
        let cancelled = super.isCancelled
        if totalUnitCount > 0 && completedUnitCount == totalUnitCount { ready.signal() }
        return cancelled
    }
}
@main struct Check {
    static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let sentinel = root.appendingPathComponent("sentinel")
        try await checkAppAdmission(in: root)
        do {
            try ArchiveExtraction.unzip(root.appendingPathComponent("requires-dir.zip"), to: root.appendingPathComponent("requires-dir"), policy: .userImport)
            assertionFailure("forward link ignored trailing slash")
        } catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOTDIR) {}
        try Data("untouched".utf8).write(to: sentinel)
        for path in ["", "/absolute", "../sentinel", "a/../../sentinel", "a\\b", "C:/file", "a\0b"] {
            do { try ArchiveExtraction.validatePath(path); assertionFailure("Accepted invalid name") }
            catch {}
        }
        // Extraction through a symlinked working-directory alias stays supported.
        let actualRoot = root.appendingPathComponent("actual-root")
        let aliasRoot = root.appendingPathComponent("alias-root")
        try fm.createDirectory(at: actualRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: aliasRoot, withDestinationURL: actualRoot)
        try ArchiveExtraction.unzip(root.appendingPathComponent("valid.ipa"), to: aliasRoot, policy: .userImport)
        assert(try Data(contentsOf: actualRoot.appendingPathComponent("Payload/Test.app/file")) == Data("hello".utf8))
        try fm.createSymbolicLink(at: actualRoot.appendingPathComponent("redirect"), withDestinationURL: root)
        do {
            _ = try ArchiveExtraction.destination(for: "redirect/new-file", in: actualRoot)
            assertionFailure("Accepted new file outside extraction root")
        } catch {}
        // A link introduced after preflight must still be rejected before writing.
        let changingRoot = root.appendingPathComponent("changing-root")
        try fm.createDirectory(at: changingRoot, withIntermediateDirectories: true)
        var rejectedNewLink = false
        do {
            try ArchiveExtraction.unzip(root.appendingPathComponent("existing-link.zip"), to: changingRoot, policy: .userImport, progress: { fraction in
                if fraction == 0 {
                    try! fm.createSymbolicLink(at: changingRoot.appendingPathComponent("redirect"), withDestinationURL: root)
                }
            })
        } catch { rejectedNewLink = true }
        assert(rejectedNewLink)
        assert(try Data(contentsOf: sentinel) == Data("untouched".utf8))
        let source = root.appendingPathComponent("link-target.zip")
        do {
            try ArchiveExtraction.unzip(source, to: actualRoot, policy: .userImport)
            assertionFailure("Published link through external directory")
        } catch Archive.ArchiveError.uncontainedSymlink {}
        assert((try? fm.destinationOfSymbolicLink(atPath: actualRoot.appendingPathComponent("link").path)) == nil)
        let folder = actualRoot.appendingPathComponent("folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: actualRoot.appendingPathComponent("alias"), withDestinationURL: folder)
        do {
            try ArchiveExtraction.unzip(root.appendingPathComponent("dir-alias.zip"), to: actualRoot, policy: .userImport)
            assertionFailure("Accepted directory alias collision")
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        for name in ["invalid-locator.zip", "missing-record.zip", "damaged-header.zip", "inconsistent-link.zip"] {
            let output = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
            do {
                try ArchiveExtraction.unzip(root.appendingPathComponent(name), to: output, policy: .userImport)
                assertionFailure("Accepted \(name)")
            } catch {}
            assert(try fm.contentsOfDirectory(atPath: output.path).isEmpty)
        }
        for name in ["long-link.zip", "stored-mismatch.zip"] {
            let invalid = try Archive(url: root.appendingPathComponent(name), accessMode: .read)
            do {
                try invalid.forEachEntry { entry in
                    _ = try invalid.extract(entry) { _ in fatalError("Consumed invalid entry from \(name)") }
                }
                assertionFailure("Accepted \(name)")
            } catch Archive.ArchiveError.invalidEntrySize {}
        }
        let shrinkingURL = root.appendingPathComponent("short-read.zip")
        let shrinking = try Archive(url: shrinkingURL, accessMode: .read)
        guard let stored = shrinking.makeIterator().next() else { fatalError("Missing stored fixture entry") }
        let file = try FileHandle(forWritingTo: shrinkingURL)
        try file.truncate(atOffset: 0)
        try file.close()
        do {
            _ = try shrinking.extract(stored, consumer: { _ in })
            assertionFailure("Accepted short read")
        } catch Data.DataError.unreadableFile {}
        for bufferSize in [16 * 1024, 256 * 1024, 512 * 1024, 1024 * 1024] {
        for useZlib in [false, true] {
        for name in ["zip64-central.zip", "compat-0-0.zip", "compat-0-1.zip", "compat-1-0.zip", "compat-1-1.zip", "empty.zip", "random.zip", "mixed.zip", "large.ipa", "valid.ipa", "valid.tipa", "backup.zip", "tweak.zip", "safe-link.zip"] {
            let output = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            var progress: [Double] = []
            var profile = ""
            try ArchiveExtraction.unzip(root.appendingPathComponent(name), to: output, bufferSize: bufferSize, useZlib: useZlib, policy: .userImport, availableCapacity: { .max }, profile: { profile = $0 }) { progress.append($0) }
            assert(profile.contains("decoder=\(useZlib ? "zlib" : "apple")"))
            assert(profile.contains("completed=true") && profile.contains("total="))
            assert(progress.first == 0 && progress.last == 1)
            assert(progress.count <= 102 && progress == progress.sorted())
            if name.hasPrefix("valid") {
                assert(try Data(contentsOf: output.appendingPathComponent("Payload/Test.app/file")) == Data("hello".utf8))
            }
            if name == "large.ipa" {
                let expected = Data((0..<(256 * 4097)).map { UInt8($0 % 256) })
                assert(try Data(contentsOf: output.appendingPathComponent("Payload/Test.app/file")) == expected)
            }
            if name == "safe-link.zip" {
                assert(try fm.destinationOfSymbolicLink(atPath: output.appendingPathComponent("link").path) == "folder/file")
            }
        }
        for name in ["bad.zip", "collision.zip", "duplicate.zip", "duplicate-dir.zip", "bad-link.zip", "existing-link.zip", "late-existing-link.zip", "crc.zip", "truncated.zip", "trailing.zip", "invalid-deflate.zip", "size-small.zip", "size-large.zip", "oversized.zip", "overflow-total.zip"] {
            let output = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            try Data("original".utf8).write(to: output.appendingPathComponent("input.zip"))
            if name == "existing-link.zip" || name == "late-existing-link.zip" {
                try fm.createSymbolicLink(at: output.appendingPathComponent("redirect"), withDestinationURL: root)
            }
            var rejected = false
            do { try ArchiveExtraction.unzip(root.appendingPathComponent(name), to: output, bufferSize: bufferSize, useZlib: useZlib, policy: .userImport, availableCapacity: { .max }) }
            catch { rejected = true }
            assert(rejected, "Accepted \(name)")
            assert(try Data(contentsOf: sentinel) == Data("untouched".utf8))
            assert(try Data(contentsOf: output.appendingPathComponent("input.zip")) == Data("original".utf8))
            if name == "bad.zip" { assert(!fm.fileExists(atPath: output.appendingPathComponent("Payload").path)) }
        }
        }
        // Separate archive handles may decode concurrently without sharing stream state.
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let output = root.appendingPathComponent(UUID().uuidString)
                    try fm.createDirectory(at: output, withIntermediateDirectories: true)
                    try ArchiveExtraction.unzip(root.appendingPathComponent("random.zip"), to: output, bufferSize: 256 * 1024, useZlib: true, policy: .userImport)
                }
            }
            try await group.waitForAll()
        }
        let archive = try Archive(url: root.appendingPathComponent("random.zip"), accessMode: .read)
        let entry = Array(archive)[0]
        var retainedChunks: [Data] = []
        let retainedCRC = try archive.extract(entry, bufferSize: 16 * 1024, useZlib: true, consumer: { retainedChunks.append($0) })
        assert(retainedCRC == entry.checksum)
        assert(retainedChunks.reduce(into: Data()) { $0.append($1) } == (try! Data(contentsOf: root.appendingPathComponent("fixture-data"))))
        let cancelled = Progress(totalUnitCount: 1)
        cancelled.cancel()
        var rejectedCancel = false
        do { _ = try archive.extract(entry, useZlib: true, progress: cancelled, consumer: { _ in fatalError("Consumed after cancellation") }) }
        catch Archive.ArchiveError.cancelledOperation { rejectedCancel = true }
        assert(rejectedCancel)
        enum SinkFailure: Error { case failed }
        var rejectedSink = false
        do { _ = try archive.extract(entry, useZlib: true, consumer: { _ in throw SinkFailure.failed }) }
        catch SinkFailure.failed { rejectedSink = true }
        assert(rejectedSink)
        assert(try archive.extract(entry, useZlib: true, consumer: { _ in }) == entry.checksum)
        try gates(root)
        if CommandLine.arguments.last == "optimized" {
            let start = DispatchTime.now().uptimeNanoseconds
            try fm.zipItem(at: root.appendingPathComponent("many"), to: root.appendingPathComponent("many.zip"), shouldKeepParent: false)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            print("zipItem: 2000 entries in \(elapsed)s")
            precondition(elapsed < 2, "zipItem exceeded 2 seconds: \(elapsed)")
        }
        for name in ["valid.tar", "bad.tar"] {
            var source = root.appendingPathComponent(name)
            let original = source
            let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
            var rejected = false
            do { try extractFile(at: &source) } catch { rejected = true }
            assert(rejected == (name == "bad.tar"))
            if rejected {
                assert(source == original)
                assert(try fm.contentsOfDirectory(atPath: root.path).sorted() == before)
            } else {
                assert(try Data(contentsOf: source.appendingPathComponent("Library/file")) == Data("hello".utf8))
            }
        }
        for name in ["compressed.tar.gz", "compressed.tar.xz"] {
            var source = root.appendingPathComponent(name)
            try extractFile(at: &source)
            try extractFile(at: &source)
            assert(try Data(contentsOf: source.appendingPathComponent("Library/file")) == Data("hello".utf8))
        }
        for name in ["valid.deb", "bad.deb"] {
            var rejected = false
            do { _ = try await AR(with: root.appendingPathComponent(name)).extract() }
            catch { rejected = true }
            assert(rejected == (name == "bad.deb"))
        }
        print("PASS: ZIP/TAR/DEB paths, relative symlink, external links, collisions, CRC, progress, and input preservation")
    }
    static func gates(_ root: URL) throws {
        let fm = FileManager.default
        func src(_ name: String) -> URL { root.appendingPathComponent(name + ".zip") }
        func fresh() -> URL { root.appendingPathComponent(UUID().uuidString) }
        func unpack(_ name: String, _ dir: URL, _ mode: Int) throws {
            if mode == 0 { try ArchiveExtraction.unzip(src(name), to: dir, policy: .userImport) }
            else { try fm.unzipItem(at: src(name), to: dir, progress: mode == 2 ? Progress(totalUnitCount: 0) : nil) }
        }
        func reject(_ message: String, _ body: () throws -> Void) {
            do { try body(); fatalError("Accepted \(message)") } catch {}
        }
        for mode in 0..<3 {
            let out = fresh()
            do { try unpack("unicode", out, mode) } catch { fatalError("Unicode extraction failed: \(error)") }
            assert(try Data(contentsOf: out.appendingPathComponent("folder/\u{301}leaf")) == Data("utf8".utf8))
            let dup = fresh()
            reject("lexical duplicate") { try unpack("unicode-duplicate", dup, mode) }
            assert(!fm.fileExists(atPath: dup.path))
            let short = root.appendingPathComponent("root-\(mode)")
            let physical = URL(fileURLWithPath: "/private" + short.path)
            try unpack("absolute-\(mode)", mode == 1 ? physical : short, mode)
            for link in ["short", "physical"] {
                assert(try Data(contentsOf: short.appendingPathComponent(link)) == Data("absolute".utf8))
            }
            for name in ["links-first", "links-last"] {
                let dest = fresh()
                do { try unpack(name, dest, mode) } catch { fatalError("Framework extraction failed (\(name)): \(error)") }
                let framework = dest.appendingPathComponent("F.framework")
                assert(try fm.destinationOfSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path) == "A")
                assert(try fm.destinationOfSymbolicLink(atPath: framework.appendingPathComponent("Headers").path) == "Versions/Current/Headers")
                assert(try Data(contentsOf: framework.appendingPathComponent("Headers/h.h")) == Data("header".utf8))
            }
        }
        let graph = fresh()
        let encoded = fresh()
        try fm.unzipItem(at: src("encoding"), to: encoded, pathEncoding: .isoLatin1)
        assert(try Data(contentsOf: encoded.appendingPathComponent("é")) == Data("encoded".utf8))
        try unpack("parent-link", graph, 0)
        assert(try Data(contentsOf: graph.appendingPathComponent("inner/link")) == Data("ok".utf8))
        try fm.createSymbolicLink(atPath: graph.appendingPathComponent("first").path, withDestinationPath: "closing")
        // A cycle must be rejected during validation, even before publication is possible.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: graph.path)
        do { try unpack("cycle", graph, 0); fatalError("Accepted proposed cycle") }
        catch Archive.ArchiveError.invalidEntryPath {}
        catch { fatalError("Cycle reached publication: \(error)") }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: graph.path)
        for i in 0..<Int(MAXSYMLINKS) {
            try fm.createSymbolicLink(atPath: graph.appendingPathComponent("link\(i)").path, withDestinationPath: "link\(i+1)")
        }
        reject("excessive symlink depth") { try unpack("depth", graph, 0) }
        let dangling = graph.appendingPathComponent("dangling")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "not-created")
        reject("occupied dangling leaf") { try unpack("occupied", graph, 0) }
        assert(try fm.destinationOfSymbolicLink(atPath: dangling.path) == "not-created")
        let probe = graph.appendingPathComponent("café")
        try fm.createDirectory(at: probe, withIntermediateDirectories: false)
        if fm.fileExists(atPath: graph.appendingPathComponent("cafe\u{301}").path) {
            reject("normalization alias") { try unpack("normalization", fresh(), 0) }
        } else { try unpack("normalization", fresh(), 0) }
        for name in ["dir-alias", "reverse-alias"] {
            let dest = fresh()
            try fm.createDirectory(at: dest.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: dest.appendingPathComponent("alias").path, withDestinationPath: "folder")
            reject("physical duplicate") { try unpack(name, dest, 1) }
        }
        reject("member through uncontained symlink") {
            try fm.unzipItem(at: src("external-write"), to: graph, allowUncontainedSymlinks: true)
        }
        assert(try fm.destinationOfSymbolicLink(atPath: graph.appendingPathComponent("external").path) == root.path)
        assert(try Data(contentsOf: root.appendingPathComponent("sentinel")) == Data("untouched".utf8))
        try unpack("zero", fresh(), 0)
        for name in ["comment-signature", "signed-cd", "trailing-signature"] {
            let dest = fresh()
            try unpack(name, dest, 1)
            assert(try Data(contentsOf: dest.appendingPathComponent("tail")) == Data("y".utf8))
        }
        for name in ["under-count", "cd-gap", "local-crc", "local-size", "local-flag", "option-flag", "overlap", "descriptor-crc", "descriptor-size", "descriptor-plain", "late-record"] {
            let out = fresh()
            reject(name) { try fm.unzipItem(at: src(name), to: out, skipCRC32: true) }
            assert(!fm.fileExists(atPath: out.path))
        }
        func contents(_ archive: Archive, _ entry: Entry) throws -> Data {
            var bytes = Data()
            let crc = try archive.extract(entry, consumer: { bytes.append($0) })
            assert(crc == entry.checksum)
            return bytes
        }
        for name in ["forward-depth", "forward-file", "invalid-compressed-root"] {
            reject(name) { try unpack(name, fresh(), 0) }
        }
        try unpack("compressed-root", fresh(), 0)
        do { try unpack("bad-root-crc", fresh(), 1); fatalError("Accepted root CRC mismatch") }
        catch Archive.ArchiveError.invalidCRC32 {}

        let changed = fresh()
        let file = changed.appendingPathComponent("Payload/Test.app/file"), held = changed.appendingPathComponent("held")
        let marker = Data("replacement".utf8)
        let limited = fresh()
        let original = try Data(contentsOf: src("desc-0-1-crc"))
        try original.write(to: limited)
        let writer = try Archive(url: limited, accessMode: .update)
        enum Fault: Error { case failedWrite }
        do {
            try writer.addEntry(with: "write-error", type: .file, uncompressedSize: Int64(8192), bufferSize: 4096) { offset, n in
                if offset == 0 { return Data(repeating: 1, count: n) }
                let stream = writer.archiveFile, fd = fileno(stream)
                precondition(fflush(stream) == 0 && ftello(stream) > original.count)
                let saved = dup(fd), readOnly = open(limited.path, O_RDONLY)
                precondition(saved >= 0 && readOnly >= 0 && dup2(readOnly, fd) == fd)
                defer { precondition(dup2(saved, fd) == fd); close(saved); close(readOnly) }
                _ = fputc(1, stream)
                _ = fflush(stream)
                precondition(ferror(stream) != 0, "Write fault did not set stream error indicator")
                throw Fault.failedWrite
            }
            fatalError("Committed after stream write error")
        } catch Fault.failedWrite {}
        assert(try Data(contentsOf: limited) == original, "Failed append did not restore original bytes and length")
        let recovered = try Archive(url: limited, accessMode: .read)
        assert(try contents(recovered, recovered["tail"]!) == Data("y".utf8))

        func append(_ name: String, to archive: Archive) throws {
            let bytes = Data(name.utf8)
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(bytes.count)) { _, _ in bytes }
        }
        let interleaved = src("interleaved")
        try original.write(to: interleaved)
        let a = try Archive(url: interleaved, accessMode: .update)
        let b = try Archive(url: interleaved, accessMode: .update)
        try append("first", to: a)
        let stale = a["first"]!
        try append("peer", to: b)
        let observer = open(interleaved.path, O_RDONLY)
        precondition(observer >= 0)
        defer { close(observer) }
        try a.addEntry(with: "last", type: .file, uncompressedSize: Int64(4)) { _, _ in
            precondition(flock(observer, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK, "Append did not hold inode lock")
            return Data("last".utf8)
        }
        assert(a.map(\.path) == ["tail", "keep", "drop", "first", "peer", "last"], "Append lost a peer's entry")
        reject("entry from previous disk revision") { _ = try a.extract(stale, consumer: { _ in fatalError("Read stale entry") }) }

        let contested = src("peer-during-remove")
        try original.write(to: contested)
        let removing = try Archive(url: contested, accessMode: .update), victim = removing["drop"]!
        let appending = try Archive(url: contested, accessMode: .update)
        let peerFD = fileno(appending.archiveFile)
        precondition(flock(peerFD, LOCK_EX) == 0)
        let copying = CommitProgress(), finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try removing.remove(victim, progress: copying)
                fatalError("Removal overwrote a peer append")
            } catch Archive.ArchiveError.unwritableArchive {} catch { fatalError("Unexpected remove error: \(error)") }
            finished.signal()
        }
        precondition(copying.ready.wait(timeout: .now() + 5) == .success, "Removal did not finish copying")
        try append("peer", to: appending)
        precondition(flock(peerFD, LOCK_UN) == 0)
        precondition(finished.wait(timeout: .now() + 5) == .success, "Removal did not finish")

        let changedInPlace = fresh()
        let sameSize = try Archive(url: changedInPlace, accessMode: .create)
        try append("first", to: sameSize)
        let oldEntry = sameSize["first"]!
        let attributes = try fm.attributesOfItem(atPath: changedInPlace.path)
        let other = try Archive(accessMode: .create)
        try append("other", to: other)
        let inodeWriter = try FileHandle(forWritingTo: changedInPlace)
        try inodeWriter.write(contentsOf: other.data!)
        try inodeWriter.close()
        precondition(NSNumber(value: other.data!.count) == attributes[.size] as? NSNumber)
        try fm.setAttributes([.modificationDate: (attributes[.modificationDate] as! Date).addingTimeInterval(2)], ofItemAtPath: changedInPlace.path)
        try append("new", to: sameSize)
        assert(sameSize.map(\.path) == ["other", "new"])
        reject("entry after same-size rewrite") { _ = try sameSize.extract(oldEntry, consumer: { _ in fatalError("Ignored same-size rewrite") }) }

        let replacing = try Archive(url: changedInPlace, accessMode: .update)
        try replacing.remove(replacing["other"]!)
        let committed = try Data(contentsOf: changedInPlace)
        do {
            try append("orphan", to: sameSize)
            fatalError("Appended to replaced inode")
        } catch Archive.ArchiveError.unwritableArchive {}
        assert(try Data(contentsOf: changedInPlace) == committed)
        assert(replacing.map(\.path) == ["new"])

        let shared = fresh()
        try original.write(to: shared)
        let lock = open(shared.path, O_RDONLY)
        precondition(lock >= 0 && flock(lock, LOCK_EX) == 0)
        defer { close(lock) }
        let group = DispatchGroup()
        var transactions = [(String, CommitProgress, URL)]()
        for name in ["tail", "keep", "drop"] {
            let a = try Archive(url: shared, accessMode: .update), entry = a[name]!
            let progress = CommitProgress(), committed = fresh()
            transactions.append((name, progress, committed))
            DispatchQueue.global().async(group: group) {
                do {
                    try a.remove(entry, progress: progress)
                    precondition(name != "drop", "Cancelled remove committed after acquiring lock")
                    try Data().write(to: committed)
                } catch Archive.ArchiveError.cancelledOperation where name == "drop" {}
                catch Archive.ArchiveError.unwritableArchive where name != "drop" {}
                catch { fatalError("Unexpected remove error for \(name): \(error)") }
            }
        }
        for (_, progress, _) in transactions {
            precondition(progress.ready.wait(timeout: .now() + 5) == .success, "Rewrite did not reach commit")
        }
        precondition(group.wait(timeout: .now() + 0.25) == .timedOut, "Rewrites ignored the held inode lock")
        assert(try Data(contentsOf: shared) == original, "Rewrite committed through held inode lock")
        transactions[2].1.cancel()
        precondition(flock(lock, LOCK_UN) == 0)
        precondition(group.wait(timeout: .now() + 5) == .success, "Rewrites remained blocked")
        let winners = transactions.filter { fm.fileExists(atPath: $0.2.path) }
        precondition(winners.count == 1, "Expected exactly one committed removal")
        let survivor = try Archive(url: shared, accessMode: .read)
        assert(survivor.map(\.path) == ["tail", "keep", "drop"].filter { $0 != winners[0].0 })
        reject("changed output identity") {
            try ArchiveExtraction.unzip(root.appendingPathComponent("large.ipa"), to: changed, policy: .userImport, checkpoint: {
                if fm.fileExists(atPath: file.path), !fm.fileExists(atPath: held.path) {
                    try fm.moveItem(at: file, to: held)
                    try marker.write(to: file)
                }
            })
        }
        assert(try Data(contentsOf: file) == marker)
        assert(try Data(contentsOf: held) == Data((0..<(256 * 4097)).map { UInt8($0 % 256) }))

        let swapped = fresh(), originalParent = fresh()
        let parent = swapped.appendingPathComponent("Payload/Test.app")
        let leaf = parent.appendingPathComponent("file")
        do {
            try ArchiveExtraction.unzip(root.appendingPathComponent("large.ipa"), to: swapped, policy: .userImport, checkpoint: {
                if fm.fileExists(atPath: leaf.path), !fm.fileExists(atPath: originalParent.path) {
                    try fm.moveItem(at: parent, to: originalParent)
                    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
                    try marker.write(to: leaf)
                }
            })
            fatalError("Accepted replaced parent directory")
        } catch Archive.ArchiveError.invalidEntryPath {}
        assert(try Data(contentsOf: leaf) == marker)

        for alias in [false, true] {
            let original = try Data(contentsOf: src("desc-0-1-crc")), target = fresh(), source = fresh()
            try original.write(to: alias ? source : target)
            if alias { try fm.createSymbolicLink(at: target, withDestinationURL: source) }
            let archive = try Archive(url: target, accessMode: .update)
            let entry = archive["tail"]!
            if !alias {
                try fm.moveItem(at: target, to: source)
                try marker.write(to: target)
            }
            reject("changed replacement target") { try archive.remove(entry) }
            if alias { assert(try fm.destinationOfSymbolicLink(atPath: target.path) == source.path) }
            else { assert(try Data(contentsOf: target) == marker) }
            assert(try Data(contentsOf: source) == original)
            assert(try contents(archive, entry) == Data("y".utf8))
        }
        for memory in [false, true] {
            let disk = fresh()
            func openFixture(_ name: String) throws -> (Archive, Data) {
                let input = try Data(contentsOf: src(name))
                if memory { return (try Archive(data: input, accessMode: .update), input) }
                try input.write(to: disk)
                return (try Archive(url: disk, accessMode: .update), input)
            }
            func snapshot(_ a: Archive) throws -> Data { try memory ? a.data! : Data(contentsOf: disk) }
            let (full, fullBefore) = try openFixture("full-count")
            do {
                try full.addEntry(with: "extra", type: .file, uncompressedSize: Int64(1)) { _, _ in
                    fatalError("Started append with overflowing ZIP64 entry count")
                }
                fatalError("Accepted overflowing ZIP64 entry count")
            } catch Archive.ArchiveError.invalidCentralDirectoryEntryCount {}
            assert(try snapshot(full) == fullBefore)
            let (a, before) = try openFixture("desc-0-1-crc")
            do {
                try a.addEntry(with: "bad/", type: .directory, uncompressedSize: Int64(10)) { _, _ in
                    fatalError("Started nonempty directory append")
                }
                fatalError("Accepted nonempty directory")
            } catch Archive.ArchiveError.invalidEntrySize {}
            assert(try snapshot(a) == before)
            let cancel = Progress(totalUnitCount: 0)
            do {
                try a.addEntry(with: "cancelled", type: .file, uncompressedSize: Int64(8192), bufferSize: 4096, progress: cancel) { offset, n in
                    if offset + Int64(n) == 8192 { cancel.cancel() }
                    return Data(repeating: 42, count: n)
                }
                fatalError("Committed cancelled append")
            } catch Archive.ArchiveError.cancelledOperation {}
            let rolledBack = try snapshot(a)
            assert(rolledBack == before, "Cancelled append changed original bytes")
            let reopened = try memory ? Archive(data: rolledBack, accessMode: .read) : Archive(url: disk, accessMode: .read)
            var paths = [String]()
            try reopened.forEachEntry { paths.append($0.path) }
            assert(paths == ["tail", "keep", "drop"])
            try a.addEntry(with: "added", type: .file, uncompressedSize: Int64(1)) { _, _ in Data([42]) }
            assert(try contents(a, a["added"]!) == Data([42]))
            let foreignArchive = try Archive(data: rolledBack, accessMode: .read)
            let stale = a["keep"]!, foreign = foreignArchive["tail"]!
            try a.remove(a["drop"]!)
            for invalid in [stale, foreign] {
                reject("non-owned stream") { _ = try a.extract(invalid, consumer: { _ in fatalError("Read non-owned entry") }) }
                let dest = fresh()
                reject("non-owned output") { _ = try a.extract(invalid, to: dest.appendingPathComponent("file")) }
                assert(!fm.fileExists(atPath: dest.path))
            }
            for name in ["signed-cd", "trailing-signature", "late-record", "overlap", "extended-sector"] {
                let (archive, original) = try openFixture(name)
                let held = name == "signed-cd" ? archive["tail"]! : nil
                reject("append \(name)") {
                    try archive.addEntry(with: "extra", type: .file, uncompressedSize: Int64(1)) { _, _ in
                        fatalError("Started append to \(name)")
                    }
                }
                assert(try snapshot(archive) == original)
                if let held {
                    do {
                        let payload = try contents(archive, held)
                        assert(payload == Data("y".utf8))
                    }
                    catch { fatalError("Refused first append invalidated existing entry: \(error)") }
                }
                if name == "extended-sector" {
                    let entry = archive["file-0"]!
                    assert(try contents(archive, entry) == Data())
                    reject("remove extensible sector") { try archive.remove(entry) }
                    assert(try snapshot(archive) == original)
                    assert(try contents(archive, entry) == Data())
                }
            }
        }
        for wide in 0...1 {
            for signed in 0...1 {
                for kind in ["empty", "crc"] {
                    let name = "desc-\(wide)-\(signed)-\(kind)"
                    let data = try Data(contentsOf: src(name))
                    for memory in [false, true] {
                        let output = src(name + "-disk")
                        let archive: Archive
                        if memory { archive = try Archive(data: data, accessMode: .update) }
                        else {
                            try data.write(to: output)
                            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                            archive = try Archive(url: output, accessMode: .update)
                        }
                        var order = [String]()
                        try archive.forEachEntry { entry in
                            order.append(entry.path)
                            let bytes = try contents(archive, entry)
                            if entry.path == "keep" {
                                let expected = kind == "empty" ? Data() : Data([0xac, 0x0a, 0x7a, 0xd5])
                                assert(bytes == expected && entry.uncompressedSize == expected.count && entry.compressedSize == expected.count)
                                assert(entry.checksum == (kind == "empty" ? 0 : 0x08074b50))
                            }
                        }
                        assert(order == ["tail", "keep", "drop"])
                        do { try archive.remove(archive["drop"]!) } catch { fatalError("Valid descriptor rewrite failed for \(name): \(error)") }
                        assert(archive["drop"] == nil && (try! contents(archive, archive["tail"]!)) == Data("y".utf8))
                        if memory { try archive.data!.write(to: src(name + "-memory")) }
                    }
                }
            }
        }
        for memory in [false, true] {
            let invalidDirectories = ["late-record", "signed-cd", "trailing-signature", "option-flag", "overlap"]
            for reason in invalidDirectories + ["cancelled", "nonmember", "replacement"] where !(memory && reason == "replacement") {
                let fixture = invalidDirectories.contains(reason) ? reason : "desc-0-1-crc"
                let original = try Data(contentsOf: src(fixture)), output = fresh()
                let archive: Archive
                if memory { archive = try Archive(data: original, accessMode: .update) }
                else { try original.write(to: output); archive = try Archive(url: output, accessMode: .update) }
                let entry = archive["tail"]!
                let foreign = try Archive(data: original, accessMode: .read)["tail"]!
                let p = Progress(totalUnitCount: 1)
                if reason == "cancelled" { p.cancel() }
                if reason == "replacement" {
                    guard chflags(output.path, UInt32(UF_IMMUTABLE)) == 0 else { fatalError("Could not protect replacement fixture") }
                }
                defer { if reason == "replacement" { precondition(chflags(output.path, 0) == 0) } }
                reject("rewrite \(reason)") { try archive.remove(reason == "nonmember" ? foreign : entry, progress: p) }
                let after = try memory ? archive.data! : Data(contentsOf: output)
                assert(after == original && (try! contents(archive, archive["tail"]!)) == Data("y".utf8))
            }
        }
    }
}
'''.replace('assert(try ', 'assert(try! '))
    production = ['ImportVerification.swift', 'Handlers/ArchiveExtraction.swift', 'ARDecompression/Decompression.swift',
                  'ARDecompression/AR.swift', 'ARDecompression/Models/ARFileModel.swift']
    binary = work / 'check'
    flow = work / 'Import.swift'
    share = declaration((root / 'RyukSign/RyukSignApp.swift').read_text(), 'if ext == "ipa" || ext == "tipa"')
    manager = (root / 'RyukSign/Backend/Observable/DownloadManager.swift').read_text()
    model = (root / 'RyukSign/Backend/Observable/Download.swift').read_text()
    handler = (root / 'RyukSign/Utilities/Handlers/AppFileHandler.swift').read_text()
    flow.write_text('import Foundation\nimport OSLog\nimport ZIPFoundation\n' + declaration(handler, 'final class AppFileHandler:') +
        '\n' + declaration(handler, 'struct ImportError:') + '\nenum FR {\n@discardableResult ' + declaration(
        (root / 'RyukSign/Utilities/FR.swift').read_text(), 'static func handlePackageFile(') + '\n' +
        declaration((root / 'RyukSign/Utilities/FR.swift').read_text(), 'private static func _importPackage(') + '\n}\n'
        + 'func shareIPA(_ url: URL) { let ext = url.pathExtension.lowercased()\n' + share + '\n}'
        + '\nextension DownloadManager {\n' + declaration(manager,'func startArchive(') + '\n' + declaration(manager,'func cancelDownload(')
        + '\n}\nextension Download {\n' + declaration(model,'func removeStagedFiles(') + '\n}')
    subprocess.run(['swiftc', *optimization, '-assert-config', 'Debug', '-swift-version', '5', '-parse-as-library', '-I', str(work), '-L', str(work),
                    '-lZIPFoundation', '-lSWCompression', '-lBitByteData',
                    '-Xlinker', '-rpath', '-Xlinker', str(work),
                    *(str(root / 'RyukSign/Utilities' / p) for p in production),
                    str(root / 'tests/import_archive_support.swift'),
                    str(main), str(flow), '-o', str(binary)], check=True)
    if optimized:
        many = work / 'many'
        many.mkdir()
        for index in range(2000):
            (many / str(index)).write_bytes(str(index).encode())
    subprocess.run([str(binary), str(work), 'optimized' if optimized else 'debug'], check=True, timeout=60,
                   env=dict(os.environ, TMPDIR=str(work)))
    with zipfile.ZipFile(work / 'interleaved.zip') as archive:
        assert archive.namelist() == ['tail', 'keep', 'drop', 'first', 'peer', 'last'] and archive.testzip() is None
        for name in ['first', 'peer', 'last']:
            assert archive.read(name) == name.encode()
    with zipfile.ZipFile(work / 'peer-during-remove.zip') as archive:
        assert archive.namelist() == ['tail', 'keep', 'drop', 'peer'] and archive.testzip() is None
        assert archive.read('peer') == b'peer'
    if optimized:
        with zipfile.ZipFile(work / 'many.zip') as archive:
            assert set(archive.namelist()) == {str(i) for i in range(2000)} and archive.testzip() is None
    for name, (content, local) in descriptor_files.items():
        for backing in ['disk', 'memory']:
            path = work / f'{name}-{backing}.zip'
            if backing == 'disk': assert path.stat().st_mode & 0o777 == 0o600
            with zipfile.ZipFile(path) as archive:
                assert archive.namelist() == ['tail', 'keep'] and archive.testzip() is None
                assert archive.comment == b'archive comment'
                assert archive.read('keep') == content and archive.read('tail') == b'y'
                for entry in archive.infolist():
                    key = entry.filename.encode()
                    extra = struct.pack('<HH', 0xbeef, len(key)) + key
                    if key == b'tail': extra += struct.pack('<HHQ', 1, 8, len(local[b'keep']))
                    assert entry.comment == key and entry.extra == extra
                    assert entry.extract_version == (45 if key == b'tail' else 20) and entry.external_attr == 0o100644 << 16
                assert path.read_bytes()[:archive.start_dir] == local[b'keep'] + local[b'tail'], 'changed local record extent'

for optimized in (False, True):
    with tempfile.TemporaryDirectory(prefix='ryuksign-archive-check-', dir='/var/tmp') as temporary:
        verify(Path(temporary), optimized)
