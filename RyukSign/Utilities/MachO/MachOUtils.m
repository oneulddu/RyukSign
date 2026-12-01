// Mach-O patching derived from LiveContainer (Apache-2.0).
// https://github.com/LiveContainer/LiveContainer/commit/3a029b6bb36c11cc05784a8840d41c7e46af1540
#import "MachOUtils.h"
#include <stddef.h>
#include <mach-o/nlist.h>
#include <mach-o/reloc.h>

#define SDK_VERSION_26_0_0 0x1A0000
#define SDK_VERSION_27_1_0 0x1B0100

static BOOL Fits(uint64_t offset, uint64_t length, uint64_t size) {
	return offset <= size && length <= size - offset;
}

static uint32_t Word(const uint8_t *p, BOOL swap) {
	uint32_t v;
	memcpy(&v, p, sizeof(v));
	return swap ? OSSwapInt32(v) : v;
}

static uint64_t Quad(const uint8_t *p, BOOL swap) {
	uint64_t v;
	memcpy(&v, p, sizeof(v));
	return swap ? OSSwapInt64(v) : v;
}

// Callers establish the enclosing SDK record's size before reading its fields.
#define FIELD(p, type, member) (sizeof(((struct type *)0)->member) == 8 ? \
	Quad((p) + offsetof(struct type, member), swap) : Word((p) + offsetof(struct type, member), swap))

static BOOL ArrayFits(uint64_t off, uint64_t count, size_t stride, uint64_t size) {
	return off <= size && count <= (size - off) / stride;
}

static BOOL ExactTail(const uint8_t *p, size_t length, size_t prefix, size_t count, size_t stride, size_t alignment) {
	if (prefix > length || count > (length - prefix) / stride) return NO;
	size_t used = prefix + count * stride;
	if (length - used != (alignment - used % alignment) % alignment) return NO;
	while (used < length) if (p[used++]) return NO;
	return YES;
}

static BOOL InlineString(const uint8_t *p, size_t length, size_t prefix, size_t off) {
	return off >= prefix && off < length && memchr(p + off, 0, length - off) != NULL;
}

static size_t HeaderSize(uint32_t magic) {
	switch (magic) {
		case MH_MAGIC: case MH_CIGAM: return sizeof(struct mach_header);
		case MH_MAGIC_64: case MH_CIGAM_64: return sizeof(struct mach_header_64);
		default: return 0;
	}
}

typedef struct {
	BOOL hasEncryption, encrypted, hasSymtab, hasDysymtab;
	uint32_t symbols;
	uint64_t requiredSymbols;
} SliceState;

static BOOL Segment(const uint8_t *p, size_t length, size_t size, BOOL wide, BOOL swap, uint32_t filetype) {
	size_t prefix = wide ? sizeof(struct segment_command_64) : sizeof(struct segment_command);
	size_t stride = wide ? sizeof(struct section_64) : sizeof(struct section);
	if (length < prefix) return NO;
#define SEG(member) (wide ? FIELD(p, segment_command_64, member) : FIELD(p, segment_command, member))
	uint32_t count = (uint32_t)SEG(nsects);
	if (!ExactTail(p, length, prefix, count, stride, wide ? 8 : 4)) return NO;
	uint64_t file = SEG(fileoff), bytes = SEG(filesize), vm = SEG(vmaddr), span = SEG(vmsize);
	uint64_t limit = wide ? UINT64_MAX : UINT32_MAX;
	if (!Fits(file, bytes, size) || !Fits(vm, span, limit)) return NO;
	if (span && bytes > span) return NO;
	const size_t nameOffset = wide ? offsetof(struct segment_command_64, segname) : offsetof(struct segment_command, segname);
	BOOL unmappedDwarf = !span && !memcmp(p + nameOffset, "__DWARF", sizeof("__DWARF"));
	BOOL unmappedFileData = !span && bytes;
	if (unmappedFileData && filetype != MH_OBJECT && SEG(initprot)) return NO;
	BOOL requiresDebugSections = unmappedFileData && !unmappedDwarf;
	if (requiresDebugSections && !count) return NO;
	for (size_t i = 0; i < count; ++i) {
		const uint8_t *s = p + prefix + i * stride;
#define SEC(member) (wide ? FIELD(s, section_64, member) : FIELD(s, section, member))
		uint64_t addr = SEC(addr), n = SEC(size), off = SEC(offset);
		uint32_t flags = (uint32_t)SEC(flags), kind = flags & SECTION_TYPE;
		if (requiresDebugSections && !(flags & S_ATTR_DEBUG)) return NO;
		BOOL unmappedDebug = unmappedDwarf || (!span && (flags & S_ATTR_DEBUG));
		if (!Fits(addr, n, limit) || (n && !unmappedDebug &&
			(addr < vm || !Fits(addr - vm, n, span)))) return NO;
		BOOL absent = (filetype == MH_DSYM || filetype == MH_DYLIB_STUB) && !off;
		if (n && !absent && kind != S_ZEROFILL && kind != S_GB_ZEROFILL && kind != S_THREAD_LOCAL_ZEROFILL &&
			(off < file || !Fits(off - file, n, bytes) || !Fits(off, n, size))) return NO;
		if (SEC(nreloc) && !ArrayFits(SEC(reloff), SEC(nreloc), sizeof(struct relocation_info), size)) return NO;
	}
#undef SEC
#undef SEG
	return YES;
}

static BOOL ValidCommand(const uint8_t *slice, size_t size, const uint8_t *p, size_t length, uint32_t cmd,
	BOOL wide, BOOL swap, uint32_t filetype, size_t alignment, SliceState *state, size_t *sdkOffset) {
#define F(type, member) FIELD(p, type, member)
#define EXACT(type) ExactTail(p, length, sizeof(struct type), 0, 1, alignment)
#define STRING(type, member) (length >= sizeof(struct type) && InlineString(p, length, sizeof(struct type), F(type, member.offset)))
	switch (cmd) {
		case LC_UUID: return EXACT(uuid_command);
		case LC_PREBIND_CKSUM: return EXACT(prebind_cksum_command);
		case LC_SOURCE_VERSION: return EXACT(source_version_command);
		case LC_VERSION_MIN_IPHONEOS: *sdkOffset = offsetof(struct version_min_command, sdk); // fall through
		case LC_VERSION_MIN_MACOSX: case LC_VERSION_MIN_TVOS: case LC_VERSION_MIN_WATCHOS: return EXACT(version_min_command);
		case LC_ROUTINES: return !wide && EXACT(routines_command);
		case LC_ROUTINES_64: return wide && EXACT(routines_command_64);
		case LC_MAIN: return EXACT(entry_point_command) && F(entry_point_command, entryoff) < size;
		case LC_LOAD_DYLIB: case LC_LOAD_WEAK_DYLIB: case LC_ID_DYLIB: case LC_REEXPORT_DYLIB:
		case LC_LAZY_LOAD_DYLIB: case LC_LOAD_UPWARD_DYLIB: {
			if (length < sizeof(struct dylib_command)) return NO;
			size_t name = F(dylib_command, dylib.name.offset);
			BOOL modern = (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB) &&
				F(dylib_command, dylib.timestamp) == DYLIB_USE_MARKER && name == sizeof(struct dylib_use_command);
			return InlineString(p, length, modern ? sizeof(struct dylib_use_command) : sizeof(struct dylib_command), name);
		}
		case LC_LOADFVMLIB: case LC_IDFVMLIB: return STRING(fvmlib_command, fvmlib.name);
		case LC_FVMFILE: return STRING(fvmfile_command, name);
		case LC_LOAD_DYLINKER: case LC_ID_DYLINKER: case LC_DYLD_ENVIRONMENT: return STRING(dylinker_command, name);
		case LC_SUB_FRAMEWORK: return STRING(sub_framework_command, umbrella);
		case LC_SUB_UMBRELLA: return STRING(sub_umbrella_command, sub_umbrella);
		case LC_SUB_CLIENT: return STRING(sub_client_command, client);
		case LC_SUB_LIBRARY: return STRING(sub_library_command, sub_library);
		case LC_RPATH: return STRING(rpath_command, path);
		case LC_TARGET_TRIPLE: return STRING(target_triple_command, triple);
		case LC_FILESET_ENTRY: {
			if (!STRING(fileset_entry_command, entry_id)) return NO;
			uint64_t off = F(fileset_entry_command, fileoff);
			if (!Fits(off, sizeof(uint32_t), size)) return NO;
			size_t header = HeaderSize(Word(slice + off, NO));
			return header && Fits(off, header, size);
		}
		case LC_PREBOUND_DYLIB: {
			if (!STRING(prebound_dylib_command, name)) return NO;
			uint64_t off = F(prebound_dylib_command, linked_modules.offset), n = F(prebound_dylib_command, nmodules);
			return off >= sizeof(struct prebound_dylib_command) && Fits(off, n / 8 + (n % 8 != 0), length);
		}
		case LC_LINKER_OPTION: case LC_IDENT: {
			size_t pos = cmd == LC_IDENT ? sizeof(struct ident_command) : sizeof(struct linker_option_command);
			if (pos > length) return NO;
			uint32_t count = cmd == LC_IDENT ? 0 : (uint32_t)F(linker_option_command, count);
			while (cmd == LC_IDENT ? pos < length : count != 0) {
				const uint8_t *nul = memchr(p + pos, 0, length - pos);
				if (!nul) return NO;
				pos = (size_t)(nul - p) + 1;
				if (count) --count;
			}
			while (pos < length) if (p[pos++]) return NO;
			return YES;
		}
		case LC_THREAD: case LC_UNIXTHREAD: {
			size_t pos = sizeof(struct thread_command);
			do {
				if (!Fits(pos, 2 * sizeof(uint32_t), length)) return NO;
				size_t count = Word(p + pos + sizeof(uint32_t), swap);
				pos += 2 * sizeof(uint32_t);
				if (count > (length - pos) / sizeof(uint32_t)) return NO;
				pos += count * sizeof(uint32_t);
				if (ExactTail(p, length, pos, 0, 1, alignment)) return YES;
			} while (pos < length);
			return NO;
		}
		case LC_BUILD_VERSION:
			*sdkOffset = offsetof(struct build_version_command, sdk);
			return length >= sizeof(struct build_version_command) && ExactTail(p, length, sizeof(struct build_version_command),
				F(build_version_command, ntools), sizeof(struct build_tool_version), alignment);
		case LC_SEGMENT: case LC_SEGMENT_64:
			return wide == (cmd == LC_SEGMENT_64) && Segment(p, length, size, wide, swap, filetype);
		case LC_ENCRYPTION_INFO: case LC_ENCRYPTION_INFO_64:
			if (state->hasEncryption || wide != (cmd == LC_ENCRYPTION_INFO_64) ||
				!(wide ? EXACT(encryption_info_command_64) : EXACT(encryption_info_command)) ||
				!Fits(F(encryption_info_command, cryptoff), F(encryption_info_command, cryptsize), size)) return NO;
			state->hasEncryption = YES;
			state->encrypted = F(encryption_info_command, cryptid) != 0;
			return YES;
		case LC_SYMTAB:
			if (state->hasSymtab || !EXACT(symtab_command)) return NO;
			state->hasSymtab = YES;
			state->symbols = (uint32_t)F(symtab_command, nsyms);
			return (!state->symbols || ArrayFits(F(symtab_command, symoff), state->symbols, wide ? sizeof(struct nlist_64) : sizeof(struct nlist), size)) &&
				(!F(symtab_command, strsize) || Fits(F(symtab_command, stroff), F(symtab_command, strsize), size));
		case LC_DYSYMTAB: {
			if (!EXACT(dysymtab_command)) return NO;
			state->hasDysymtab = YES;
#define D(field) F(dysymtab_command, field)
			uint64_t ends[] = {D(ilocalsym) + D(nlocalsym), D(iextdefsym) + D(nextdefsym), D(iundefsym) + D(nundefsym)};
			for (size_t i = 0; i < sizeof(ends) / sizeof(*ends); ++i)
				if (ends[i] > state->requiredSymbols) state->requiredSymbols = ends[i];
			return ArrayFits(D(tocoff), D(ntoc), sizeof(struct dylib_table_of_contents), size) &&
				ArrayFits(D(modtaboff), D(nmodtab), wide ? sizeof(struct dylib_module_64) : sizeof(struct dylib_module), size) &&
				ArrayFits(D(extrefsymoff), D(nextrefsyms), sizeof(struct dylib_reference), size) &&
				ArrayFits(D(indirectsymoff), D(nindirectsyms), sizeof(uint32_t), size) &&
				ArrayFits(D(extreloff), D(nextrel), sizeof(struct relocation_info), size) &&
				ArrayFits(D(locreloff), D(nlocrel), sizeof(struct relocation_info), size);
#undef D
		}
		case LC_SYMSEG: return EXACT(symseg_command) && Fits(F(symseg_command, offset), F(symseg_command, size), size);
		case LC_TWOLEVEL_HINTS: return EXACT(twolevel_hints_command) &&
			ArrayFits(F(twolevel_hints_command, offset), F(twolevel_hints_command, nhints), sizeof(struct twolevel_hint), size);
		case LC_DYLD_INFO: case LC_DYLD_INFO_ONLY:
			if (!EXACT(dyld_info_command)) return NO;
#define PAIR(name) Fits(F(dyld_info_command, name##_off), F(dyld_info_command, name##_size), size)
			return PAIR(rebase) && PAIR(bind) && PAIR(weak_bind) && PAIR(lazy_bind) && PAIR(export);
#undef PAIR
		case LC_NOTE: return EXACT(note_command) && Fits(F(note_command, offset), F(note_command, size), size);
		case LC_DATA_IN_CODE: case LC_CODE_SIGNATURE: case LC_SEGMENT_SPLIT_INFO: case LC_FUNCTION_STARTS:
		case LC_DYLIB_CODE_SIGN_DRS: case LC_LINKER_OPTIMIZATION_HINT: case LC_DYLD_EXPORTS_TRIE:
		case LC_DYLD_CHAINED_FIXUPS: case LC_ATOM_INFO: case LC_FUNCTION_VARIANTS:
		case LC_FUNCTION_VARIANT_FIXUPS: case LC_LAZY_LOAD_DYLIB_INFO:
			return EXACT(linkedit_data_command) && Fits(F(linkedit_data_command, dataoff), F(linkedit_data_command, datasize), size) &&
				(cmd != LC_DATA_IN_CODE || F(linkedit_data_command, datasize) % sizeof(struct data_in_code_entry) == 0);
		case LC_PREPAGE: return YES;
		default: return !(cmd & LC_REQ_DYLD);
	}
#undef F
#undef EXACT
#undef STRING
}

typedef struct {
	uint32_t cpu, subtype, align;
	uint64_t offset, length;
} Architecture;

static NSString *ArchitectureName(cpu_type_t cpu, cpu_subtype_t subtype) {
	subtype &= ~CPU_SUBTYPE_MASK;
	switch (cpu) {
		case CPU_TYPE_ARM64: return subtype == CPU_SUBTYPE_ARM64E ? @"arm64e" : @"arm64";
		case CPU_TYPE_ARM64_32: return @"arm64_32";
		case CPU_TYPE_ARM: return subtype == CPU_SUBTYPE_ARM_V7S ? @"armv7s" : (subtype == CPU_SUBTYPE_ARM_V7 ? @"armv7" : @"arm");
		case CPU_TYPE_X86_64: return @"x86_64";
		case CPU_TYPE_I386: return @"i386";
		default: return [NSString stringWithFormat:@"0x%x:0x%x", cpu, subtype];
	}
}

// Read structs with memcpy: archive-provided offsets need not be naturally aligned.
static NSString *CollectSlice(const uint8_t *bytes, size_t offset, size_t size, size_t index, const Architecture *architecture,
	uint32_t sdk, BOOL raiseOnly, size_t entryOffset, BOOL tableSwap, NSMutableDictionary<NSNumber *, NSNumber *> *patches,
	NSMutableString *report, BOOL *encrypted, NSMutableArray<NSString *> *names) {
	if (size < sizeof(struct mach_header)) return @"Truncated Mach-O header";
	struct mach_header header;
	memcpy(&header, bytes + offset, sizeof(header));
	uint32_t magic = header.magic;
	BOOL is64 = magic == MH_MAGIC_64 || magic == MH_CIGAM_64;
	BOOL swap = magic == MH_CIGAM || magic == MH_CIGAM_64;
	if (!is64 && magic != MH_MAGIC && magic != MH_CIGAM) return @"Invalid Mach-O header";
	cpu_type_t cpu = swap ? OSSwapInt32(header.cputype) : header.cputype;
	cpu_subtype_t subtype = swap ? OSSwapInt32(header.cpusubtype) : header.cpusubtype;
	if (((cpu & CPU_ARCH_ABI64) != 0) != is64) return @"CPU does not match Mach-O header width";
	if (architecture && (architecture->cpu != cpu ||
		(architecture->subtype & ~CPU_SUBTYPE_MASK) != (subtype & ~CPU_SUBTYPE_MASK))) return @"Architecture entry does not match slice";
	uint32_t filetype = swap ? OSSwapInt32(header.filetype) : header.filetype;
	size_t cursor = is64 ? sizeof(struct mach_header_64) : sizeof(header);
	size_t cmdBytes = swap ? OSSwapInt32(header.sizeofcmds) : header.sizeofcmds;
	uint32_t count = swap ? OSSwapInt32(header.ncmds) : header.ncmds;
	if (!Fits(cursor, cmdBytes, size) || count > cmdBytes / sizeof(struct load_command)) return @"Invalid load-command region";

	size_t end = cursor + cmdBytes;
	BOOL foundSDK = NO;
	SliceState state = {0};
	for (uint32_t i = 0; i < count; i++) {
		if (!Fits(cursor, sizeof(struct load_command), end)) return @"Truncated load command";
		struct load_command command;
		memcpy(&command, bytes + offset + cursor, sizeof(command));
		if (swap) {
			command.cmd = OSSwapInt32(command.cmd);
			command.cmdsize = OSSwapInt32(command.cmdsize);
		}
		size_t alignment = is64 && !(filetype == MH_CORE && command.cmd == LC_THREAD) ? 8 : 4;
		if (command.cmdsize < sizeof(command) || command.cmdsize % alignment != 0 ||
			!Fits(cursor, command.cmdsize, end)) return @"Invalid load-command size";
		size_t sdkOffset = 0;
		if (!ValidCommand(bytes + offset, size, bytes + offset + cursor, command.cmdsize, command.cmd,
			is64, swap, filetype, alignment, &state, &sdkOffset))
			return [NSString stringWithFormat:@"Invalid load command 0x%x", command.cmd];
		// Patch only the first SDK command, but still validate the remaining commands.
		if (sdk && magic == MH_MAGIC_64 && sdkOffset && !foundSDK) {
			foundSDK = YES;
			size_t location = offset + cursor + sdkOffset;
			uint32_t current;
			memcpy(&current, bytes + location, sizeof(current));
			if (raiseOnly && current >= sdk) {
				[report appendFormat:@"Slice %zu: SDK already %u.%u\n", index, current >> 16, (current >> 8) & 0xff];
			} else {
				patches[@(location)] = @(sdk);
				[report appendFormat:@"Slice %zu: Patched SDK to %u.%u\n", index, sdk >> 16, (sdk >> 8) & 0xff];
			}
		}
		cursor += command.cmdsize;
	}
	if (cursor != end) return @"Load-command count does not match its region";
	if ((state.hasDysymtab && !state.hasSymtab) || state.requiredSymbols > state.symbols) return @"Undefined dynamic symbol range";
	if (encrypted && state.encrypted) *encrypted = YES;
	if (names) [names addObject:ArchitectureName(cpu, subtype)];
	if (magic != MH_MAGIC_64) {
		[report appendFormat:@"Slice %zu: Unsupported or non-64-bit Mach-O\n", index];
	} else if (!foundSDK) {
		[report appendFormat:@"Slice %zu: No SDK version load command found\n", index];
	}
	if (patches && !sdk && architecture && cpu == CPU_TYPE_ARM64 && architecture->subtype == CPU_SUBTYPE_ARM64E) {
		if (magic != MH_MAGIC_64) return @"ARM64e slice requires a native 64-bit header";
		if (subtype != CPU_SUBTYPE_ARM64E) return nil;
		uint32_t value = subtype | CPU_SUBTYPE_LIB64;
		patches[@(offset + offsetof(struct mach_header_64, cpusubtype))] = @(value);
		patches[@(entryOffset + offsetof(struct fat_arch, cpusubtype))] = @(tableSwap ? OSSwapInt32(value) : value);
	}
	return nil;
}

static Architecture ReadArch(const uint8_t *p, BOOL wide, BOOL swap) {
#define ARCH(member) (wide ? FIELD(p, fat_arch_64, member) : FIELD(p, fat_arch, member))
	return (Architecture){ (uint32_t)ARCH(cputype), (uint32_t)ARCH(cpusubtype), (uint32_t)ARCH(align), ARCH(offset), ARCH(size) };
#undef ARCH
}

static NSString *InspectSlices(const uint8_t *bytes, size_t size, uint32_t sdk, BOOL raiseOnly,
	NSMutableDictionary<NSNumber *, NSNumber *> *patches, NSMutableString *report, BOOL *encrypted, NSMutableArray<NSString *> *names) {
	if (size < sizeof(uint32_t)) return @"Truncated binary";
	uint32_t magic;
	memcpy(&magic, bytes, sizeof(magic));
	BOOL fat64 = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64;
	if (fat64 && patches) return @"Unsupported 64-bit universal patch target";
	if (!fat64 && magic != FAT_MAGIC && magic != FAT_CIGAM) {
		return CollectSlice(bytes, 0, size, 0, NULL, sdk, raiseOnly, 0, NO, patches, report, encrypted, names);
	}
	if (size < sizeof(struct fat_header)) return @"Truncated universal header";
	struct fat_header header;
	memcpy(&header, bytes, sizeof(header));
	BOOL swap = magic == FAT_CIGAM || magic == FAT_CIGAM_64;
	size_t count = swap ? OSSwapInt32(header.nfat_arch) : header.nfat_arch;
	size_t stride = fat64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
	if (count == 0 || count > (size - sizeof(header)) / stride) return @"Invalid architecture table";
	size_t tableSize = sizeof(header) + count * stride;
	if (!fat64) {
		uint64_t lowest = size;
		for (size_t i = 0; i < count; ++i) {
			Architecture a = ReadArch(bytes + sizeof(header) + i * stride, NO, swap);
			if (a.offset < lowest) lowest = a.offset;
		}
		if (Fits(tableSize, stride, lowest)) {
			Architecture extra = ReadArch(bytes + tableSize, NO, swap);
			if (extra.cpu == CPU_TYPE_ARM64 && extra.subtype == CPU_SUBTYPE_ARM64_ALL) {
				++count;
				tableSize += stride;
			}
		}
	}
	NSMutableIndexSet *occupied = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, tableSize)];
	NSMutableSet<NSNumber *> *architectures = [NSMutableSet set];
	for (size_t i = 0; i < count; i++) {
		size_t entryOffset = sizeof(header) + i * stride;
		Architecture arch = ReadArch(bytes + entryOffset, fat64, swap);
		if (!arch.length || !Fits(arch.offset, arch.length, size)) return @"Invalid slice extent";
		if (arch.align >= (fat64 ? 64 : 32) || arch.offset % (UINT64_C(1) << arch.align)) return @"Invalid slice alignment";
		NSNumber *key = @(((uint64_t)arch.cpu << 32) | arch.subtype);
		if ([architectures containsObject:key]) return @"Duplicate architecture";
		[architectures addObject:key];
		NSRange range = NSMakeRange((size_t)arch.offset, (size_t)arch.length);
		if ([occupied intersectsIndexesInRange:range]) return @"Overlapping architecture slices";
		[occupied addIndexesInRange:range];
		NSString *error = CollectSlice(bytes, range.location, range.length, i, &arch, sdk, raiseOnly, entryOffset, swap, patches, report, encrypted, names);
		if (error) return error;
	}
	if (patches && !sdk && patches.count &&
		[architectures containsObject:@(((uint64_t)CPU_TYPE_ARM64 << 32) | (uint32_t)(CPU_SUBTYPE_ARM64E | CPU_SUBTYPE_LIB64))])
		return @"ARM64e patch would duplicate an architecture";
	return nil;
}

static LCMachOEncryptionStatus InspectFile(const char *path, NSMutableArray<NSString *> *names) {
	int fd = open(path, O_RDONLY | O_NONBLOCK);
	if (fd < 0) return LCMachOEncryptionStatusInvalid;
	struct stat info;
	LCMachOEncryptionStatus result = LCMachOEncryptionStatusInvalid;
	if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0 && (uint64_t)info.st_size <= SIZE_MAX) {
		size_t size = (size_t)info.st_size;
		void *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
		if (map != MAP_FAILED) {
			BOOL encrypted = NO;
			if (!InspectSlices(map, size, 0, NO, nil, nil, &encrypted, names))
				result = encrypted ? LCMachOEncryptionStatusEncrypted : LCMachOEncryptionStatusClear;
			munmap(map, size);
		}
	}
	close(fd);
	return result;
}

LCMachOEncryptionStatus LCMachOEncryptionStatusAtPath(const char *path) {
	return InspectFile(path, nil);
}

NSArray<NSString *> *LCMachOArchitecturesAtPath(const char *path, LCMachOEncryptionStatus *status) {
	NSMutableArray<NSString *> *names = [NSMutableArray array];
	*status = InspectFile(path, names);
	return *status == LCMachOEncryptionStatusInvalid ? nil : [names copy];
}

static NSString *PatchFile(const char *path, uint32_t sdk, BOOL raiseOnly, NSMutableString *report) {
	int fd = open(path, O_RDWR);
	if (fd < 0) return [NSString stringWithFormat:@"Failed to open binary: %s", strerror(errno)];
	struct stat info;
	if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size < sizeof(uint32_t) || (uint64_t)info.st_size > SIZE_MAX) {
		close(fd);
		return @"Invalid or truncated binary file";
	}
	size_t size = (size_t)info.st_size;
	void *map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED) {
		NSString *error = [NSString stringWithFormat:@"Failed to map binary: %s", strerror(errno)];
		close(fd);
		return error;
	}
	NSMutableDictionary<NSNumber *, NSNumber *> *patches = [NSMutableDictionary dictionary];
	NSString *error = InspectSlices(map, size, sdk, raiseOnly, patches, report, NULL, nil);
	// No mutation until every slice and command has passed validation.
	if (!error) {
		for (NSNumber *location in patches) {
			uint32_t value = patches[location].unsignedIntValue;
			memcpy((uint8_t *)map + location.unsignedLongLongValue, &value, sizeof(value));
		}
		if (patches.count && msync(map, size, MS_SYNC) != 0) error = [NSString stringWithFormat:@"Failed to flush binary: %s", strerror(errno)];
	}
	munmap(map, size);
	close(fd);
	return error;
}

NSString *LCPatchMachOFixupARM64eSlice(const char *path) {
	return PatchFile(path, 0, NO, nil);
}

NSString *LCPatchMachOForSDK26(const char *path) {
	return PatchFile(path, SDK_VERSION_26_0_0, NO, nil);
}

NSString *LCPatchMachOForIPhoneDuo(const char *path) {
	NSMutableString *report = [NSMutableString string];
	return PatchFile(path, SDK_VERSION_27_1_0, YES, report) ?: report;
}
