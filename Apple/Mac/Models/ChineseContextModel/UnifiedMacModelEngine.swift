import Foundation

/// Single-backbone unified Chinese language model + sentence decoder (`CAPYUNI1`) for macOS.
/// Shares ONE mapped `UnifiedModel.bin`, ONE `3.51 MB` arena, ONE 64-char warm document KV cache,
/// and ONE 8 KB BOS-only cache across `NativeContextualTeacher` and `ExactSentenceDecoder`.
final class UnifiedMacModelEngine: @unchecked Sendable {
    static let modelFilename = "UnifiedModel.bin"
    static let selfRerankLMWeight: Float = 0.45
    static let selfRerankCleanLMWeight: Float = 0.65
    static let selfRerankFuzzyFullLMWeight: Float = 1.80

    /// Optional user-installed upgraded checkpoint (e.g., MoE v4) outside the app bundle.
    static var userOverrideModelURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CapyCompanion/Models", isDirectory: true)
            .appendingPathComponent(modelFilename)
    }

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
            || FileManager.default.fileExists(atPath: userOverrideModelURL.path)
    }

    private struct Vocabulary: Decodable {
        let tokens: [String]
    }

    private static let keyAlphaBase: Int32 = 4
    private static let keyEOS: Int32 = 38

    /// Complete Full Pinyin single syllables that are a proper prefix of a longer valid syllable
    /// (e.g. `huan` -> `huang`), excluded from live single-character promotion.
    static let extendableFullPinyinSyllables: Set<String> = Set(
        "a an ba ban ben bi bian bin bo ca can ce cen cha chan che chen chu chua chuan cu da dan de den di dia din du e en fa fan fen fo ga gan ge gen gu gua guan ha han he hen hu hua huan ji jia jian jin ju ka kan ke ken ku kua kuan la lan le len li lia lian lin lo lu lv ma man me men mi min mo na nan ne nen ni nia nian nin nu nv o pa pan pen pi pia pin po qi qia qian qin qu ran re ren ru rua sa san se sen sha shan she shen shu shua shuan su ta tan te ti tu wa wan wen wo xi xia xian xin xu ya yan yi yin yo yu za zan ze zen zha zhan zhe zhen zhu zhua zhuan zu"
            .split(separator: " ").map(String.init)
    )

    private static func modeKeyToken(for mode: Int32) -> Int32? {
        switch mode {
        case Int32(CAPY_P2H_MODE_FULL): return 1
        case Int32(CAPY_P2H_MODE_FLYPY): return 2
        case Int32(CAPY_P2H_MODE_FULL_ABBR): return 39
        default: return nil
        }
    }

    private final class State {
        let model: OpaquePointer
        let lexicon: OpaquePointer
        let grammar: ChineseCollocationGrammar?
        let tokens: [String]
        let ids: [UInt32: Int32]

        init?(folder: URL) {
            let vocabURL = folder.appendingPathComponent("ContextTeacher.vocab.json")
            let bundledModelURL = folder.appendingPathComponent(UnifiedMacModelEngine.modelFilename)
            let overrideModelURL = UnifiedMacModelEngine.userOverrideModelURL
            let lexURL = folder.appendingPathComponent("PinyinDecoderLexicon.bin")
            guard let bytes = try? Data(contentsOf: vocabURL, options: .mappedIfSafe),
                  bytes.count == 85_613,
                  let list = try? JSONDecoder().decode(Vocabulary.self, from: bytes),
                  list.tokens.count == 12_288 else { return nil }
            let openedModel: OpaquePointer?
            if FileManager.default.fileExists(atPath: overrideModelURL.path),
               let override = capy_uni_open(overrideModelURL.path) {
                openedModel = override
            } else {
                openedModel = capy_uni_open(bundledModelURL.path)
            }
            guard let model = openedModel else { return nil }
            guard let lexicon = capy_uni_lexicon_open(lexURL.path) else {
                capy_uni_close(model)
                return nil
            }
            self.model = model
            self.lexicon = lexicon
            self.grammar = ChineseCollocationGrammar.defaultMacGrammarURL()
                .flatMap { ChineseCollocationGrammar(url: $0) }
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

        func accepts(raw: String, mode: Int32) -> Bool {
            let bytes = Array(raw.utf8)
            guard (2...64).contains(bytes.count),
                  UnifiedMacModelEngine.modeKeyToken(for: mode) != nil else { return false }
            return raw.withCString { cRaw in
                capy_uni_accepts(lexicon, mode, cRaw, bytes.count) == 1
            }
        }

        private func decodeBest(raw: String, mode: Int32, before: String,
                                rerankLMWeight: Float) -> (title: String, lmAvg: Float)? {
            let bytes = Array(raw.utf8)
            guard (4...64).contains(bytes.count),
                  let modeToken = UnifiedMacModelEngine.modeKeyToken(for: mode) else { return nil }
            guard accepts(raw: raw, mode: mode) else { return nil }

            var wrapped = [Int32]()
            wrapped.reserveCapacity(bytes.count + 2)
            wrapped.append(modeToken)
            for b in bytes {
                guard (97...122).contains(b) else { return nil }
                wrapped.append(UnifiedMacModelEngine.keyAlphaBase + Int32(b - 97))
            }
            wrapped.append(UnifiedMacModelEngine.keyEOS)

            let beamWidth = Int(CAPY_P2H_MAX_BEAM)
            var hyps = [CapyP2H1Hypothesis](repeating: CapyP2H1Hypothesis(), count: beamWidth)
            let count: Int32 = withCancellation {
                guard prefillDoc(before: before),
                      capy_uni_encode(model, wrapped, wrapped.count) == 1 else { return 0 }
                return raw.withCString { cRaw in
                    capy_uni_beam_ex(model, lexicon, nil, mode, cRaw, bytes.count, &hyps, Int32(beamWidth))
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

            // Built-in self-reranking (`beam_score / len + w * lm_avg`) + ChineseBeamReranker
            // on the ALREADY-WARM doc KV cache via tiled `capy_uni_score_stats`.
            let stride = items.map { $0.toks.count }.max() ?? 1
            var bodies = [Int32](repeating: 0, count: items.count * stride)
            var sizes = [Int32](repeating: 0, count: items.count)
            for (row, item) in items.enumerated() {
                sizes[row] = Int32(item.toks.count)
                for (col, tid) in item.toks.enumerated() {
                    bodies[row * stride + col] = tid
                }
            }
            var lmStats = [CapyContextTeacherStats](repeating: CapyContextTeacherStats(), count: items.count)
            let ok = withCancellation {
                capy_uni_score_stats(model, bodies, sizes, Int32(items.count), Int32(stride), &lmStats) == 1
            }
            guard ok && lmStats.allSatisfy({ $0.avg.isFinite }) else {
                return (items[0].title, items[0].beamScore / Float(max(1, items[0].toks.count)))
            }
            let baseline = items.indices.map { i in
                items[i].beamScore / Float(max(1, items[i].toks.count)) + rerankLMWeight * lmStats[i].avg
            }
            var finalScores = baseline
            if items.count > 1,
               mode == Int32(CAPY_P2H_MODE_FULL) || mode == Int32(CAPY_P2H_MODE_FLYPY) {
                let candidates = items.indices.map { i in
                    ChineseBeamReranker.Candidate(
                        title: items[i].title,
                        tokens: items[i].toks,
                        beamScore: items[i].beamScore,
                        lm: lmStats[i],
                        hasExactBias: false
                    )
                }
                if let reranked = ChineseBeamReranker.scores(
                    candidates: candidates,
                    baseline: baseline,
                    input: .clean,
                    grammarFeatures: { [grammar] title in
                        grammar?.features(title: title, before: before) ?? ChineseCollocationGrammar.noFeatures
                    }
                ) {
                    finalScores = reranked
                }
            }
            let bestIdx = ChineseBeamReranker.order(for: finalScores).first ?? 0
            return (items[bestIdx].title, lmStats[bestIdx].avg)
        }

        /// Guarded single-character contextual promotion (matches iOS 2027-01-02 rule):
        /// both pure-LM and key-conditioned decoder logits must prefer the same slot in 1...2
        /// by >= 1.0 logit and beat every other exact reading by >= 3.0 in their sum.
        func singleCharacterWinner(before: String, raw: String, mode: Int32, titles: [String]) -> Int? {
            let bytes = Array(raw.utf8)
            guard (2...16).contains(titles.count), !before.isEmpty,
                  let modeToken = UnifiedMacModelEngine.modeKeyToken(for: mode),
                  (mode == Int32(CAPY_P2H_MODE_FULL) && (2...6).contains(bytes.count))
                    || (mode == Int32(CAPY_P2H_MODE_FLYPY) && bytes.count == 2),
                  bytes.allSatisfy({ (97...122).contains($0) }) else { return nil }
            if mode == Int32(CAPY_P2H_MODE_FULL),
               UnifiedMacModelEngine.extendableFullPinyinSyllables.contains(raw) {
                return nil
            }
            var slots = [Int]()
            var idsToScore = [Int32]()
            for (slot, title) in titles.enumerated() {
                guard title.unicodeScalars.count == 1, let scalar = title.unicodeScalars.first,
                      ChineseInputContext.isHan(scalar), var token = ids[scalar.value], token >= 3,
                      !idsToScore.contains(token),
                      raw.withCString({ capy_uni_matches(lexicon, mode, $0, bytes.count, &token, 1) == 1 })
                else { continue }
                slots.append(slot)
                idsToScore.append(token)
            }
            guard slots.first == 0, slots.count > 1 else { return nil }
            let sizes = [Int32](repeating: 1, count: slots.count)
            var lmScores = [Float](repeating: 0, count: slots.count)
            let lmOK = withCancellation {
                prefillDoc(before: before)
                    && capy_uni_score_candidates(model, idsToScore, sizes, Int32(slots.count), 1, &lmScores) == 1
            }
            guard lmOK, lmScores.allSatisfy(\.isFinite),
                  let best = lmScores.indices.max(by: { lmScores[$0] < lmScores[$1] }),
                  (1...2).contains(best), lmScores[best] - lmScores[0] >= 1.0 else { return nil }

            var wrapped = [Int32]()
            wrapped.reserveCapacity(bytes.count + 2)
            wrapped.append(modeToken)
            for b in bytes { wrapped.append(UnifiedMacModelEngine.keyAlphaBase + Int32(b - 97)) }
            wrapped.append(UnifiedMacModelEngine.keyEOS)

            let vocabSize = Int(capy_uni_vocab(model))
            guard vocabSize >= tokens.count else { return nil }
            var logits = [Float](repeating: 0, count: vocabSize)
            let keyOK = withCancellation {
                prefillDoc(before: before)
                    && capy_uni_encode(model, wrapped, wrapped.count) == 1
                    && capy_uni_step(model, 0, Int32(tokens.count), &logits, logits.count) == 1
            }
            guard keyOK else { return nil }
            let keyScores = idsToScore.map { logits[Int($0)] }
            guard keyScores.allSatisfy(\.isFinite),
                  keyScores[best] == keyScores.max(),
                  keyScores[best] - keyScores[0] >= 1.0 else { return nil }
            let lead = Double(lmScores[best]) + Double(keyScores[best])
            for i in lmScores.indices where i != best {
                if lead - (Double(lmScores[i]) + Double(keyScores[i])) < 3.0 { return nil }
            }
            return slots[best]
        }

        func bestExactSentence(raw: String, mode: Int32, before: String) -> String? {
            guard mode == Int32(CAPY_P2H_MODE_FULL) || mode == Int32(CAPY_P2H_MODE_FLYPY) else { return nil }
            return decodeBest(
                raw: raw,
                mode: mode,
                before: before,
                rerankLMWeight: UnifiedMacModelEngine.selfRerankCleanLMWeight
            )?.title
        }

        private func lexiconVerifiedEdits(raw: String, mode: Int32, limit: Int = 3) -> [String] {
            let bytes = Array(raw.utf8)
            guard (4...64).contains(bytes.count),
                  mode == Int32(CAPY_P2H_MODE_FULL) || mode == Int32(CAPY_P2H_MODE_FLYPY) else { return [] }
            var edits = [String]()
            var seen = Set<String>([raw])

            func consider(_ candidateBytes: [UInt8]) {
                guard edits.count < limit, candidateBytes.count >= 4 else { return }
                let candidate = String(decoding: candidateBytes, as: UTF8.self)
                guard seen.insert(candidate).inserted else { return }
                if accepts(raw: candidate, mode: mode) {
                    edits.append(candidate)
                }
            }

            // 1. Fat-finger double-tap deletion (Full Pinyin only; Xiaohe syllables have fixed 2-key length).
            if mode == Int32(CAPY_P2H_MODE_FULL) {
                for i in 1..<bytes.count where bytes[i] == bytes[i - 1] {
                    var edited = bytes
                    edited.remove(at: i)
                    consider(edited)
                    if edits.count >= limit { return edits }
                }
            }

            // 2. Adjacent-key transposition (e.g. `nihoa` -> `nihao`, `womne` -> `women`).
            for i in 0..<(bytes.count - 1) where bytes[i] != bytes[i + 1] {
                var edited = bytes
                edited.swapAt(i, i + 1)
                consider(edited)
                if edits.count >= limit { return edits }
            }
            return edits
        }

        func bestSentenceWithRecovery(raw: String, mode: Int32, before: String,
                                      allowLowFluencyRescue: Bool = false) -> String? {
            guard mode == Int32(CAPY_P2H_MODE_FULL) || mode == Int32(CAPY_P2H_MODE_FLYPY) else { return nil }
            let exactAccepted = accepts(raw: raw, mode: mode)
            var exactResult: (title: String, lmAvg: Float)?
            if exactAccepted {
                exactResult = decodeBest(
                    raw: raw,
                    mode: mode,
                    before: before,
                    rerankLMWeight: UnifiedMacModelEngine.selfRerankCleanLMWeight
                )
                // Zero-regression fast path: fluent exact decodes return immediately (0 ms overhead).
                if let exact = exactResult, !allowLowFluencyRescue || exact.lmAvg >= -5.8 {
                    return exact.title
                }
            }

            var bestCounterfactual: (title: String, lmAvg: Float)?
            for edited in lexiconVerifiedEdits(raw: raw, mode: mode, limit: 3) {
                if let candidate = decodeBest(
                    raw: edited,
                    mode: mode,
                    before: before,
                    rerankLMWeight: UnifiedMacModelEngine.selfRerankCleanLMWeight
                ) {
                    if bestCounterfactual == nil || candidate.lmAvg > bestCounterfactual!.lmAvg {
                        bestCounterfactual = candidate
                    }
                }
            }

            // If exact decoding succeeded with low fluency (e.g. `womne` -> "我唔呢", `jintina` -> "今提那"),
            // only override with a 1-edit counterfactual when it wins by a wide fluency margin (+2.5 nats/char).
            if let exact = exactResult {
                if let cf = bestCounterfactual, cf.lmAvg >= exact.lmAvg + 2.5 {
                    return cf.title
                }
                return exact.title
            }

            var abbrResult: (title: String, lmAvg: Float)?
            if mode == Int32(CAPY_P2H_MODE_FULL),
               accepts(raw: raw, mode: Int32(CAPY_P2H_MODE_FULL_ABBR)) {
                abbrResult = decodeBest(
                    raw: raw,
                    mode: Int32(CAPY_P2H_MODE_FULL_ABBR),
                    before: before,
                    rerankLMWeight: UnifiedMacModelEngine.selfRerankCleanLMWeight
                )
            }

            switch (bestCounterfactual, abbrResult) {
            case let (cf?, abbr?):
                return (cf.lmAvg + 0.35 >= abbr.lmAvg) ? cf.title : abbr.title
            case let (cf?, nil):
                return cf.title
            case let (nil, abbr?):
                return abbr.title
            case (nil, nil):
                return nil
            }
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

    func accepts(raw: String, mode: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.accepts(raw: raw, mode: mode) ?? false
    }

    func bestExactSentence(raw: String, mode: Int32, before: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.bestExactSentence(raw: raw, mode: mode, before: before)
    }

    func bestSentenceWithRecovery(raw: String, mode: Int32, before: String,
                                  allowLowFluencyRescue: Bool = false) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.bestSentenceWithRecovery(
            raw: raw, mode: mode, before: before, allowLowFluencyRescue: allowLowFluencyRescue
        )
    }

    func singleCharacterWinner(before: String, raw: String, mode: Int32, titles: [String]) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()?.singleCharacterWinner(before: before, raw: raw, mode: mode, titles: titles)
    }
}
