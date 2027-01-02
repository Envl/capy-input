import Darwin
import Foundation

/// Exact collocation scores from a Rime Darts grammar (`Rime::Grammar/1.0`).
/// The file stays read-only and demand-mapped for this reader's lifetime.
final class ChineseCollocationGrammar: Sendable {
    static let noFeatures: [Float] = [0, 0, 0, 0, 0]

    /// Locate an installed Squirrel / Wanxiang grammar file if present on macOS.
    static func defaultMacGrammarURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Rime/capy-repair.gram"),
            home.appendingPathComponent("Library/Rime/wanxiang-lts-zh-hans.gram"),
            home.appendingPathComponent("Library/Application Support/Rime/Models/wanxiang-lts-zh-hans.gram"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static let signature = Array("Rime::Grammar/1.0".utf8)
    private static let relativeOffsetField = 40
    private static let maxOrder = 6
    private static let maxTitleCount = 32

    private let file: Data
    private let unitsOffset: Int
    private let unitCount: Int

    init?(url: URL) {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let fileSize = Int(exactly: info.st_size), fileSize >= 48,
              let mapping = mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, fd, 0),
              mapping != MAP_FAILED else { return nil }
        let file = Data(bytesNoCopy: mapping, count: fileSize, deallocator: .unmap)
        let layout = file.withUnsafeBytes { bytes -> (offset: Int, count: Int)? in
            guard bytes.prefix(Self.signature.count).elementsEqual(Self.signature),
                  bytes[Self.signature.count] == 0 else { return nil }
            let count = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 36, as: UInt32.self)))
            let relative = Int(Int32(littleEndian: bytes.loadUnaligned(
                fromByteOffset: Self.relativeOffsetField, as: Int32.self
            )))
            let offset = Self.relativeOffsetField + relative
            guard offset >= 44, offset.isMultiple(of: 4), offset <= fileSize,
                  count > 0, count <= (fileSize - offset) / 4 else { return nil }
            let root = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            guard root & 0x8000_00FF == 0, Self.offset(of: root) < count else { return nil }
            return (offset, count)
        }
        guard let layout else { return nil }
        self.file = file
        unitsOffset = layout.offset
        unitCount = layout.count
    }

    private static func offset(of unit: UInt32) -> Int {
        Int((unit >> 10) << ((unit & 0x200) >> 6))
    }

    private static func keyBytes(for scalar: Unicode.Scalar) -> UInt16 {
        let value = scalar.value
        guard (0x4000..<0xA000).contains(value) else { return 0 }
        let high = (value >> 8) + 0x40
        let low = value & 0xFF
        if low == 0 { return UInt16(0xE100 | high) }
        return UInt16((high << 8) | low)
    }

    private struct Trie {
        let bytes: UnsafeRawBufferPointer
        let start: Int
        let count: Int

        func unit(at index: Int) -> UInt32? {
            guard index < count else { return nil }
            return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: start + index * 4, as: UInt32.self))
        }

        func walk(_ keys: [UInt16], from start: Int, to limit: Int, visit: (Int, UInt32) -> Void) {
            guard var node = unit(at: 0) else { return }
            var index = 0
            for end in start..<limit {
                let key = keys[end]
                guard key != 0 else { break }
                let high = UInt32(key >> 8)
                index ^= ChineseCollocationGrammar.offset(of: node) ^ Int(high)
                guard let highNode = unit(at: index), highNode & 0x8000_00FF == high else { break }
                let low = UInt32(key & 0xFF)
                index ^= ChineseCollocationGrammar.offset(of: highNode) ^ Int(low)
                guard let lowNode = unit(at: index), lowNode & 0x8000_00FF == low else { break }
                node = lowNode
                if node & 0x100 != 0,
                   let leaf = unit(at: index ^ ChineseCollocationGrammar.offset(of: node)),
                   leaf & 0x8000_0000 != 0 {
                    let score = leaf & 0x7FFF_FFFF
                    if score > 0 { visit(end + 1, score) }
                }
            }
        }
    }

    /// Mean and weakest boundary support, mean bigram score, segmentation score,
    /// and committed-context crossing support.
    func features(title: String, before: String) -> [Float] {
        let keys = title.unicodeScalars.prefix(Self.maxTitleCount + 1).map(Self.keyBytes(for:))
        let length = keys.count
        guard length > 0, length <= Self.maxTitleCount else { return Self.noFeatures }
        let context = before.unicodeScalars.reversed()
            .prefix(4)
            .prefix { (0x3400...0x9FFF).contains($0.value) }
            .reversed()
            .map(Self.keyBytes(for:))

        return file.withUnsafeBytes { bytes in
            let trie = Trie(bytes: bytes, start: unitsOffset, count: unitCount)
            var support = [Float](repeating: 0, count: length - 1)
            var best = [Float](repeating: 0, count: length + 1)
            var bigrams = -Float(length - 1)
            for start in keys.indices {
                best[start + 1] = max(best[start + 1], best[start])
                trie.walk(keys, from: start, to: min(length, start + Self.maxOrder)) { end, raw in
                    let edges = end - start - 1
                    guard edges > 0 else { return }
                    let scaled = Float(raw) / 10_000 - 8
                    if edges == 1 { bigrams += scaled + 1 }
                    let score = max(0, scaled) / sqrt(Float(edges))
                    best[end] = max(best[end], best[start] + score)
                    for boundary in start..<(end - 1) {
                        support[boundary] = max(support[boundary], score)
                    }
                }
            }

            var crossing: Float = 0
            if !context.isEmpty {
                let join = context.count
                let head: [UInt16] = context + keys.prefix(Self.maxOrder - 1)
                for start in context.indices {
                    trie.walk(head, from: start, to: min(head.count, start + Self.maxOrder)) { end, raw in
                        guard end > join else { return }
                        let score = (Float(raw) / 10_000 - 8) / sqrt(Float(end - start - 1))
                        crossing = max(crossing, score)
                    }
                }
            }
            let boundaryCount = Float(max(1, length - 1))
            return [
                support.reduce(0, +) / boundaryCount,
                support.min() ?? 0,
                bigrams / boundaryCount,
                best[length] / Float(length),
                crossing,
            ]
        }
    }
}
