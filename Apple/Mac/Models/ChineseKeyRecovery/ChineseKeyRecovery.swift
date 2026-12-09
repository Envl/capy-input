import Foundation

/// Off-main actor owning read-only memory-mapped phonetic and character models for
/// Full Pinyin and double-pinyin typo and abbreviation recovery. Neural Stage-2 scoring
/// delegates to the shared `NativeContextualTeacher` actor so only one `CapyContextTeacher`
/// scratch instance (~3.6 MB dirty heap) is ever resident in the keyboard extension.
actor ChineseKeyRecovery {
    static let shared = ChineseKeyRecovery()

    enum Layout: Int32, Sendable {
        case fullPinyin = 0
        case xiaohe = 1
        case microsoft = 2

        init?(field: Substring) {
            guard let number = Int32(field) else { return nil }
            self.init(rawValue: number)
        }
    }

    struct Proposals: Sendable {
        fileprivate let rawStruct: CapyKeyRecoveryProposals
        let codes: [String]
        var peakMinusLiteral: Double { rawStruct.peak_minus_lit }
    }

    struct Offer: Sendable {
        let title: String
        let code: String
        let previewRank: Int
    }

    struct Decision: Sendable {
        let promoted: Offer?
        let extras: [Offer]
    }

    private final class Handle {
        let pointer: OpaquePointer

        init?(folder: URL) {
            let phonetic = folder.appendingPathComponent("phonetic.bin").path
            let characters = folder.appendingPathComponent("characters.bin").path
            guard FileManager.default.fileExists(atPath: phonetic),
                  FileManager.default.fileExists(atPath: characters),
                  let opened = capy_key_recovery_open(phonetic, characters) else { return nil }
            self.pointer = opened
        }

        deinit {
            capy_key_recovery_close(pointer)
        }
    }

    private let explicitFolder: URL?
    private let teacher: NativeContextualTeacher
    private var handle: Handle?
    private var attemptedLoad = false

    init(folder: URL? = nil, teacher: NativeContextualTeacher = .shared) {
        self.explicitFolder = folder
        self.teacher = teacher
    }

    private static func defaultFolder() -> URL {
        if let resources = Bundle.main.resourceURL?.appendingPathComponent("Models", isDirectory: true),
           FileManager.default.fileExists(atPath: resources.appendingPathComponent("phonetic.bin").path) {
            return resources
        }
        return Bundle.main.bundleURL.appendingPathComponent("Models", isDirectory: true)
    }

    private func ensureLoaded() -> OpaquePointer? {
        if !attemptedLoad {
            attemptedLoad = true
            handle = Handle(folder: explicitFolder ?? Self.defaultFolder())
        }
        return handle?.pointer
    }

    var isAvailable: Bool {
        ensureLoaded() != nil
    }

    func prewarm() {
        guard !Task.isCancelled else { return }
        _ = ensureLoaded()
    }

    func evict() {
        handle = nil
        attemptedLoad = false
    }

    func propose(raw: String, layout: Layout) -> Proposals? {
        guard !Task.isCancelled, (3...64).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (97...122).contains($0) || (layout == .microsoft && $0 == 59) }),
              let model = ensureLoaded() else { return nil }
        var cProposals = CapyKeyRecoveryProposals()
        let ok = raw.withCString { cRaw in
            capy_key_recovery_propose(model, cRaw, layout.rawValue, &cProposals)
        }
        guard ok == 1 else { return nil }
        let count = Int(cProposals.shortlist_count)
        guard count > 0 else { return Proposals(rawStruct: cProposals, codes: []) }
        var codes = [String]()
        codes.reserveCapacity(count)
        withUnsafeBytes(of: &cProposals.shortlist_codes) { rawBuf in
            for i in 0..<count {
                let start = i * 96
                let slice = rawBuf[start..<(start + 96)]
                let end = slice.firstIndex(of: 0) ?? (start + 96)
                codes.append(String(decoding: rawBuf[start..<end], as: UTF8.self))
            }
        }
        return Proposals(rawStruct: cProposals, codes: codes)
    }

    private static func withFlattenedPointers<R>(
        raw: String,
        leadTitle: String,
        previews: [[String]],
        nativeTitles: [String],
        body: (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<UnsafePointer<CChar>?>?, Int32) -> R
    ) -> R {
        let slotCount = previews.count * 3
        let nativeSlice = Array(nativeTitles.prefix(8))
        let totalStrings = slotCount + nativeSlice.count
        var utf8Buffers: [[CChar]] = []
        utf8Buffers.reserveCapacity(totalStrings)
        for group in previews {
            for rank in 0..<3 {
                if rank < group.count, !group[rank].isEmpty {
                    utf8Buffers.append(Array(group[rank].utf8CString))
                } else {
                    utf8Buffers.append([])
                }
            }
        }
        for title in nativeSlice {
            if !title.isEmpty {
                utf8Buffers.append(Array(title.utf8CString))
            } else {
                utf8Buffers.append([])
            }
        }
        return raw.withCString { cRaw in
            leadTitle.withCString { cLead in
                var ptrs = [UnsafePointer<CChar>?](repeating: nil, count: totalStrings)
                func invoke(_ idx: Int) -> R {
                    if idx == totalStrings {
                        return ptrs.withUnsafeBufferPointer { buf in
                            let base = buf.baseAddress!
                            let nativeBase = nativeSlice.isEmpty ? nil : base.advanced(by: slotCount)
                            return body(cRaw, cLead, base, nativeBase, Int32(nativeSlice.count))
                        }
                    }
                    if utf8Buffers[idx].isEmpty {
                        ptrs[idx] = nil
                        return invoke(idx + 1)
                    }
                    return utf8Buffers[idx].withUnsafeBufferPointer { strBuf in
                        ptrs[idx] = strBuf.baseAddress
                        return invoke(idx + 1)
                    }
                }
                return invoke(0)
            }
        }
    }

    private static func extractSequences(from batch: CapyKeyRecoveryTeacherBatch) -> [[UInt32]] {
        let count = Int(batch.count)
        guard count > 0 else { return [] }
        let lengths: [Int32] = withUnsafeBytes(of: batch.lengths) { raw in
            Array(raw.bindMemory(to: Int32.self).prefix(count))
        }
        var sequences = [[UInt32]]()
        sequences.reserveCapacity(count)
        withUnsafeBytes(of: batch.codepoints) { raw in
            let flat = raw.bindMemory(to: UInt32.self)
            for row in 0..<count {
                let len = min(32, max(0, Int(lengths[row])))
                let start = row * 32
                sequences.append(Array(flat[start..<(start + len)]))
            }
        }
        return sequences
    }

    private static func buildDecision(from cDecision: CapyKeyRecoveryDecision, proposals: Proposals, previews: [[String]]) -> Decision? {
        guard cDecision.extra_count > 0 else { return nil }
        let extraCount = Int(cDecision.extra_count)
        let codeIndices: [UInt8] = withUnsafeBytes(of: cDecision.extra_code_index) { Array($0.prefix(extraCount)) }
        let previewRanks: [UInt8] = withUnsafeBytes(of: cDecision.extra_preview_rank) { Array($0.prefix(extraCount)) }

        var offers = [Offer]()
        offers.reserveCapacity(extraCount)
        for i in 0..<extraCount {
            let cIdx = Int(codeIndices[i])
            let pRank = Int(previewRanks[i])
            guard cIdx < proposals.codes.count, pRank < previews[cIdx].count else { continue }
            let title = previews[cIdx][pRank]
            guard !title.isEmpty else { continue }
            offers.append(Offer(title: title, code: proposals.codes[cIdx], previewRank: pRank))
        }
        guard !offers.isEmpty else { return nil }
        let promoted = cDecision.promote_first != 0 ? offers.first : nil
        return Decision(promoted: promoted, extras: offers)
    }

    func rank(raw: String, layout: Layout, proposals: Proposals, leadTitle: String,
              previews: [[String]], nativeTitles: [String] = []) async -> Decision? {
        guard !Task.isCancelled, !proposals.codes.isEmpty,
              previews.count == proposals.codes.count,
              let model = ensureLoaded() else { return nil }
        var cProposals = proposals.rawStruct
        var cBatch = CapyKeyRecoveryTeacherBatch()
        var cDecision = CapyKeyRecoveryDecision()

        let prepStatus: Int32 = Self.withFlattenedPointers(
            raw: raw, leadTitle: leadTitle, previews: previews, nativeTitles: nativeTitles
        ) { cRaw, cLead, prevBase, nativeBase, nativeCount in
            capy_key_recovery_prepare_teacher(
                model, cRaw, layout.rawValue, &cProposals, cLead,
                prevBase, nativeBase, nativeCount, &cBatch, &cDecision
            )
        }
        if prepStatus == 0 { return nil }
        if prepStatus == 2 {
            return Self.buildDecision(from: cDecision, proposals: proposals, previews: previews)
        }

        let sequences = Self.extractSequences(from: cBatch)
        let scored = await teacher.bosStats(sequences: sequences)
        guard !Task.isCancelled, let activeModel = ensureLoaded() else { return nil }

        let statsArray = scored?.map(\.stats) ?? []
        let unksArray = scored?.map(\.unkCount) ?? []
        let externalCount: Int32 = scored != nil ? Int32(statsArray.count) : -1

        let ok: Int32 = Self.withFlattenedPointers(
            raw: raw, leadTitle: leadTitle, previews: previews, nativeTitles: nativeTitles
        ) { cRaw, cLead, prevBase, nativeBase, nativeCount in
            statsArray.withUnsafeBufferPointer { stBuf in
                unksArray.withUnsafeBufferPointer { unkBuf in
                    capy_key_recovery_rank_with_stats(
                        activeModel, cRaw, layout.rawValue, &cProposals, cLead,
                        prevBase, nativeBase, nativeCount,
                        externalCount > 0 ? stBuf.baseAddress : nil,
                        externalCount > 0 ? unkBuf.baseAddress : nil,
                        externalCount, &cDecision
                    )
                }
            }
        }
        guard ok == 1 else { return nil }
        return Self.buildDecision(from: cDecision, proposals: proposals, previews: previews)
    }
}
