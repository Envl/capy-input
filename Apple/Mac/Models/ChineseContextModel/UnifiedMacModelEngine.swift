import Foundation

/// Single-backbone unified Chinese language model + exact sentence decoder (`CAPYUNI1`) for macOS.
/// Shares ONE mapped `UnifiedModel.bin` (`~39.4 MB`), ONE `3.51 MB` arena, ONE 64-char warm
/// document KV cache, and ONE 8 KB BOS-only cache across `NativeContextualTeacher` and
/// `ExactSentenceDecoder`.
final class UnifiedMacModelEngine: @unchecked Sendable {
    static let modelFilename = "UnifiedModel.bin"
    static let selfRerankLMWeight: Float = 0.45

    private static let poolLock = NSLock()
    private static var pool: [String: UnifiedMacModelEngine] = [:]

    static func shared(for folder: URL) -> UnifiedMacModelEngine {
        let key = folder.standardizedFileURL.path
        poolLock.lock()
        defer { poolLock.unlock() }
        if let existing = pool[key] { return existing }
        let created = UnifiedMacModelEngine(folder: folder)
        pool[key] = created
        return created
    }

    static func hasUnifiedAsset(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(modelFilename).path)
    }

    private struct Vocabulary: Decodable {
        let tokens: [String]
    }

    private static let keyAlphaBase: Int32 = 4
    private static let keyEOS: Int32 = 38

    private final class State {
        let model: OpaquePointer
        let lexicon: OpaquePointer
        let tokens: [String]
        let ids: [UInt32: Int32]

        init?(folder: URL) {
            let vocabURL = folder.appendingPathComponent("ContextTeacher.vocab.json")
            let modelURL = folder.appendingPathComponent(UnifiedMacModelEngine.modelFilename)
            let lexURL = folder.appendingPathComponent("PinyinDecoderLexicon.bin")
            guard let bytes = try? Data(contentsOf: vocabURL, options: .mappedIfSafe),
                  bytes.count == 85_613,
                  let list = try? JSONDecoder().decode(Vocabulary.self, from: bytes),
                  list.tokens.count == 12_288,
                  let model = capy_uni_open(modelURL.path) else { return nil }
            guard let lexicon = capy_uni_lexicon_open(lexURL.path) else {
                capy_uni_close(model)
                return nil
            }
            self.model = model
            self.lexicon = lexicon
            self.tokens = list.tokens
            var ids = [UInt32: Int32](minimumCapacity: list.tokens.count)
            for (index, token) in list.tokens.enumerated() where token.unicodeScalars.count == 1 {
                if let scalar = token.unicodeScalars.first { ids[scalar.value] = Int32(index) }
            }
            self.ids = ids
        }

        deinit {
            capy_uni_lexicon_close(lexicon)
            capy_uni_close(model)
        }

        private func withCancellation<T>(_ body: () -> T) -> T {
            capy_uni_set_cancel(model, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
            defer { capy_uni_set_cancel(model, nil, nil) }
            return body()
        }

        private func prefillDoc(before: String) -> Bool {
            let recent = before.unicodeScalars.suffix(64)
            if recent.isEmpty {
                return capy_uni_prefill_doc(model, nil, 0) == 1
            }
            var doc = [Int32]()
            doc.reserveCapacity(recent.count)
            for scalar in recent { doc.append(ids[scalar.value] ?? 1) }
            return capy_uni_prefill_doc(model, doc, doc.count) == 1
        }

        func tokenScores(before: String, title: String) -> [Float]? {
            let scalars = Array(title.unicodeScalars.prefix(33))
            guard (1...32).contains(scalars.count) else { return nil }
            let toks = scalars.map { ids[$0.value] ?? 1 }
            var scores = [Float](repeating: 0, count: toks.count)
            let ok = withCancellation {
                prefillDoc(before: before) && capy_uni_token_scores(model, toks, toks.count, &scores) == 1
            }
            return ok && scores.allSatisfy(\.isFinite) ? scores : nil
        }

        func score(before: String, titles: [String]) -> [Float]? {
            guard (1...32).contains(titles.count) else { return nil }
            let sizes = titles.map { Int32($0.unicodeScalars.prefix(33).count) }
            guard let longest = sizes.max(), let shortest = sizes.min(),
                  shortest > 0, longest <= 32 else { return nil }
            let stride = Int(longest)
            var bodies = [Int32](repeating: 0, count: titles.count * stride)
            for (row, title) in titles.enumerated() {
                for (col, scalar) in title.unicodeScalars.enumerated() {
                    bodies[row * stride + col] = ids[scalar.value] ?? 1
                }
            }
            var out = [Float](repeating: 0, count: titles.count)
            let ok = withCancellation {
                prefillDoc(before: before) &&
                capy_uni_score_candidates(model, bodies, sizes, Int32(titles.count), Int32(stride), &out) == 1
            }
            return ok && out.allSatisfy(\.isFinite) ? out : nil
        }

        func scoreAll(before: String, titles: [String]) -> [Float]? {
            guard !titles.isEmpty else { return [] }
            var results = [Float]()
            results.reserveCapacity(titles.count)
            var start = 0
            while start < titles.count {
                if Task.isCancelled { return nil }
                let end = min(start + 32, titles.count)
                guard let part = score(before: before, titles: Array(titles[start..<end])) else { return nil }
                results.append(contentsOf: part)
                start = end
            }
            return results
        }

        func bosStats(sequences: [[UInt32]]) -> [NativeContextualTeacher.SequenceStats] {
            guard !sequences.isEmpty else { return [] }
            func fallbackStats(length: Int) -> NativeContextualTeacher.SequenceStats {
                let n = Float(max(1, length))
                return NativeContextualTeacher.SequenceStats(
                    stats: CapyContextTeacherStats(
                        avg: -12.0, sum: -12.0 * n, min_tok: -16.0,
                        second_min_tok: -15.0, first_tok: -12.0, last_tok: -12.0
                    ),
                    unkCount: 0
                )
            }
            var results = sequences.map { fallbackStats(length: $0.count) }
            let validIndices = sequences.indices.filter { (1...32).contains(sequences[$0].count) }
            guard !validIndices.isEmpty, withCancellation({ prefillDoc(before: "") }) else { return results }

            var offset = 0
            while offset < validIndices.count {
                if Task.isCancelled { break }
                let slice = Array(validIndices[offset..<min(offset + 32, validIndices.count)])
                let batch = slice.count
                let stride = slice.map { sequences[$0].count }.max() ?? 1
                var bodies = [Int32](repeating: 0, count: batch * stride)
                var sizes = [Int32](repeating: 0, count: batch)
                var unks = [Int32](repeating: 0, count: batch)
                for (row, idx) in slice.enumerated() {
                    let seq = sequences[idx]
                    sizes[row] = Int32(seq.count)
                    for (col, cp) in seq.enumerated() {
                        if let tok = ids[cp] {
                            bodies[row * stride + col] = tok
                        } else {
                            bodies[row * stride + col] = 1
                            unks[row] += 1
                        }
                    }
                }
                var batchOut = [CapyContextTeacherStats](repeating: CapyContextTeacherStats(), count: batch)
                let ok = withCancellation {
                    capy_uni_score_stats(model, bodies, sizes, Int32(batch), Int32(stride), &batchOut) == 1
                }
                if ok {
                    for (row, idx) in slice.enumerated() {
                        results[idx] = NativeContextualTeacher.SequenceStats(stats: batchOut[row], unkCount: unks[row])
                    }
                }
                offset += batch
            }
            return results
        }

        func isKnownWord(_ title: String) -> Bool {
            (1...2).contains(title.unicodeScalars.count) && title.unicodeScalars.allSatisfy {
                ChineseInputContext.isHan($0) && ids[$0.value] != nil
            }
        }

        func preservesNative(_ title: String, raw: String, mode: Int32) -> Bool {
            guard !title.isEmpty, title.unicodeScalars.allSatisfy(ChineseInputContext.isHan) else { return true }
            let tokIDs = title.unicodeScalars.compactMap { ids[$0.value] }
            guard tokIDs.count == title.unicodeScalars.count else { return true }
            return raw.withCString { cRaw in
                capy_uni_matches(lexicon, mode, cRaw, raw.utf8.count, tokIDs, tokIDs.count) == 1
            }
        }

        func bestExactSentence(raw: String, mode: Int32, before: String) -> String? {
            let bytes = Array(raw.utf8)
            guard (4...64).contains(bytes.count), mode == 0 || mode == 1 else { return nil }
            let accepted = raw.withCString { cRaw in
                capy_uni_accepts(lexicon, mode, cRaw, bytes.count) == 1
            }
            guard accepted else { return nil }

            var wrapped = [Int32]()
            wrapped.reserveCapacity(bytes.count + 2)
            wrapped.append(mode == 1 ? 2 : 1) // MODE_FLYPY=2, MODE_FULL=1
            for b in bytes {
                guard (97...122).contains(b) else { return nil }
                wrapped.append(UnifiedMacModelEngine.keyAlphaBase + Int32(b - 97))
            }
            wrapped.append(UnifiedMacModelEngine.keyEOS)

            var hyps = [CapyP2H1Hypothesis](repeating: CapyP2H1Hypothesis(), count: 4)
            let count: Int32 = withCancellation {
                guard prefillDoc(before: before),
                      capy_uni_encode(model, wrapped, wrapped.count) == 1 else { return 0 }
                return raw.withCString { cRaw in
                    capy_uni_beam(model, lexicon, nil, mode, cRaw, bytes.count, &hyps)
                }
            }
            guard count > 0 else { return nil }

            struct Item {
                let title: String
                let toks: [Int32]
                let beamScore: Float
            }
            var items = [Item]()
            items.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let hyp = hyps[i]
                let len = Int(hyp.len)
                guard len > 0, len <= Int(CAPY_P2H_MAX_HYP_LEN) else { continue }
                var title = ""
                var toks = [Int32]()
                var valid = true
                withUnsafePointer(to: hyp.tokens) { tuplePtr in
                    tuplePtr.withMemoryRebound(to: Int32.self, capacity: Int(CAPY_P2H_MAX_HYP_LEN)) { ptr in
                        for j in 0..<len {
                            let tid = ptr[j]
                            if tid >= 0 && Int(tid) < tokens.count {
                                toks.append(tid)
                                title.append(tokens[Int(tid)])
                            } else {
                                valid = false
                                break
                            }
                        }
                    }
                }
                if valid && title.count == len && title.unicodeScalars.allSatisfy(ChineseInputContext.isHan) {
                    items.append(Item(title: title, toks: toks, beamScore: hyp.score))
                }
            }
            guard !items.isEmpty else { return nil }
            if items.count == 1 { return items[0].title }

            // Built-in self-reranking (`beam_score / len + 0.45 * lm_avg`) on the ALREADY-WARM doc KV cache.
            let stride = items.map { $0.toks.count }.max() ?? 1
            var bodies = [Int32](repeating: 0, count: items.count * stride)
            var sizes = [Int32](repeating: 0, count: items.count)
            for (row, item) in items.enumerated() {
                sizes[row] = Int32(item.toks.count)
                for (col, tid) in item.toks.enumerated() {
                    bodies[row * stride + col] = tid
                }
            }
            var lmAvgs = [Float](repeating: 0, count: items.count)
            let ok = withCancellation {
                capy_uni_score_candidates(model, bodies, sizes, Int32(items.count), Int32(stride), &lmAvgs) == 1
            }
            guard ok && lmAvgs.allSatisfy(\.isFinite) else { return items[0].title }
            let w = UnifiedMacModelEngine.selfRerankLMWeight
            var bestIdx = 0
            var bestVal = items[0].beamScore / Float(max(1, items[0].toks.count)) + w * lmAvgs[0]
            for i in 1..<items.count {
                let val = items[i].beamScore / Float(max(1, items[i].toks.count)) + w * lmAvgs[i]
                if val > bestVal {
                    bestVal = val
                    bestIdx = i
                }
            }
            return items[bestIdx].title
        }
    }

    private let folder: URL
    private let lock = NSLock()
    private var state: State?
    private var attempted = false

    private init(folder: URL) {
        self.folder = folder
    }

    private func loadLocked() -> State? {
        if let state { return state }
        guard !attempted else { return nil }
        attempted = true
        state = State(folder: folder)
        return state
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked() != nil
    }

    func evict() {
        lock.lock()
        state = nil
        attempted = false
        lock.unlock()
    }

    func prewarm() {
        guard !Task.isCancelled else { return }
        lock.lock()
        _ = loadLocked()
        lock.unlock()
    }

    func score(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.score(before: before, titles: titles)
    }

    func scoreAll(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.scoreAll(before: before, titles: titles)
    }

    func tokenScores(before: String, title: String) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.tokenScores(before: before, title: title)
    }

    func bosStats(sequences: [[UInt32]]) -> [NativeContextualTeacher.SequenceStats]? {
        guard !Task.isCancelled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.bosStats(sequences: sequences)
    }

    func isKnownWord(_ title: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.isKnownWord(title) ?? false
    }

    func preservesNative(_ title: String, raw: String, mode: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.preservesNative(title, raw: raw, mode: mode) ?? true
    }

    func bestExactSentence(raw: String, mode: Int32, before: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.bestExactSentence(raw: raw, mode: mode, before: before)
    }
}
