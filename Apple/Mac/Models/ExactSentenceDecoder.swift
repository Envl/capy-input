import Foundation

/// Owned by CapyModelsEngine. Native decode mutates KV caches, so calls stay on that actor.
/// Backed by the single-backbone `CAPYUNI1` (`UnifiedModel.bin`) shared with `NativeContextualTeacher`.
final class ExactSentenceDecoder {
    private let unified: UnifiedMacModelEngine

    init?(folder: URL) {
        guard UnifiedMacModelEngine.hasUnifiedAsset(in: folder) else { return nil }
        let engine = UnifiedMacModelEngine.shared(for: folder)
        guard engine.isAvailable else { return nil }
        self.unified = engine
    }

    /// Lua sends one coverage marker per buffered candidate: partial (0), native
    /// phrase/sentence (1), or a full-span custom entry with its own spelling (2).
    func candidates(raw: String, xiaohe: Bool, before: String, nativeTitles: [String],
                    coverage: Substring) -> (nativeRanks: [Int], sentence: String) {
        candidates(raw: raw, doublePinyin: xiaohe ? .flypy : nil, before: before,
                   nativeTitles: nativeTitles, coverage: coverage)
    }

    func candidates(raw: String, doublePinyin: DoublePinyinConverter.Scheme?, before: String,
                    nativeTitles: [String], coverage: Substring) -> (nativeRanks: [Int], sentence: String) {
        guard coverage.count == nativeTitles.count, !coverage.isEmpty,
              (4...64).contains(raw.utf8.count) else { return ([], "") }
        let mode: Int32
        let decodedRaw: String
        if let scheme = doublePinyin {
            guard raw.utf8.count.isMultiple(of: 2),
                  let flypy = DoublePinyinConverter.toFlypy(raw: raw, scheme: scheme) else { return ([], "") }
            mode = Int32(CAPY_P2H_MODE_FLYPY)
            decodedRaw = flypy
        } else {
            guard raw.utf8.allSatisfy({ (97...122).contains($0) }) else { return ([], "") }
            mode = Int32(CAPY_P2H_MODE_FULL)
            decodedRaw = raw
        }
        var nativeRanks = [Int]()
        for (index, entry) in zip(nativeTitles, coverage).enumerated() {
            let (title, span) = entry
            guard span == "1" || span == "2" else { continue }
            if (span == "2" && index == 0) || preservesNative(title, raw: decodedRaw, mode: mode) {
                nativeRanks.append(index + 1)
            }
        }
        let prefix = ChineseInputContext.paragraphSuffix(before, limit: 64)
        let sentence: String
        if unified.accepts(raw: decodedRaw, mode: mode) {
            sentence = unified.bestSentenceWithRecovery(
                raw: decodedRaw, mode: mode, before: prefix, allowLowFluencyRescue: nativeRanks.isEmpty
            ) ?? ""
        } else if nativeRanks.isEmpty {
            sentence = unified.bestSentenceWithRecovery(
                raw: decodedRaw, mode: mode, before: prefix, allowLowFluencyRescue: false
            ) ?? ""
        } else {
            sentence = ""
        }
        return (nativeRanks, sentence)
    }

    func singleCharacterWinner(before: String, raw: String, doublePinyin: DoublePinyinConverter.Scheme?,
                               nativeTitles: [String]) -> Int? {
        let mode: Int32
        let decodedRaw: String
        if let scheme = doublePinyin {
            guard raw.utf8.count == 2,
                  let flypy = DoublePinyinConverter.toFlypy(raw: raw, scheme: scheme) else { return nil }
            mode = Int32(CAPY_P2H_MODE_FLYPY)
            decodedRaw = flypy
        } else {
            guard (2...6).contains(raw.utf8.count),
                  raw.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
            mode = Int32(CAPY_P2H_MODE_FULL)
            decodedRaw = raw
        }
        let prefix = ChineseInputContext.paragraphSuffix(before, limit: 32)
        guard !prefix.isEmpty else { return nil }
        return unified.singleCharacterWinner(before: prefix, raw: decodedRaw, mode: mode, titles: nativeTitles)
    }

    func isKnownWord(_ title: String) -> Bool {
        unified.isKnownWord(title)
    }

    private func preservesNative(_ title: String, raw: String, mode: Int32) -> Bool {
        unified.preservesNative(title, raw: raw, mode: mode)
    }
}
