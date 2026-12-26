import UIKit
import CryptoKit

/// Cover art on disk, one downscaled JPEG per distinct image, with a byte-bounded,
/// size-bucketed in-memory cache and in-flight decode deduplication in front.
final class ArtworkCache: @unchecked Sendable {
    static let maxDimension: CGFloat = 600
    static let defaultMemoryCostLimit: Int = 64 * 1024 * 1024
    static var defaultDirectory: URL {
        Persistence.supportDirectory.appendingPathComponent("Artwork")
    }
    static let shared = ArtworkCache(directory: ArtworkCache.defaultDirectory)

    struct CacheKey: Hashable, Sendable {
        let key: String
        let pixelBucket: Int

        var nsKey: NSString {
            (pixelBucket == 0 ? key : "\(key)@\(pixelBucket)") as NSString
        }
    }

    private let directory: URL
    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inFlight: [CacheKey: Task<UIImage?, Never>] = [:]
    private var knownBucketsByKey: [String: Set<Int>] = [:]
    private var _diskDecodeCount: Int = 0
    private let decodeDelayHook: (@Sendable () -> Void)?

    init(
        directory: URL,
        memoryCostLimit: Int = ArtworkCache.defaultMemoryCostLimit,
        decodeDelayHook: (@Sendable () -> Void)? = nil
    ) {
        self.directory = directory
        self.decodeDelayHook = decodeDelayHook
        memory.totalCostLimit = memoryCostLimit
    }

    var memoryTotalCostLimit: Int {
        memory.totalCostLimit
    }

    var diskDecodeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _diskDecodeCount
    }

    /// Quantizes a requested pixel dimension into a reusable cache bucket.
    /// Returns `0` for full-size (up to `maxDimension`).
    static func pixelBucket(for targetPixelSize: CGFloat?) -> Int {
        guard let targetPixelSize, targetPixelSize.isFinite, targetPixelSize > 0 else {
            return 0
        }
        let bucket = max(32, Int(ceil(targetPixelSize / 32.0)) * 32)
        return bucket >= Int(Self.maxDimension) ? 0 : bucket
    }

    /// Approximate decoded bitmap memory cost in bytes for `NSCache.totalCostLimit`.
    static func decodedByteCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let width = Int((image.size.width * image.scale).rounded(.up))
        let height = Int((image.size.height * image.scale).rounded(.up))
        return max(1, width * height * 4)
    }

    private func fileURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).jpg") }

    /// Stores the image and returns its key, or nil if the data is not an image.
    @discardableResult
    func store(_ data: Data) -> String? {
        let key = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
        let url = fileURL(key)
        if FileManager.default.fileExists(atPath: url.path) { return key }
        guard var image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height) * image.scale
        if longest > Self.maxDimension {
            let ratio = Self.maxDimension / longest
            let target = CGSize(width: image.size.width * image.scale * ratio, height: image.size.height * image.scale * ratio)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            image = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try jpeg.write(to: url, options: .atomic) } catch { return nil }
        return key
    }

    /// Synchronous memory-only lookup. Checks the requested bucket first and falls back to full-size if already warm.
    func cachedImage(forKey key: String, targetPixelSize: CGFloat? = nil) -> UIImage? {
        let bucket = Self.pixelBucket(for: targetPixelSize)
        if let exact = memory.object(forKey: CacheKey(key: key, pixelBucket: bucket).nsKey) {
            return exact
        }
        if bucket != 0 {
            return memory.object(forKey: CacheKey(key: key, pixelBucket: 0).nsKey)
        }
        return nil
    }

    /// Asynchronous off-main decode with bucketed thumbnail sizing and in-flight deduplication.
    func loadImage(forKey key: String, targetPixelSize: CGFloat? = nil) async -> UIImage? {
        let bucket = Self.pixelBucket(for: targetPixelSize)
        let cacheKey = CacheKey(key: key, pixelBucket: bucket)
        if let cached = memory.object(forKey: cacheKey.nsKey) {
            return cached
        }
        let task = acquireInFlightTask(for: cacheKey, key: key, pixelBucket: bucket)
        return await task.value
    }

    private func acquireInFlightTask(
        for cacheKey: CacheKey,
        key: String,
        pixelBucket: Int
    ) -> Task<UIImage?, Never> {
        lock.withLock {
            if let existing = inFlight[cacheKey] {
                return existing
            }
            let created = Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                let decoded = self.decodeAndCache(forKey: key, pixelBucket: pixelBucket)
                self.removeInFlightTask(for: cacheKey)
                return decoded
            }
            inFlight[cacheKey] = created
            return created
        }
    }

    private func removeInFlightTask(for cacheKey: CacheKey) {
        lock.withLock {
            _ = inFlight.removeValue(forKey: cacheKey)
        }
    }

    /// Backward-compatible synchronous full-size image load.
    func image(forKey key: String) -> UIImage? {
        let cacheKey = CacheKey(key: key, pixelBucket: 0)
        if let cached = memory.object(forKey: cacheKey.nsKey) {
            return cached
        }
        return decodeAndCache(forKey: key, pixelBucket: 0)
    }

    private func decodeAndCache(forKey key: String, pixelBucket: Int) -> UIImage? {
        let cacheKey = CacheKey(key: key, pixelBucket: pixelBucket)
        if let cached = memory.object(forKey: cacheKey.nsKey) {
            return cached
        }

        let path = fileURL(key).path
        guard let raw = UIImage(contentsOfFile: path) else { return nil }

        lock.lock()
        _diskDecodeCount += 1
        lock.unlock()

        decodeDelayHook?()

        let prepared: UIImage
        if pixelBucket > 0 {
            let pixelW = raw.size.width * raw.scale
            let pixelH = raw.size.height * raw.scale
            let longest = max(pixelW, pixelH)
            if longest > CGFloat(pixelBucket), longest > 0 {
                let ratio = CGFloat(pixelBucket) / longest
                let target = CGSize(
                    width: max(1, (pixelW * ratio).rounded()),
                    height: max(1, (pixelH * ratio).rounded())
                )
                prepared = raw.preparingThumbnail(of: target) ?? raw.preparingForDisplay() ?? raw
            } else {
                prepared = raw.preparingForDisplay() ?? raw
            }
        } else {
            prepared = raw.preparingForDisplay() ?? raw
        }

        let cost = Self.decodedByteCost(for: prepared)
        memory.setObject(prepared, forKey: cacheKey.nsKey, cost: cost)
        lock.lock()
        knownBucketsByKey[key, default: []].insert(pixelBucket)
        lock.unlock()
        return prepared
    }

    func data(forKey key: String) -> Data? {
        let url = fileURL(key)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    /// Deletes stored images that no track refers to any more.
    func prune(keeping keys: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            let stem = file.deletingPathExtension().lastPathComponent
            guard !keys.contains(stem) else { continue }
            lock.lock()
            let buckets = knownBucketsByKey.removeValue(forKey: stem) ?? [0]
            lock.unlock()
            memory.removeObject(forKey: CacheKey(key: stem, pixelBucket: 0).nsKey)
            for bucket in buckets {
                memory.removeObject(forKey: CacheKey(key: stem, pixelBucket: bucket).nsKey)
            }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
