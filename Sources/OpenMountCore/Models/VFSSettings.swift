import Foundation

/// The VFS cache configuration for a drive: how rclone's virtual
/// filesystem caches reads and writes locally.
struct VFSSettings: Codable, Equatable {
    var cacheMode: VFSMode = .full
    /// --vfs-cache-max-size in gigabytes. nil = no limit.
    var cacheMaxSizeGB: Int? = 5
    /// --vfs-cache-max-age in hours. nil = rclone default.
    var cacheMaxAgeHours: Int? = 24
    /// --dir-cache-time in minutes.
    var dirCacheTimeMinutes: Int = 30
    /// --vfs-read-chunk-size in megabytes: the smallest remote-read unit.
    /// 1 MB keeps Finder's thumbnail reads (64-512 KB) cheap - with the
    /// old 32 MB chunks every previewed image pulled 32 MB. Sequential
    /// streams still run fast: chunks double per read up to
    /// read-chunk-size-limit (64 MB).
    var readChunkSizeMB: Int = 1
    /// --vfs-read-ahead in megabytes (full cache mode only).
    /// nil = no read-ahead: 256M of prefetch saturates slow links and
    /// queues every interactive op behind bulk fetches (the Finder-stuck
    /// bug). Opt in for sequential media streaming.
    var readAheadMB: Int?
    /// --vfs-write-back in seconds.
    var writeBackSeconds: Int = 5
    /// --noapplexattr: skip com.apple.* extended attributes so Finder
    /// metadata chatter never round-trips to the cloud.
    /// (--noappledouble, which ignores .DS_Store and ._ AppleDouble files,
    /// is on by default in rclone.)
    var ignoreAppleXattr: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cacheMode = try c.decodeIfPresent(VFSMode.self, forKey: .cacheMode) ?? .full
        cacheMaxSizeGB = try c.decodeIfPresent(Int.self, forKey: .cacheMaxSizeGB) ?? 5
        cacheMaxAgeHours = try c.decodeIfPresent(Int.self, forKey: .cacheMaxAgeHours) ?? 24
        dirCacheTimeMinutes = try c.decodeIfPresent(Int.self, forKey: .dirCacheTimeMinutes) ?? 30
        readChunkSizeMB = try c.decodeIfPresent(Int.self, forKey: .readChunkSizeMB) ?? 1
        readAheadMB = try c.decodeIfPresent(Int.self, forKey: .readAheadMB)
        // Migration: configs saved under the OLD defaults carry them
        // explicitly (chunk 32 MB, read-ahead 256 MB - the value the
        // nil-default fix already calls the Finder-stuck bug). Remap the
        // old defaults to the smooth-browsing values so existing drives
        // get thumbnail-sized reads without a manual edit; custom values
        // survive untouched.
        if readChunkSizeMB == 32 {
            readChunkSizeMB = 1
        }
        if readAheadMB == 256 {
            readAheadMB = nil
        }
        writeBackSeconds = try c.decodeIfPresent(Int.self, forKey: .writeBackSeconds) ?? 5
        ignoreAppleXattr = try c.decodeIfPresent(Bool.self, forKey: .ignoreAppleXattr) ?? true
    }
}
