import AppKit
import Foundation
import Testing
@testable import TidyreelDesign

@Test("Artwork failures retain 1024 recently used URLs and release on pressure")
func artworkFailureEviction() async {
    let cache = ArtworkCache()
    let base = URL(fileURLWithPath: "/art")
    for n in 0..<1024 {
        await cache.recordNegativeResult(for: base.appendingPathComponent(String(n)), generation: 0)
    }
    #expect(await cache.isNegativelyCached(base.appendingPathComponent("0")))
    await cache.recordNegativeResult(for: base.appendingPathComponent("1024"), generation: 0)
    #expect(await !cache.isNegativelyCached(base.appendingPathComponent("1")))
    #expect(await cache.isNegativelyCached(base.appendingPathComponent("0")))
    await cache.releaseMemory()
    #expect(await !cache.isNegativelyCached(base.appendingPathComponent("1024")))
}

@Test("Thumbnail budget charges the decoded bitmap including row padding")
func thumbnailBitmapCost() throws {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 33, pixelsHigh: 17,
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
    let (image, cost) = try #require(ArtworkCache.downsample(data: bytes, maxPixelSize: 33))
    let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    #expect(cost == cg.bytesPerRow * cg.height)
    #expect(cost > bytes.count)
}

@Test("Disk pruning reaches its target over multiple bounded batches")
func boundedDiskPruning() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let bytes = Data(repeating: 7, count: 4096)
    var total: Int64 = 0
    for index in 0..<12 {
        let file = dir.appendingPathComponent(String(index))
        try bytes.write(to: file)
        let values = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
    }
    #expect(total > 0)
    ArtworkCache.pruneDiskCache(in: dir, maximumBytes: total - 1, targetBytes: 0, batchSize: 2)
    #expect(try fm.contentsOfDirectory(atPath: dir.path).isEmpty)
}
