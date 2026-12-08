import Foundation

/// Owned by CapyModelsEngine. Native decode mutates KV caches, so calls stay on that actor.
/// Prefers the single-backbone `CAPYUNI1` (`UnifiedModel.bin`) shared with `NativeContextualTeacher`,
/// falling back to legacy `PinyinDecoder.bin` if a custom legacy folder is supplied.
final class ExactSentenceDecoder {
    private let unified: UnifiedMacModelEngine?
    private let model: OpaquePointer?
    private let lexicon: OpaquePointer?
    private let tokens: [String]
    private let tokenIDs: [Unicode.Scalar: Int32]

    init?(folder: URL) {
        if UnifiedMacModelEngine.hasUnifiedAsset(in: folder) {
            let engine = UnifiedMacModelEngine.shared(for: folder)
            guard engine.isAvailable else { return nil }
            self.unified = engine
            self.model = nil
            self.lexicon = nil
            self.tokens = []
            self.tokenIDs = [:]
            return
        }
        struct Vocabulary: Decodable { let tokens: [String] }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("ContextTeacher.vocab.json")),
              let vocabulary = try? JSONDecoder().decode(Vocabulary.self, from: data),
              vocabulary.tokens.count == 12_288,
              let model = capy_p2h1_open(folder.appendingPathComponent("PinyinDecoder.bin").path) else { return nil }
        guard let lexicon = capy_p2h1_lexicon_open(folder.appendingPathComponent("PinyinDecoderLexicon.bin").path) else {
            capy_p2h1_close(model)
            return nil
        }
        self.unified = nil
        self.model = model
        self.lexicon = lexicon
        tokens = vocabulary.tokens
        var ids: [Unicode.Scalar: Int32] = [:]
        for (index, token) in tokens.enumerated() where token.unicodeScalars.count == 1 {
            if let scalar = token.unicodeScalars.first { ids[scalar] = Int32(index) }
        }
        tokenIDs = ids
    }

    deinit {
        if let lexicon { capy_p2h1_lexicon_close(lexicon) }
        if let model { capy_p2h1_close(model) }
    }

    /// Lua sends one coverage marker per buffered candidate: partial (0), native
    /// phrase/sentence (1), or a full-span custom entry with its own spelling (2).
    func candidates(raw: String, xiaohe: Bool, before: String, nativeTitles: [String],
                    coverage: Substring) -> (nativeRanks: [Int], sentence: String) {
        guard coverage.count == nativeTitles.count, !coverage.isEmpty,
              (4...64).contains(raw.utf8.count), raw.utf8.allSatisfy({ (97...122).contains($0) }),
              !xiaohe || raw.utf8.count.isMultiple(of: 2) else { return ([], "") }
        let mode: Int32 = xiaohe ? 1 : 0
        var nativeRanks = [Int]()
        for (index, entry) in zip(nativeTitles, coverage).enumerated() {
            let (title, span) = entry
            guard span == "1" || span == "2" else { continue }
            if (span == "2" && index == 0) || preservesNative(title, raw: raw, mode: mode) {
                nativeRanks.append(index + 1)
            }
        }
        if let unified {
            let prefix = ChineseInputContext.paragraphSuffix(before, limit: 64)
            return (nativeRanks, unified.bestExactSentence(raw: raw, mode: mode, before: prefix) ?? "")
        }
        let prefix = ChineseInputContext.decoderPrefix(before, keyCount: raw.utf8.count, xiaohe: xiaohe)
        return (nativeRanks, bestLegacy(raw: raw, mode: mode, before: prefix) ?? "")
    }

    func isKnownWord(_ title: String) -> Bool {
        if let unified { return unified.isKnownWord(title) }
        return (1...2).contains(title.unicodeScalars.count) && title.unicodeScalars.allSatisfy {
            ChineseInputContext.isHan($0) && tokenIDs[$0] != nil
        }
    }

    private func preservesNative(_ title: String, raw: String, mode: Int32) -> Bool {
        if let unified { return unified.preservesNative(title, raw: raw, mode: mode) }
        guard let lexicon else { return true }
        // Defer to Rime for literals, mixed text and names outside the model vocabulary.
        guard !title.isEmpty, title.unicodeScalars.allSatisfy(ChineseInputContext.isHan) else { return true }
        let ids = title.unicodeScalars.compactMap { tokenIDs[$0] }
        guard ids.count == title.unicodeScalars.count else { return true }
        return capy_p2h1_matches(lexicon, mode, raw, raw.utf8.count, ids, ids.count) == 1
    }

    private func bestLegacy(raw: String, mode: Int32, before: String) -> String? {
        guard let model, let lexicon else { return nil }
        let prefix: [Int32] = [2] + before.unicodeScalars.map { tokenIDs[$0] ?? 1 } + [12_288]
        var best = CapyP2H1Hypothesis()
        guard capy_p2h1_beam_decode(model, lexicon, mode, raw, raw.utf8.count, prefix, prefix.count,
                                    4, 1, &best, 1, nil, nil) == 1,
              (1...Int32(CAPY_P2H_MAX_HYP_LEN)).contains(best.len) else { return nil }
        let result = withUnsafeBytes(of: best.tokens) { bytes in
            bytes.bindMemory(to: Int32.self).prefix(Int(best.len)).compactMap { id -> String? in
                tokens.indices.contains(Int(id)) ? tokens[Int(id)] : nil
            }.joined()
        }
        guard result.unicodeScalars.count == best.len, result.unicodeScalars.allSatisfy(ChineseInputContext.isHan) else { return nil }
        return result
    }
}
