import Foundation

/// One directory entry as returned by `getattrlistbulk(2)`.
struct BulkEntry {
    var name: String = ""
    var objectType: UInt32 = 0
    var deviceID: Int32 = 0
    var fileID: UInt64 = 0
    var allocatedSize: UInt64 = 0
    var linkCount: UInt32 = 1
    var accessTime: Date?

    var isDirectory: Bool { objectType == VDIR.rawValue }
    var isRegularFile: Bool { objectType == VREG.rawValue }
    var isSymlink: Bool { objectType == VLNK.rawValue }
}

/// Zero-allocation view into one entry inside `getattrlistbulk`'s kernel buffer.
///
/// Valid only for the duration of the `sink` callback. Lets the scanner fold small
/// single-link files without allocating a `String`, `Date`, or `FileNode` for them.
struct RawBulkEntry {
    let namePtr: UnsafePointer<CChar>
    let nameLength: Int
    let objectType: UInt32
    let deviceID: Int32
    let fileID: UInt64
    let allocatedSize: UInt64
    let linkCount: UInt32
    /// Unix epoch seconds, or `0` when absent / unrecorded.
    let accessTimeSec: Int

    var isDirectory: Bool { objectType == VDIR.rawValue }
    var isRegularFile: Bool { objectType == VREG.rawValue }
    var isSymlink: Bool { objectType == VLNK.rawValue }

    func makeName() -> String {
        String(cString: namePtr)
    }

    func makeAccessTime() -> Date? {
        accessTimeSec > 0 ? Date(timeIntervalSince1970: TimeInterval(accessTimeSec)) : nil
    }

    /// Checks a fixed ASCII suffix directly against the raw C string with zero allocation.
    func hasSuffix(_ suffix: StaticString) -> Bool {
        let suffixLen = suffix.utf8CodeUnitCount
        guard nameLength > suffixLen else { return false }
        let start = namePtr.advanced(by: nameLength - suffixLen)
        return suffix.withUTF8Buffer { buf in
            guard let base = buf.baseAddress else { return false }
            // Check last byte first to reject ~97% of filenames without calling memcmp.
            if UInt8(bitPattern: start[suffixLen - 1]) != base[suffixLen - 1] { return false }
            return memcmp(start, base, suffixLen) == 0
        }
    }
}

/// Wraps `getattrlistbulk(2)`, which returns many directory entries with their metadata in a
/// single syscall. The Foundation enumerator issues a `stat` per entry; on a volume with
/// millions of files that difference dominates total scan time.
///
/// The buffer layout is positional: fields appear in a fixed canonical order defined by the
/// kernel, not in the order requested. Parsing therefore has to follow that exact order, and
/// consult `ATTR_CMN_RETURNED_ATTRS` because a filesystem may decline to supply a field.
enum BulkDirectoryReader {

    /// 64 KB typically yields a few hundred entries per syscall — past this the returns flatten.
    static let bufferSize = 64 * 1024

    enum ReadError: Error {
        case cannotOpen(errno: Int32)
    }

    /// Outcome of reading an already-opened directory.
    enum ReadStatus: Equatable {
        case complete
        /// `getattrlistbulk` failed with a non-EINTR error; entries already emitted remain
        /// valid, and callers should flag the directory `.inaccessible`.
        case partialError(errno: Int32)
        case cancelled
    }

    /// Allocates one reusable bulk-read buffer for a worker thread.
    static func allocateBuffer(size: Int = bufferSize) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer.allocate(
            byteCount: size,
            alignment: MemoryLayout<UInt64>.alignment
        )
    }

    /// Reads every entry in `path` using a caller-owned `buffer` and zero-allocation raw
    /// entries. Symlinks are reported but never followed.
    @discardableResult
    static func read(
        path: String,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int = Self.bufferSize,
        isCancelled: () -> Bool = { false },
        into sink: (RawBulkEntry) -> Void
    ) throws -> ReadStatus {
        if isCancelled() { return .cancelled }

        // Retried on EINTR rather than reported as a failure. A directory whose open was
        // merely interrupted by a signal is perfectly readable, but the caller cannot tell
        // that apart from a denial and marks it unreadable — which both loses its contents
        // from the total and inflates the "N items could not be read" warning.
        var fd: Int32 = -1
        while true {
            if isCancelled() { return .cancelled }
            fd = open(path, O_RDONLY | O_DIRECTORY, 0)
            if fd >= 0 { break }
            if errno == EINTR { continue }
            throw ReadError.cannotOpen(errno: errno)
        }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_ACCTIME)
            | attrgroup_t(ATTR_CMN_FILEID)
        attrList.fileattr =
            attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        while true {
            if isCancelled() { return .cancelled }

            let count = withUnsafeMutablePointer(to: &attrList) { listPtr in
                getattrlistbulk(fd, listPtr, buffer, bufferSize, 0)
            }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                // Preserve partial-read error status rather than silently treating an error
                // as a normal end-of-directory.
                return .partialError(errno: code)
            }
            if count == 0 { return .complete }

            var cursor = buffer
            for _ in 0..<count {
                let entryLength = cursor.loadUnaligned(as: UInt32.self)
                if let entry = parseRaw(cursor) { sink(entry) }
                cursor = cursor.advanced(by: Int(entryLength))
            }
        }
    }

    /// Convenience overload allocating a temporary buffer and materialising `BulkEntry` values.
    @discardableResult
    static func read(path: String, into sink: (BulkEntry) -> Void) throws -> ReadStatus {
        let buffer = allocateBuffer()
        defer { buffer.deallocate() }
        return try read(path: path, buffer: buffer) { raw in
            sink(
                BulkEntry(
                    name: raw.makeName(),
                    objectType: raw.objectType,
                    deviceID: raw.deviceID,
                    fileID: raw.fileID,
                    allocatedSize: raw.allocatedSize,
                    linkCount: raw.linkCount,
                    accessTime: raw.makeAccessTime()
                )
            )
        }
    }

    /// Decodes a single entry without heap allocations.
    ///
    /// Every multi-byte read is unaligned: `getattrlistbulk` packs fields without inserting
    /// padding, so an `off_t` routinely lands on a 4-byte boundary. Aligned loads would be
    /// undefined behaviour here.
    private static func parseRaw(_ base: UnsafeRawPointer) -> RawBulkEntry? {
        var offset = MemoryLayout<UInt32>.size  // skip the leading entry length

        // ATTR_CMN_RETURNED_ATTRS is always first when requested, and states which of the
        // remaining fields are actually present.
        let returned = base.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
        offset += MemoryLayout<attribute_set_t>.size

        let common = returned.commonattr
        let file = returned.fileattr

        var namePtr: UnsafePointer<CChar>?
        var nameLength = 0
        var deviceID: Int32 = 0
        var objectType: UInt32 = 0
        var accessTimeSec = 0
        var fileID: UInt64 = 0
        var linkCount: UInt32 = 1
        var allocatedSize: UInt64 = 0

        // --- Common attributes, in kernel canonical order ---

        if common & attrgroup_t(ATTR_CMN_NAME) != 0 {
            let ref = base.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
            let ptr = base.advanced(by: offset + Int(ref.attr_dataoffset))
                .assumingMemoryBound(to: CChar.self)
            let maxLen = Int(ref.attr_length)
            if maxLen > 0, ptr.pointee != 0 {
                namePtr = ptr
                nameLength = strnlen(ptr, maxLen)
            }
            offset += MemoryLayout<attrreference_t>.size
        }

        if common & attrgroup_t(ATTR_CMN_DEVID) != 0 {
            deviceID = base.loadUnaligned(fromByteOffset: offset, as: dev_t.self)
            offset += MemoryLayout<dev_t>.size
        }

        if common & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            objectType = base.loadUnaligned(fromByteOffset: offset, as: fsobj_type_t.self)
            offset += MemoryLayout<fsobj_type_t>.size
        }

        if common & attrgroup_t(ATTR_CMN_ACCTIME) != 0 {
            let ts = base.loadUnaligned(fromByteOffset: offset, as: timespec.self)
            // Zero is the filesystem saying "no value", not 1970.
            if ts.tv_sec > 0 {
                accessTimeSec = ts.tv_sec
            }
            offset += MemoryLayout<timespec>.size
        }

        if common & attrgroup_t(ATTR_CMN_FILEID) != 0 {
            fileID = base.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            offset += MemoryLayout<UInt64>.size
        }

        // --- File attributes follow all common attributes; LINKCOUNT precedes ALLOCSIZE ---

        if file & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
            linkCount = base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            offset += MemoryLayout<UInt32>.size
        }

        if file & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
            let allocated = base.loadUnaligned(fromByteOffset: offset, as: off_t.self)
            allocatedSize = allocated > 0 ? UInt64(allocated) : 0
            offset += MemoryLayout<off_t>.size
        }

        // "." and ".." are never returned by getattrlistbulk, but an empty name means the
        // filesystem gave us something unusable — skip rather than create a nameless node.
        guard let validNamePtr = namePtr, nameLength > 0 else { return nil }
        return RawBulkEntry(
            namePtr: validNamePtr,
            nameLength: nameLength,
            objectType: objectType,
            deviceID: deviceID,
            fileID: fileID,
            allocatedSize: allocatedSize,
            linkCount: linkCount,
            accessTimeSec: accessTimeSec
        )
    }
}
