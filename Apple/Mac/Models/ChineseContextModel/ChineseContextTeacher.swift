import Foundation

/// A single worker owns the mapped checkpoint, candidate scratch and two KV
/// caches. Calling from the main actor suspends until inference finishes.
actor NativeContextualTeacher {
    static let shared = NativeContextualTeacher(folder: defaultFolder())

    struct Offer: Sendable {
        let nativeRank: Int
        let title: String
    }

    struct SequenceStats: Sendable {
        let stats: CapyContextTeacherStats
        let unkCount: Int32
    }

    private static func defaultFolder() -> URL {
        if let resources = Bundle.main.resourceURL?.appendingPathComponent("Models", isDirectory: true),
           UnifiedMacModelEngine.hasUnifiedAsset(in: resources) ||
           FileManager.default.fileExists(atPath: resources.appendingPathComponent("ContextTeacher.bin").path) {
            return resources
        }
        return Bundle.main.bundleURL.appendingPathComponent("Models", isDirectory: true)
    }

    private struct Vocabulary: Decodable {
        let tokens: [String]
    }

    private final class State {
        let model: OpaquePointer
        let ids: [UInt32: Int32]

        init?(folder: URL) {
            let vocabulary = folder.appendingPathComponent("ContextTeacher.vocab.json")
            let checkpoint = folder.appendingPathComponent("ContextTeacher.bin")
            guard let bytes = try? Data(contentsOf: vocabulary, options: .mappedIfSafe),
                  bytes.count == 85_613,
                  let list = try? JSONDecoder().decode(Vocabulary.self, from: bytes),
                  list.tokens.count == 12_288,
                  let model = capy_context_teacher_open(checkpoint.path) else { return nil }
            self.model = model
            var ids = [UInt32: Int32](minimumCapacity: list.tokens.count)
            for (index, token) in list.tokens.enumerated() where token.unicodeScalars.count == 1 {
                if let scalar = token.unicodeScalars.first { ids[scalar.value] = Int32(index) }
            }
            self.ids = ids
        }

        deinit { capy_context_teacher_close(model) }

        private func contextTokens(before: String, stride: Int) -> [Int32] {
            // Match the release's 16-character reservations and BOS behavior.
            let room = 79 - stride
            let recent = before.unicodeScalars.suffix(room + 1)
            let window = recent.count > room ? recent.suffix(room / 16 * 16) : recent.suffix(64)
            var context = [Int32(2)]
            context.reserveCapacity(window.count + 1)
            for scalar in window { context.append(ids[scalar.value] ?? 1) }
            return context
        }

        func tokenScores(before: String, title: String) -> [Float]? {
            let scalars = Array(title.unicodeScalars.prefix(33))
            guard (1...32).contains(scalars.count) else { return nil }
            let context = contextTokens(before: before, stride: scalars.count)
            let tokens = scalars.map { ids[$0.value] ?? 1 }
            var scores = [Float](repeating: 0, count: tokens.count)
            let success = capy_context_teacher_token_scores_interruptible(
                model, context, context.count, tokens, tokens.count, &scores,
                { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil
            )
            return success == 1 && scores.allSatisfy(\.isFinite) ? scores : nil
        }

        func score(before: String, titles: [String]) -> [Float]? {
            guard (1...8).contains(titles.count) else { return nil }
            let sizes = titles.map { Int32($0.unicodeScalars.prefix(33).count) }
            guard let longest = sizes.max(), let shortest = sizes.min(),
                  shortest > 0, longest <= 32 else { return nil }
            let stride = Int(longest)
            let context = contextTokens(before: before, stride: stride)
            var words = [Int32](repeating: 0, count: titles.count * stride)
            for (row, title) in titles.enumerated() {
                for (column, scalar) in title.unicodeScalars.enumerated() {
                    words[row * stride + column] = ids[scalar.value] ?? 1
                }
            }
            var scores = [Float](repeating: 0, count: titles.count)
            let success = capy_context_teacher_score_interruptible(model, context, context.count, words, sizes, sizes.count,
                                                       stride, &scores, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
            return success == 1 && scores.allSatisfy(\.isFinite) ? scores : nil
        }

        /// Score an arbitrary batch while staying inside the C engine's BATCH (8) and NODES (192) limits.
        func scoreAll(before: String, titles: [String]) -> [Float]? {
            guard !titles.isEmpty else { return [] }
            let tokenLists = titles.map { title -> [Int32] in
                title.unicodeScalars.prefix(33).map { ids[$0.value] ?? 1 }
            }
            guard tokenLists.allSatisfy({ (1...32).contains($0.count) }) else { return nil }
            var results = [Float]()
            results.reserveCapacity(titles.count)
            var start = 0
            while start < titles.count {
                if Task.isCancelled { return nil }
                var chunk = [String]()
                var trieNodes = [(parent: Int, token: Int32)]()
                var end = start
                while end < titles.count && chunk.count < 8 {
                    let tokens = tokenLists[end]
                    var simulated = trieNodes
                    var parent = -1
                    var fits = true
                    if tokens.count > 1 {
                        for col in 0..<(tokens.count - 1) {
                            let tok = tokens[col]
                            if let idx = simulated.firstIndex(where: { $0.parent == parent && $0.token == tok }) {
                                parent = idx
                            } else {
                                if simulated.count >= 192 {
                                    fits = false
                                    break
                                }
                                let nextIdx = simulated.count
                                simulated.append((parent: parent, token: tok))
                                parent = nextIdx
                            }
                        }
                    }
                    if fits {
                        trieNodes = simulated
                        chunk.append(titles[end])
                        end += 1
                    } else if chunk.isEmpty {
                        return nil
                    } else {
                        break
                    }
                }
                guard let batchScores = score(before: before, titles: chunk) else { return nil }
                results.append(contentsOf: batchScores)
                start = end
            }
            return results
        }

        /// Score up to 8 BOS-prefixed Unicode scalar sequences in a single batched trie pass,
        /// reusing the dedicated `BosContext` cache without disturbing `full_context`.
        func bosStats(sequences: [[UInt32]]) -> [SequenceStats] {
            guard !sequences.isEmpty else { return [] }
            func fallbackStats(length: Int) -> SequenceStats {
                let n = Float(max(1, length))
                return SequenceStats(
                    stats: CapyContextTeacherStats(
                        avg: -12.0, sum: -12.0 * n, min_tok: -16.0,
                        second_min_tok: -15.0, first_tok: -12.0, last_tok: -12.0
                    ),
                    unkCount: 0
                )
            }
            var results = sequences.map { fallbackStats(length: $0.count) }
            let validIndices = sequences.indices.filter { (1...32).contains(sequences[$0].count) }
            guard !validIndices.isEmpty else { return results }

            let bos: [Int32] = [2]
            func scoreOne(_ seq: [UInt32]) -> SequenceStats {
                var toks = [Int32](repeating: 0, count: seq.count)
                var unk: Int32 = 0
                for (i, cp) in seq.enumerated() {
                    if let tok = ids[cp] {
                        toks[i] = tok
                    } else {
                        toks[i] = 1
                        unk += 1
                    }
                }
                var sz: [Int32] = [Int32(seq.count)]
                var out = CapyContextTeacherStats()
                let ok = capy_context_teacher_score_stats(model, bos, 1, toks, &sz, 1, seq.count, &out)
                return ok == 1 ? SequenceStats(stats: out, unkCount: unk) : fallbackStats(length: seq.count)
            }

            if validIndices.count <= 8 {
                let batch = validIndices.count
                let stride = validIndices.map { sequences[$0].count }.max() ?? 1
                var bodies = [Int32](repeating: 0, count: batch * stride)
                var sizes = [Int32](repeating: 0, count: batch)
                var unks = [Int32](repeating: 0, count: batch)
                for (row, idx) in validIndices.enumerated() {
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
                let ok = capy_context_teacher_score_stats(model, bos, 1, bodies, sizes, batch, stride, &batchOut)
                if ok == 1 {
                    for (row, idx) in validIndices.enumerated() {
                        results[idx] = SequenceStats(stats: batchOut[row], unkCount: unks[row])
                    }
                    return results
                }
            }
            for idx in validIndices {
                results[idx] = scoreOne(sequences[idx])
            }
            return results
        }
    }

    private let folder: URL
    private let unified: UnifiedMacModelEngine?
    private var loaded: State?
    private var attemptedLoad = false

    init(folder: URL) {
        self.folder = folder
        self.unified = UnifiedMacModelEngine.hasUnifiedAsset(in: folder)
            ? UnifiedMacModelEngine.shared(for: folder)
            : nil
    }

    /// Call on memory pressure or when the keyboard switches away from this model.
    func evict() {
        unified?.evict()
        loaded = nil
        attemptedLoad = false
    }

    func prewarm() {
        guard !Task.isCancelled else { return }
        if let unified {
            unified.prewarm()
            return
        }
        guard !attemptedLoad else { return }
        loaded = State(folder: folder)
        attemptedLoad = true
    }

    func score(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        if let unified { return unified.score(before: before, titles: titles) }
        if !attemptedLoad {
            loaded = State(folder: folder)
            attemptedLoad = true
        }
        return loaded?.score(before: before, titles: titles)
    }

    func tokenScores(before: String, title: String) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        if let unified { return unified.tokenScores(before: before, title: title) }
        if !attemptedLoad {
            loaded = State(folder: folder)
            attemptedLoad = true
        }
        return loaded?.tokenScores(before: before, title: title)
    }

    func scoreAll(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        if let unified { return unified.scoreAll(before: before, titles: titles) }
        if !attemptedLoad {
            loaded = State(folder: folder)
            attemptedLoad = true
        }
        return loaded?.scoreAll(before: before, titles: titles)
    }

    func bosStats(sequences: [[UInt32]]) -> [SequenceStats]? {
        guard !Task.isCancelled else { return nil }
        if let unified { return unified.bosStats(sequences: sequences) }
        if !attemptedLoad {
            loaded = State(folder: folder)
            attemptedLoad = true
        }
        return loaded?.bosStats(sequences: sequences)
    }

    /// Use the leading same-length translations as the minimum contextual score
    /// for admitting a new swipe spelling into the visible candidate strip.
    func competitiveEndings(before: String, leaders: [String], alternatives: [String]) -> [Int] {
        guard !before.isEmpty, !leaders.isEmpty, !alternatives.isEmpty,
              let scores = score(before: before, titles: leaders + alternatives),
              let threshold = scores.prefix(leaders.count).max() else { return [] }
        let values = Array(scores.dropFirst(leaders.count))
        return alternatives.indices.filter { values[$0] >= threshold }
            .sorted { values[$0] == values[$1] ? $0 < $1 : values[$0] > values[$1] }
    }

    /// Call with same-length native candidates only, first entry the native leader.
    /// Returns nil to preserve the caller's original selection.
    func promotedIndex(before: String, offers: [Offer], minimumMargin: Double = 0.65) -> Int? {
        guard (2...8).contains(offers.count), let leader = offers.first, leader.nativeRank == 0 else { return nil }
        let length = leader.title.unicodeScalars.prefix(33).count
        guard (1...32).contains(length),
              offers.dropFirst().allSatisfy({ $0.nativeRank > 0 && $0.title.unicodeScalars.prefix(33).count == length }),
              let values = score(before: before, titles: offers.map(\.title)), !Task.isCancelled else { return nil }
        let base = Double(values[0])
        var best = base, choice = 0
        for index in 1..<offers.count {
            let value = Double(values[index]) - 0.65 * log1p(Double(offers[index].nativeRank))
            if value > best { best = value; choice = index }
        }
        return choice > 0 && best - base >= minimumMargin ? offers[choice].nativeRank : nil
    }
}
