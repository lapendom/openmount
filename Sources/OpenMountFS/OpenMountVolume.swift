// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import FSKit
import os

/// The OpenMount passthrough volume: presents the NFS staging mount as
/// a LOCAL disk. Every operation maps 1:1 to a Darwin call on the
/// staging path, so the volume inherits the full behavior of the
/// OpenMount engine below it (rclone VFS, upload drain, patient soft
/// NFS) while Finder and applications see a local volume.
final class OpenMountVolume: FSVolume {
    let sourceRoot: String
    private let logger = Logger(subsystem: "org.openmount.app", category: "fskit")

    /// Open file descriptors for cleanup at teardown.
    private var openItems: [FSItem.Identifier: OMFSItem] = [:]
    private let openItemsLock = NSLock()

    init(sourceRoot: String) {
        self.sourceRoot = sourceRoot
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in sourceRoot.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let bytes: [UInt8] = [
            UInt8(truncatingIfNeeded: hash), UInt8(truncatingIfNeeded: hash >> 8),
            UInt8(truncatingIfNeeded: hash >> 16), UInt8(truncatingIfNeeded: hash >> 24),
            UInt8(truncatingIfNeeded: hash >> 32), UInt8(truncatingIfNeeded: hash >> 40),
            0x4F, 0x53, 0x4B, 0x49, 0x54, 0x00, 0x00, 0x01,
            UInt8(truncatingIfNeeded: hash >> 48), UInt8(truncatingIfNeeded: hash >> 56),
        ]
        let uuid = uuid_t(
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])
        super.init(
            volumeID: FSVolume.Identifier(uuid: UUID(uuid: uuid)),
            volumeName: FSFileName(string: "OpenMount")
        )
    }

    /// The absolute staging path of an item.
    private func absolutePath(_ item: OMFSItem) -> String {
        item.relativePath.isEmpty
            ? sourceRoot
            : sourceRoot + "/" + item.relativePath
    }

    private func requireItem(_ item: FSItem) throws -> OMFSItem {
        guard let item = item as? OMFSItem else {
            throw fs_errorForPOSIXError(POSIXError.EIO.rawValue)
        }
        return item
    }
}

// MARK: - Path configuration

extension OpenMountVolume: FSVolume.PathConfOperations {
    var maximumLinkCount: Int { 32 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { false }
    var truncatesLongNames: Bool { false }
    var maximumXattrSize: Int { 128 * 1024 }
    var maximumFileSize: UInt64 { UInt64.max }
}

// MARK: - Required volume operations

extension OpenMountVolume: FSVolume.Operations {
    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        capabilities.supportsHardLinks = true
        capabilities.supportsSymbolicLinks = true
        capabilities.supportsPersistentObjectIDs = true
        capabilities.doesNotSupportVolumeSizes = false
        capabilities.supportsHiddenFiles = true
        capabilities.supports64BitObjectIDs = true
        capabilities.caseFormat = .insensitiveCasePreserving
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        var st = statfs()
        if statfs(sourceRoot, &st) == 0 {
            let result = FSStatFSResult(fileSystemTypeName: "OpenMount")
            result.blockSize = Int(st.f_bsize)
            result.ioSize = Int(st.f_iosize)
            result.totalBlocks = st.f_blocks
            result.availableBlocks = st.f_bavail
            result.freeBlocks = st.f_bfree
            result.totalFiles = st.f_files
            result.freeFiles = st.f_ffree
            return result
        }
        let result = FSStatFSResult(fileSystemTypeName: "OpenMount")
        result.blockSize = 4096
        result.ioSize = 65536
        return result
    }

    func activate(options: FSTaskOptions) async throws -> FSItem {
        logger.info("activate \(self.sourceRoot, privacy: .public)")
        return OMFSItem(relativePath: "", name: FSFileName(string: "/"))
    }

    func deactivate(options: FSDeactivateOptions = []) async throws {
        logger.info("deactivate")
        openItemsLock.lock()
        let items = openItems.values
        openItems.removeAll()
        openItemsLock.unlock()
        for item in items where item.fileDescriptor >= 0 {
            close(item.fileDescriptor)
            item.fileDescriptor = -1
        }
    }

    func mount(options: FSTaskOptions) async throws {
        logger.info("mount on \(self.sourceRoot, privacy: .public)")
    }

    func unmount() async {
        logger.info("unmount")
    }

    func synchronize(flags: FSSyncFlags) async throws {}

    func lookupItem(
        named name: FSFileName,
        inDirectory directory: FSItem
    ) async throws -> (FSItem, FSFileName) {
        let directory = try requireItem(directory)
        guard let nameString = name.string else {
            throw fs_errorForPOSIXError(POSIXError.ENOENT.rawValue)
        }
        let childPath = directory.relativePath.isEmpty
            ? nameString
            : directory.relativePath + "/" + nameString
        var st = stat()
        guard stat(sourceRoot + "/" + childPath, &st) == 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.ENOENT.rawValue : errno)
        }
        let item = OMFSItem(relativePath: childPath, name: name)
        return (item, name)
    }

    func attributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem
    ) async throws -> FSItem.Attributes {
        let item = try requireItem(item)
        var st = stat()
        guard stat(absolutePath(item), &st) == 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.ENOENT.rawValue : errno)
        }
        let attributes = FSItem.Attributes()
        Self.apply(stat: st, to: attributes, id: item.itemID)
        return attributes
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem
    ) async throws -> FSItem.Attributes {
        let item = try requireItem(item)
        let path = absolutePath(item)

        if newAttributes.isValid(FSItem.Attribute.mode) {
            chmod(path, UInt16(newAttributes.mode & 0o7777))
        }
        if newAttributes.isValid(FSItem.Attribute.uid) || newAttributes.isValid(FSItem.Attribute.gid) {
            chown(path, newAttributes.uid, newAttributes.gid)
        }
        if newAttributes.isValid(FSItem.Attribute.flags) {
            chflags(path, UInt32(newAttributes.flags))
        }
        if newAttributes.isValid(FSItem.Attribute.modifyTime)
            || newAttributes.isValid(FSItem.Attribute.accessTime) {
            var times = [timespec(), timespec()]
            if newAttributes.isValid(FSItem.Attribute.accessTime) {
                times[0] = newAttributes.accessTime
            }
            if newAttributes.isValid(FSItem.Attribute.modifyTime) {
                times[1] = newAttributes.modifyTime
            }
            times.withUnsafeBufferPointer { buffer in
                _ = utimensat(AT_FDCWD, path, buffer.baseAddress, 0)
            }
        }

        var st = stat()
        guard stat(path, &st) == 0 else {
            throw fs_errorForPOSIXError(POSIXError.EIO.rawValue)
        }
        let attributes = FSItem.Attributes()
        Self.apply(stat: st, to: attributes, id: item.itemID)
        return attributes
    }

    func reclaimItem(_ item: FSItem) async throws {
        if let item = item as? OMFSItem {
            if item.fileDescriptor >= 0 {
                close(item.fileDescriptor)
                item.fileDescriptor = -1
            }
            openItemsLock.lock()
            openItems[item.itemID] = nil
            openItemsLock.unlock()
        }
    }

    func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest
    ) async throws -> (FSItem, FSFileName) {
        let directory = try requireItem(directory)
        guard let nameString = name.string else {
            throw fs_errorForPOSIXError(POSIXError.EINVAL.rawValue)
        }
        let childPath = directory.relativePath.isEmpty
            ? nameString
            : directory.relativePath + "/" + nameString
        let path = sourceRoot + "/" + childPath

        switch type {
        case .file:
            // Swift cannot import open(2)'s variadic mode form; create
            // then chmod.
            let fd = open(path, O_CREAT | O_WRONLY | O_EXCL)
            guard fd >= 0 else {
                throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
            }
            fchmod(fd, UInt16(newAttributes.mode & 0o7777))
            close(fd)
        case .directory:
            guard mkdir(path, UInt16(newAttributes.mode & 0o7777)) == 0 else {
                throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
            }
        default:
            throw fs_errorForPOSIXError(POSIXError.ENOTSUP.rawValue)
        }

        let item = OMFSItem(relativePath: childPath, name: name)
        return (item, name)
    }

    func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName
    ) async throws -> (FSItem, FSFileName) {
        let directory = try requireItem(directory)
        guard let nameString = name.string,
              let contentsString = contents.string else {
            throw fs_errorForPOSIXError(POSIXError.EINVAL.rawValue)
        }
        let childPath = directory.relativePath.isEmpty
            ? nameString
            : directory.relativePath + "/" + nameString
        guard symlink(contentsString, sourceRoot + "/" + childPath) == 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        let item = OMFSItem(relativePath: childPath, name: name)
        return (item, name)
    }

    func readSymbolicLink(_ item: FSItem) async throws -> FSFileName {
        let item = try requireItem(item)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(absolutePath(item), &buffer, buffer.count - 1)
        guard length >= 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        let target = String(cString: buffer)
        return FSFileName(string: target)
    }

    func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem
    ) async throws -> FSFileName {
        let item = try requireItem(item)
        let directory = try requireItem(directory)
        guard let nameString = name.string else {
            throw fs_errorForPOSIXError(POSIXError.EINVAL.rawValue)
        }
        let childPath = directory.relativePath.isEmpty
            ? nameString
            : directory.relativePath + "/" + nameString
        guard link(absolutePath(item), sourceRoot + "/" + childPath) == 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        return name
    }

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem
    ) async throws {
        let item = try requireItem(item)
        let path = absolutePath(item)
        var st = stat()
        guard stat(path, &st) == 0 else {
            throw fs_errorForPOSIXError(POSIXError.ENOENT.rawValue)
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            guard rmdir(path) == 0 else {
                throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
            }
        } else {
            guard unlink(path) == 0 else {
                throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
            }
        }
    }

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?
    ) async throws -> FSFileName {
        let item = try requireItem(item)
        let destinationDirectory = try requireItem(destinationDirectory)
        guard let destinationString = destinationName.string else {
            throw fs_errorForPOSIXError(POSIXError.EINVAL.rawValue)
        }
        let destinationPath = destinationDirectory.relativePath.isEmpty
            ? destinationString
            : destinationDirectory.relativePath + "/" + destinationString
        guard rename(absolutePath(item), sourceRoot + "/" + destinationPath) == 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        return destinationName
    }

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker
    ) async throws -> FSDirectoryVerifier {
        let directory = try requireItem(directory)
        guard let dir = opendir(absolutePath(directory)) else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.ENOENT.rawValue : errno)
        }
        defer { closedir(dir) }

        if cookie != FSDirectoryCookie(0) {
            seekdir(dir, Int(truncatingIfNeeded: cookie.rawValue))
        }

        while true {
            let entry = readdir(dir)
            guard let entry else { break }
            let entryPointee = entry.pointee
            let name = withUnsafeBytes(of: entryPointee.d_name) { raw -> String? in
                guard let base = raw.baseAddress else { return nil }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            guard let name, name != "." && name != ".." else { continue }

            let nextCookie = FSDirectoryCookie(UInt64(bitPattern: Int64(telldir(dir))))
            let childPath = directory.relativePath.isEmpty
                ? name
                : directory.relativePath + "/" + name
            let childID = FSItem.Identifier(rawValue: OMFSItem.pathHash(childPath)) ?? .invalid

            var entryAttributes: FSItem.Attributes?
            if attributes != nil {
                var st = stat()
                if stat(sourceRoot + "/" + childPath, &st) == 0 {
                    let attrs = FSItem.Attributes()
                    Self.apply(stat: st, to: attrs, id: childID)
                    entryAttributes = attrs
                }
            }

            _ = packer.packEntry(
                name: FSFileName(string: name),
                itemType: Self.itemType(dType: entryPointee.d_type),
                itemID: childID,
                nextCookie: nextCookie,
                attributes: entryAttributes
            )
        }

        return FSDirectoryVerifier(0)
    }

    // MARK: Shared helpers

    static func itemType(dType: UInt8) -> FSItem.ItemType {
        switch dType {
        case UInt8(DT_DIR): return .directory
        case UInt8(DT_LNK): return .symlink
        default: return .file
        }
    }

    static func apply(stat st: stat, to attributes: FSItem.Attributes, id: FSItem.Identifier) {
        attributes.fileID = id
        attributes.uid = st.st_uid
        attributes.gid = st.st_gid
        attributes.mode = UInt32(st.st_mode)
        attributes.size = UInt64(st.st_size)
        attributes.allocSize = UInt64(st.st_blocks) * 512
        attributes.linkCount = UInt32(st.st_nlink)
        attributes.flags = UInt32(st.st_flags)

        let access = timespec(tv_sec: st.st_atimespec.tv_sec, tv_nsec: st.st_atimespec.tv_nsec)
        let modify = timespec(tv_sec: st.st_mtimespec.tv_sec, tv_nsec: st.st_mtimespec.tv_nsec)
        let status = timespec(tv_sec: st.st_ctimespec.tv_sec, tv_nsec: st.st_ctimespec.tv_nsec)
        attributes.accessTime = access
        attributes.modifyTime = modify
        attributes.changeTime = status
        attributes.birthTime = timespec(tv_sec: st.st_birthtimespec.tv_sec, tv_nsec: st.st_birthtimespec.tv_nsec)
        attributes.addedTime = access
    }
}

// MARK: - Open / close

extension OpenMountVolume: FSVolume.OpenCloseOperations {
    func openItem(_ item: FSItem, modes: FSVolume.OpenModes) async throws {
        // Descriptors open lazily at first I/O with the full mode set;
        // this hook only records the item for teardown.
        guard let item = item as? OMFSItem else {
            throw fs_errorForPOSIXError(POSIXError.EIO.rawValue)
        }
        openItemsLock.lock()
        openItems[item.itemID] = item
        openItemsLock.unlock()
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes) async throws {
        guard let item = item as? OMFSItem else { return }
        if item.fileDescriptor >= 0 {
            close(item.fileDescriptor)
            item.fileDescriptor = -1
        }
        openItemsLock.lock()
        openItems[item.itemID] = nil
        openItemsLock.unlock()
    }
}

// MARK: - Read / write passthrough

extension OpenMountVolume: FSVolume.ReadWriteOperations {
    private func ensureDescriptor(_ item: OMFSItem, writing: Bool) throws -> Int32 {
        if item.fileDescriptor >= 0 { return item.fileDescriptor }
        let fd = open(absolutePath(item), O_RDWR)
        guard fd >= 0 else {
            // Read-only remotes: fall back to a read descriptor.
            if !writing {
                let ro = open(absolutePath(item), O_RDONLY)
                guard ro >= 0 else {
                    throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
                }
                item.fileDescriptor = ro
                return ro
            }
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        item.fileDescriptor = fd
        return fd
    }

    func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer
    ) async throws -> Int {
        let item = try requireItem(item)
        let fd = try ensureDescriptor(item, writing: false)
        var bytesRead: Int = 0
        _ = buffer.withUnsafeMutableBytes { destination in
            guard let base = destination.baseAddress else { return }
            bytesRead = pread(fd, base, length, offset)
        }
        // A failed read (EIO when the staging server dies, EBADF, EACCES)
        // MUST throw, not return 0: returning 0 signals end-of-file to
        // VFS, silently truncating files and reporting success.
        guard bytesRead >= 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        return bytesRead
    }

    func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t
    ) async throws -> Int {
        let item = try requireItem(item)
        let fd = try ensureDescriptor(item, writing: true)
        let written = contents.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return pwrite(fd, base, raw.count, offset)
        }
        guard written >= 0 else {
            throw fs_errorForPOSIXError(errno == 0 ? POSIXError.EIO.rawValue : errno)
        }
        return written
    }
}

// MARK: - Extended attributes passthrough

extension OpenMountVolume: FSVolume.XattrOperations {
    func xattr(named name: FSFileName, of item: FSItem) async throws -> Data {
        let item = try requireItem(item)
        guard let nameString = name.string else { return Data() }
        let size = getxattr(absolutePath(item), nameString, nil, 0, 0, 0)
        guard size > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(absolutePath(item), nameString, &buffer, buffer.count, 0, 0)
        guard read > 0 else { return Data() }
        return Data(buffer.prefix(read))
    }

    func setXattr(
        named name: FSFileName,
        to value: Data?,
        on item: FSItem,
        policy: FSVolume.SetXattrPolicy
    ) async throws {
        let item = try requireItem(item)
        guard let nameString = name.string else { return }
        let path = absolutePath(item)
        if let value {
            value.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                _ = setxattr(
                    path, nameString, raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1),
                    raw.count, 0, 0)
            }
        } else {
            removexattr(path, nameString, 0)
        }
    }

    func xattrs(of item: FSItem) async throws -> [FSFileName] {
        let item = try requireItem(item)
        let size = listxattr(absolutePath(item), nil, 0, 0)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let used = listxattr(absolutePath(item), &buffer, buffer.count, 0)
        guard used > 0 else { return [] }
        // listxattr returns NUL-separated names; String(cString:) stops
        // at the first NUL. Decode the full buffer up to `used` bytes,
        // then split on NUL and drop the trailing empty component.
        let data = Data(bytes: buffer, count: used)
        let names = String(decoding: data, as: UTF8.self)
        return names.split(separator: "\0", omittingEmptySubsequences: true)
            .map { FSFileName(string: String($0)) }
    }
}
