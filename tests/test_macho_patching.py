"""Bounded native patcher checks with disposable synthetic binaries and sanitizers."""
from pathlib import Path
import os
import re
import struct
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
def thin(commands=None, subtype=2, count=1, size=None):
    if commands is None:
        commands = struct.pack('<6I', 0x32, 24, 2, 0x100000, 0x110000, 0)
    return struct.pack('<8I', 0xfeedfacf, 0x100000c, subtype, 6, count,
                       len(commands) if size is None else size, 0, 0) + commands

def fat(slices, endian='>', cpu=0x100000c, subtype=2):
    offset = 8 + 20 * len(slices)
    table = struct.pack(endian + '2I', 0xcafebabe, len(slices))
    payload = b''
    for i, data in enumerate(slices):
        sub = subtype if isinstance(subtype, int) else subtype[i]
        table += struct.pack(endian + '5I', cpu, sub, offset, len(data), 0)
        payload += data
        offset += len(data)
    return table + payload

with tempfile.TemporaryDirectory(prefix='ryuksign-macho-check-') as temporary:
    work = Path(temporary)
    driver = work / 'Check.m'
    driver.write_text('''#import "MachOUtils.h"
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argv[1][0] == 'n') {
            LCMachOEncryptionStatus status;
            NSArray<NSString *> *names = LCMachOArchitecturesAtPath(argv[2], &status);
            printf("%ld %s\\n", (long)status, names ? [names componentsJoinedByString:@","].UTF8String : "invalid");
            return 0;
        }
        if (argv[1][0] == 'e') {
            printf("%ld\\n", (long)LCMachOEncryptionStatusAtPath(argv[2]));
            return 0;
        }
        if (argv[1][0] == 'd') {
            puts(LCPatchMachOForIPhoneDuo(argv[2]).UTF8String);
            return 0;
        }
        NSString *error = argv[1][0] == 's' ? LCPatchMachOForSDK26(argv[2]) : LCPatchMachOFixupARM64eSlice(argv[2]);
        if (error) { fprintf(stderr, "%s\\n", error.UTF8String); return 1; }
        return 0;
    }
}
''')
    binary = work / 'check'
    source_dir = root / 'RyukSign/Utilities/MachO'
    classified = set(re.findall(r'\bcase (LC_\w+):', (source_dir / 'MachOUtils.m').read_text()))
    for platform in ['iphoneos', 'macosx']:
        sdk = Path(subprocess.check_output(['xcrun', '--sdk', platform, '--show-sdk-path'], text=True).strip())
        commands = set(re.findall(r'^#define\s+(LC_\w+)\s', (sdk / 'usr/include/mach-o/loader.h').read_text(), re.M))
        assert not (commands - {'LC_REQ_DYLD'} - classified), commands - classified
    subprocess.run(['xcrun', '--sdk', 'macosx', 'clang', '-fmodules', '-fobjc-arc', '-g',
                    '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
                    '-fmodules-cache-path=' + str(work / 'modules'),
                    '-framework', 'Foundation', '-I', str(source_dir),
                    str(source_dir / 'MachOUtils.m'), str(driver), '-o', str(binary)], check=True)
    env = dict(os.environ, ASAN_OPTIONS='detect_leaks=0')
    def probe(path, expected):
        result = subprocess.run([binary, 'encryption', path], env=env, capture_output=True, check=True)
        assert result.stdout.strip() == str(expected).encode(), (path.name, result.stdout, expected)
        assert b'Sanitizer' not in result.stderr and b'runtime error:' not in result.stderr

    def encryption_fixture(name, data, expected, mode=0o755):
        path = work / name
        path.write_bytes(data)
        path.chmod(mode)
        probe(path, expected)
        assert path.read_bytes() == data and path.stat().st_mode & 0o777 == mode

    def with_command(bits, endian, cmd):
        wide = bits == 64
        return struct.pack(endian + ('8I' if wide else '7I'), 0xfeedfacf if wide else 0xfeedface,
                           0x100000c if wide else 12, 0, 2, 1, len(cmd), 0, *([0] if wide else [])) + cmd

    def encrypted_thin(bits, endian, cryptid, offset=0, length=0):
        wide = bits == 64
        cmd = struct.pack(endian + ('6I' if wide else '5I'), 0x2c if wide else 0x21,
                          24 if wide else 20, offset, length, cryptid, *([0] if wide else []))
        return with_command(bits, endian, cmd)

    clear, encrypted = (encrypted_thin(64, '<', value) for value in (0, 1))
    for first in (clear, encrypted):
        encryption_fixture('later-malformed-' + str(first[-8]), fat([first, b'bad'], subtype=0), -1)
    for bits in (32, 64):
        for endian in ('<', '>'):
            for value in (0, 1):
                encryption_fixture(f'thin-{bits}-{endian}-{value}', encrypted_thin(bits, endian, value), value, 0o444)
    encryption_fixture('no-command', thin(b'', count=0), 0)
    variants = (0, 0x80000000)
    encryption_fixture('mixed', fat([clear, encrypted], subtype=variants), 1)
    encryption_fixture('all-clear', fat([clear, clear], '<', subtype=variants), 0)
    encryption_fixture('wrong-subtype', fat([clear], subtype=2), -1)
    encryption_fixture('wrong-cpu', fat([clear], cpu=7, subtype=0), -1)
    encryption_fixture('capability-bits', fat([encrypted_thin(64, '>', 0)], subtype=0x80000000), 0)
    encryption_fixture('cross-slice-encryption', fat([encrypted_thin(64, '<', 1, 56, 1), clear], subtype=variants), -1)
    for bits, endian, cmd, fixed, section in [(32, '>', 1, 56, 68), (64, '<', 0x19, 72, 80)]:
        encryption_fixture(f'range-fits-{bits}', encrypted_thin(bits, endian, 1, 8, 4), 1)
        encryption_fixture(f'range-outside-{bits}', encrypted_thin(bits, endian, 0, 7, 0xffffffff), -1)
        encryption_fixture(f'short-segment-{bits}', with_command(bits, endian, struct.pack(endian + '2I', cmd, 8)), -1)
        for section_bytes, status in [(0, -1), (section, 0)]:
            segment = bytearray(fixed + section_bytes)
            struct.pack_into(endian + '2I', segment, 0, cmd, len(segment))
            struct.pack_into(endian + 'I', segment, fixed - 8, 1)
            encryption_fixture(f'section-table-{bits}-{section_bytes}', with_command(bits, endian, segment), status)
    for endian in ('<', '>'):
        wide = struct.pack(endian + '4I2Q2I', 0xcafebabf, 1, 0x100000c, 0, 40, len(encrypted), 0, 0)
        encryption_fixture('fat64-' + endian, wide + encrypted, 1)
    encryption_fixture('later-command', thin(encrypted[32:] + struct.pack('<2I', 1, 0), count=2), -1)
    encryption_fixture('unconsumed-command', thin(encrypted[32:], count=0), -1)
    for cmd in (0x21, 0x2c):
        encryption_fixture('truncated-command-' + str(cmd), thin(struct.pack('<2I', cmd, 8)), -1)
    probe(work / 'absent', -1)
    probe(work, -1)
    def run(data, mode, expected=None):
        target = work / 'fixture'
        target.write_bytes(data)
        target.chmod(0o755)
        result = subprocess.run([str(binary), mode, str(target)], env=env, capture_output=True)
        assert result.returncode == (1 if expected is None else 0), result.stderr.decode()
        assert b'Sanitizer' not in result.stderr and b'runtime error:' not in result.stderr, result.stderr
        assert target.read_bytes() == (data if expected is None else expected)
        assert target.stat().st_mode & 0o777 == 0o755
        return result.stdout

    valid = thin()
    patched = bytearray(valid)
    struct.pack_into('<I', patched, 32 + 16, 0x1a0000)
    run(valid, 'sdk', bytes(patched))
    # The legacy version-min command stores the SDK after the minimum OS.
    def legacy(sdk):
        return thin(struct.pack('<4I', 0x25, 16, 0x0c0000, sdk))
    run(legacy(0x110000), 'sdk', legacy(0x1a0000))
    newer = thin(struct.pack('<6I', 0x32, 24, 2, 0x100000, 0x1c0000, 0))
    duo = fat([legacy(0x110000), newer], subtype=(2, 0x01000002))
    expected_duo = fat([legacy(0x1b0100), newer], subtype=(2, 0x01000002))
    run(duo, 'duo', expected_duo)
    # Duo returns a diagnostic string, not a nullable error; no slice may change on failure.
    broken = fat([legacy(0x110000), thin(struct.pack('<2I', 0x25, 8))], subtype=(2, 0x01000002))
    assert b'Invalid load command' in run(broken, 'duo', broken)
    run(valid, 'arm', valid)  # Thin binaries are not ARM64e slice-fix targets.
    no_build = thin(b'', count=0)
    run(no_build, 'sdk', no_build)
    run(no_build, 'arm', no_build)
    for endian in ['>', '<']:
        universal = fat([valid, thin(subtype=0x01000002)], endian, subtype=(2, 0x01000002))
        sdk = bytearray(universal)
        arm = bytearray(universal)
        for index in range(2):
            offset = 48 + index * len(valid)
            struct.pack_into('<I', sdk, offset + 32 + 16, 0x1a0000)
            if index == 0:
                struct.pack_into('<I', arm, offset + 8, 0x80000002)
                struct.pack_into(endian + 'I', arm, 8 + index * 20 + 4, 0x80000002)
        run(universal, 'sdk', bytes(sdk))
        run(universal, 'arm', bytes(arm))
        run(bytes(arm), 'arm', bytes(arm))  # Idempotent.

    def words(*values):
        return struct.pack('<' + 'I' * len(values), *values)

    def family(name, good, bad):
        encryption_fixture(name + '-valid', thin(good), 0)
        encryption_fixture(name + '-invalid', thin(bad), -1)

    uuid = words(0x1b, 24) + bytes(16)
    bad_uuid = words(0x1b, 8)
    family('uuid', uuid, bad_uuid)
    family('checksum-padding', words(0x17, 16, 0x1234, 0), words(0x17, 16, 0x1234, 1))
    encryption_fixture('shortened-rpath', thin(words(0x8000001c, 16, 12) + b'x\0zz'), 0)
    for flag in (0, 1):
        first = thin(valid[32:] + encrypted_thin(64, '<', flag)[32:], count=2)
        later_uuid = fat([first, thin(bad_uuid, subtype=0)], subtype=(2, 0))
        encryption_fixture('uuid-in-second-' + str(flag), later_uuid, -1)
        run(later_uuid, 'sdk')
        run(later_uuid, 'arm')
    run(thin(valid[32:] + bad_uuid, count=2), 'sdk')
    for cmd, length in [(0x17, 16), (0x2a, 16), (0x24, 16), (0x25, 16), (0x2f, 16), (0x30, 16), (0x1a, 72)]:
        family(f'fixed-{cmd}', words(cmd, length) + bytes(length - 8), words(cmd, 8))
    family('entry', words(0x80000028, 24, 55, 0, 0xffffffff, 0xffffffff), words(0x80000028, 24, 56, 0, 0, 0))
    for cmd, prefix in [(0xc, 24), (0xd, 24), (0x80000018, 24), (0x8000001f, 24), (0x20, 24),
                        (0x80000023, 24), (6, 20), (7, 20), (9, 16), (0xe, 12), (0xf, 12),
                        (0x27, 12), (0x12, 12), (0x13, 12), (0x14, 12), (0x15, 12), (0x8000001c, 12), (0x39, 12)]:
        n = (prefix + 8) // 8 * 8
        string = words(cmd, n, n - 2) + bytes(n - 14) + b'x\0'
        family(f'string-{cmd}', string, string[:-1] + b'x')
        encryption_fixture(f'cross-command-string-{cmd}', thin(string[:-1] + b'x' + uuid, count=2), -1)
    modern = words(0xc, 32, 28, 0x1a741800, 0, 0, 1) + b'lib\0'
    family('modern-dylib', modern, modern[:-1] + b'X')
    encryption_fixture('legacy-timestamp', thin(words(0xc, 32, 24, 0x1a741800, 0, 0) + b'library\0'), 0)
    fileset = words(0x80000035, 40, 0xffffffff, 0, 72, 0, 32, 0) + b'part\0\0\0\0'
    encryption_fixture('fileset-entry', thin(fileset) + thin(b'', count=0), 0)
    encryption_fixture('fileset-truncated-header', thin(fileset) + valid[:4], -1)
    family('bitmap', words(0x10, 24, 20, 16, 22) + b'x\0\xff\xff',
           words(0x10, 24, 20, 17, 22) + b'x\0\xff\xff')
    family('options', words(0x2d, 16, 2) + b'a\0b\0', words(0x2d, 16, 3) + b'a\0b\0')
    family('ident', words(8, 16) + b'abc\0def\0', words(8, 16) + b'abc\0xxxx')
    family('threads', words(4, 24, 123, 2, 0, 0), words(4, 24, 123, 3, 0, 0))
    family('tools', words(0x32, 32, 32, 0, 0, 1, 200, 1), words(0x32, 32, 32, 0, 0, 2, 200, 1))
    encryption_fixture('extra-tool-tail', thin(words(0x32, 32, 32, 0, 0, 0, 0, 0)), -1)
    seg = bytearray(152)
    struct.pack_into('<II16sQQQQiiII', seg, 0, 0x19, 152, b's' * 16, 0x1000, 16, 0, 8, 0, 0, 1, 0)
    struct.pack_into('<QQ', seg, 72 + 32, 0x1000, 8)
    encryption_fixture('section-file', thin(seg), 0)
    oversized = bytearray(seg)
    oversized[8:24] = b'__TEXT'.ljust(16, b'\0')
    struct.pack_into('<Q', oversized, 48, 24)  # 8-byte section, 16-byte VM extent
    bad_mapping = thin(valid[32:] + oversized, count=2)
    encryption_fixture('mapped-file-exceeds-vm', bad_mapping, -1)
    run(bad_mapping, 'sdk')
    for field, label in [(48, 'filesize'), (32, 'vmsize')]:
        empty = bytearray(seg)
        struct.pack_into('<Q', empty, field, 0)
        encryption_fixture('empty-' + label + '-regular', with_command(64, '<', empty), -1)
        if label == 'filesize':
            for filetype in (9, 10):
                stripped = bytearray(thin(empty))
                struct.pack_into('<I', stripped, 12, filetype)
                encryption_fixture('stripped-' + str(filetype), stripped, 0)
            struct.pack_into('<I', empty, 72 + 64, 1)
            encryption_fixture('zerofill-no-file', with_command(64, '<', empty), 0)
        else:
            for segment_name, flags in [(b'__DWARF', 0), (b'__DEBUG', 0x02000000)]:
                empty[8:24] = segment_name.ljust(16, b'\0')
                struct.pack_into('<I', empty, 72 + 64, flags)
                for initprot, status in [(0, 0), (1, -1)]:
                    protected = bytearray(empty)
                    struct.pack_into('<ii', protected, 56, 1, initprot)
                    encryption_fixture(f'unmapped-{segment_name.decode()}-init-{initprot}',
                                       with_command(64, '<', protected), status)
            obj = bytearray(with_command(64, '<', protected))
            struct.pack_into('<I', obj, 12, 1)  # MH_OBJECT
            encryption_fixture('object-debug-with-initprot', obj, 0)
            mixed = empty + bytes(80)
            struct.pack_into('<I', mixed, 4, len(mixed))
            struct.pack_into('<I', mixed, 64, 2)
            encryption_fixture('unmapped-mixed-sections', with_command(64, '<', mixed), -1)
            struct.pack_into('<I', empty, 72 + 64, 1)
            encryption_fixture('zerofill-no-vm', with_command(64, '<', empty), -1)
    pagezero = struct.pack('<II16sQQQQiiII', 0x19, 72, b'__PAGEZERO', 0, 4096, 0, 0, 0, 0, 0, 0)
    encryption_fixture('pagezero', with_command(64, '<', pagezero), 0)
    struct.pack_into('<I', seg, 72 + 48, 8)
    encryption_fixture('section-outside-parent', thin(seg), -1)
    struct.pack_into('<I', seg, 72 + 64, 1)
    encryption_fixture('zerofill', thin(seg), 0)
    struct.pack_into('<II', seg, 72 + 56, 184, 1)
    encryption_fixture('relocations-outside', thin(seg), -1)
    family('symtab', words(2, 24, 40, 1, 55, 1), words(2, 24, 41, 1, 55, 1))
    ds = words(0xb, 80, 0, 1) + bytes(64)
    syms = words(2, 24, 0, 1, 0, 0)
    encryption_fixture('symbols-before', thin(ds + syms, count=2), 0)
    encryption_fixture('symbols-after', thin(syms + ds, count=2), 0)
    encryption_fixture('absent-symbols', thin(ds), -1)
    empty_ds = words(0xb, 80) + bytes(72)
    encryption_fixture('empty-dysymtab-alone', thin(empty_ds), -1)
    encryption_fixture('empty-dysymtab-with-symbols', thin(empty_ds + syms, count=2), 0)
    encryption_fixture('symbol-index', thin(words(0xb, 80, 1, 1) + bytes(64) + syms, count=2), -1)
    for i in range(6):
        row = bytearray(words(0xb, 80) + bytes(72))
        struct.pack_into('<II', row, 32 + i * 8, 0, 1)
        encryption_fixture(f'dynamic-table-{i}', thin(row + syms, count=2), 0)
        struct.pack_into('<I', row, 32 + i * 8, 136)
        encryption_fixture(f'dynamic-table-over-{i}', thin(row + syms, count=2), -1)
    for cmd, n in [(3, 1), (0x16, 4), (0x1d, 1), (0x1e, 1), (0x26, 1), (0x2b, 1), (0x2e, 1),
                   (0x80000033, 1), (0x80000034, 1), (0x36, 1), (0x37, 1), (0x38, 1), (0x3a, 1)]:
        family(f'external-{cmd}', words(cmd, 16, 48 - n, 1), words(cmd, 16, 49 - n, 1))
    family('data-in-code', words(0x29, 16, 0, 8), words(0x29, 16, 0, 7))
    family('note', words(0x31, 40) + bytes(16) + struct.pack('<QQ', 71, 1),
           words(0x31, 40) + bytes(16) + struct.pack('<QQ', 0xffffffffffffffff, 1))
    for cmd in (0x22, 0x80000022):
        for i in range(5):
            row = bytearray(words(cmd, 48) + bytes(40))
            struct.pack_into('<II', row, 8 + i * 8, 79, 1)
            encryption_fixture(f'dyld-{cmd}-{i}', thin(row), 0)
            struct.pack_into('<I', row, 8 + i * 8, 80)
            encryption_fixture(f'dyld-over-{cmd}-{i}', thin(row), -1)
    encryption_fixture('duplicate-encryption', thin(clear[32:] * 2, count=2), -1)
    encryption_fixture('unknown-optional', thin(words(0x1010, 8)), 0)
    encryption_fixture('unknown-required', thin(words(0x8000001b, 24) + bytes(16)), -1)
    encryption_fixture('prepage', thin(words(10, 8)), 0)
    encryption_fixture('duplicate-arch', fat([valid, valid]), -1)
    hidden = bytearray(fat([valid, encrypted], subtype=(2, 0)))
    struct.pack_into('>I', hidden, 4, 1)
    encryption_fixture('past-count-arm64', hidden, 1)
    assert subprocess.check_output([binary, 'names', work / 'past-count-arm64'], env=env) == b'1 arm64e,arm64\n'
    hidden[-24:] = bad_uuid + bytes(16)
    encryption_fixture('past-count-malformed', hidden, -1)
    assert subprocess.check_output([binary, 'names', work / 'past-count-malformed'], env=env) == b'-1 invalid\n'
    swapped = struct.pack('>8I', 0xfeedfacf, 0x100000c, 2, 2, 0, 0, 0, 0)
    encryption_fixture('swapped-legacy-arm64e', fat([swapped]), 0)
    run(fat([swapped]), 'arm')
    collision = fat([valid, thin(subtype=0x80000002)], subtype=(2, 0x80000002))
    encryption_fixture('distinct-arm64e', collision, 0)
    run(collision, 'arm')
    unordered = bytearray(fat([valid, encrypted], subtype=(2, 0)))
    unordered[8:48] = unordered[28:48] + unordered[8:28]
    encryption_fixture('unsorted-adjacent', unordered, 1)
    abi32 = bytearray(encrypted_thin(32, '<', 0))
    struct.pack_into('<I', abi32, 4, 0x0200000c)
    encryption_fixture('arm64-32', abi32, 0)
    struct.pack_into('<I', abi32, 4, 0x0100000c)
    encryption_fixture('wide-cpu-narrow-header', abi32, -1)
    core = bytearray(thin(words(4, 20, 1, 1, 0)))
    struct.pack_into('<I', core, 12, 4)
    encryption_fixture('core-thread-alignment', core, 0)
    padded = struct.pack('>4I2Q2I', 0xcafebabf, 1, 0x100000c, 0, 40, len(clear), 3, 0)
    encryption_fixture('wide-aligned', padded + clear, 0)
    for align in (4, 64):
        encryption_fixture(f'wide-align-{align}', padded[:32] + struct.pack('>I', align) + padded[36:] + clear, -1)
    compiled = work / 'real.o'
    subprocess.run(['xcrun', 'clang', '-x', 'c', '-c', '-', '-o', compiled], input=b'int f(void) { return 1; }', check=True)
    probe(compiled, 0)

    invalid = [b'', b'\xcf', b'not a binary', valid[:20],
               thin(size=500), thin(count=100),
               thin(struct.pack('<2I', 0x32, 0)),
               thin(struct.pack('<2I', 0x32, 8)),
               thin(struct.pack('<2I', 0x32, 0xffffffff)),
               thin(struct.pack('<6I', 0x32, 24, 2, 0, 0, 1)),
               struct.pack('>2I', 0xcafebabe, 100),
               struct.pack('>2I', 0xcafebabe, 1) + b'\0' * 20,
               fat([valid, valid[:20]])]
    past_end = bytearray(fat([valid]))
    struct.pack_into('>I', past_end, 16, 0xfffffff0)
    invalid.append(bytes(past_end))
    overlapping = bytearray(fat([valid, valid]))
    struct.pack_into('>I', overlapping, 36, 48)
    invalid.append(bytes(overlapping))
    # Commands may not consume bytes belonging to a later slice.
    cross_slice = bytearray(fat([valid, valid]))
    struct.pack_into('>I', cross_slice, 20, 32)
    invalid.append(bytes(cross_slice))
    # A valid patch command followed by a malformed one must leave the file intact.
    invalid.append(thin(valid[32:] + struct.pack('<2I', 1, 0), count=2))
    for index, data in enumerate(invalid):
        encryption_fixture('invalid-' + str(index), data, -1)
        run(data, 'sdk')
        run(data, 'arm')
    missing = subprocess.run([str(binary), 'sdk', str(work / 'missing')], env=env, capture_output=True)
    assert missing.returncode == 1
    print('PASS: native bounds, no partial validation writes, valid SDK/ARM64e patches, endian variants, idempotence and permissions (ASan/UBSan)')

# Exercise the production Swift callers with deterministic native results.
source = (root / 'RyukSign/Utilities/Handlers/SigningHandler.swift').read_text()
def method(name, next_name):
    start = source.index('\tprivate func ' + name)
    end = source.index('\n\tprivate func ' + next_name, start)
    return source[start:end].replace('private func', 'func')
callers = method('_locateMachosAndChangeToSDK26', '_locateCodeSignatureDirectories')
callers += '\n' + method('_locateMachosAndFixupArm64eSlice', '_logMachOPatchFailure')
callers += '\n' + method('_logMachOPatchFailure', '_enumerateFiles')
program = r'''
import Foundation
struct Bundle {
    let url: URL
    init?(url: URL) { self.url = url }
    var executableURL: URL? { url.appendingPathComponent("binary") }
}
var paths: [String] = []
var failure: String? = nil
func LCPatchMachOForSDK26(_ path: String) -> String? { paths.append(path); return failure }
func LCPatchMachOForIPhoneDuo(_ path: String) -> String { paths.append(path); return failure ?? "SDK updated" }
func LCPatchMachOFixupARM64eSlice(_ path: String) -> String? { paths.append(path); return failure }
final class SigningLog {
    static let shared = SigningLog()
    var lines: [String] = []
    func info(_ line: String) { lines.append(line) }
}
final class Handler {
    var files: [URL] = []
    func _enumerateFiles(at url: URL, where predicate: (String) -> Bool) -> [URL] { files }
''' + callers + r'''
}
@main struct Check {
    static func main() async throws {
        let app = URL(fileURLWithPath: "/temporary/Test.app")
        let handler = Handler()
        try await handler._locateMachosAndChangeToSDK26(for: app)
        assert(paths == [app.appendingPathComponent("binary").path])
        assert(SigningLog.shared.lines.isEmpty)
        for framework in [false, true] {
            paths = []
            SigningLog.shared.lines = []
            failure = "Invalid native input"
            let first = app.appendingPathComponent(framework ? "Test.framework" : "first.dylib")
            let second = app.appendingPathComponent("second.dylib")
            handler.files = [first, second]
            // RyukSign keeps signing when a binary fails validation, as before the
            // bounded patcher, but records why the patch was skipped.
            try await handler._locateMachosAndFixupArm64eSlice(for: app)
            assert(paths == [(framework ? first.appendingPathComponent("binary") : first).path, second.path])
            assert(SigningLog.shared.lines.count == 2)
            assert(SigningLog.shared.lines.allSatisfy { $0.hasSuffix(": Invalid native input") })
        }
        SigningLog.shared.lines = []
        try await handler._locateMachosAndChangeToSDK26(for: app)
        assert(SigningLog.shared.lines == ["Mach-O patch skipped for binary: Invalid native input"])
        paths = []
        SigningLog.shared.lines = []
        try await handler._locateMachosAndChangeForIPhoneDuo(for: app)
        assert(paths == [app.appendingPathComponent("binary").path])
        assert(SigningLog.shared.lines == ["Invalid native input"])
        print("PASS: production Swift callers log native failures, continue signing and use the executable path directly")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='ryuksign-macho-callers-') as temporary:
    work = Path(temporary)
    main = work / 'Check.swift'
    main.write_text(program)
    binary = work / 'check'
    subprocess.run(['swiftc', '-parse-as-library', str(main), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
