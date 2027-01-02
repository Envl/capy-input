/// Lightweight listwise ranker for the UnifiedModel Chinese candidate beam.
/// Coefficients fitted in model-training/runs/2026-12-29-reranking/beam.
enum ChineseBeamReranker {
    static let maxTokenCount = 20
    static var grammarFeatureCount: Int { grammarWeights.count }

    struct Candidate {
        let title: String
        let tokens: [Int32]
        let beamScore: Float
        let lm: CapyContextTeacherStats
        let hasExactBias: Bool

        var beamAverage: Float { beamScore / Float(tokens.count) }
    }

    enum Input {
        case clean, noisyHard, noisySoft
    }

    private struct ModeWeights {
        let beamAverage: Float
        let lmAverage: Float
        let beamTotal: Float
        let lmTotal: Float
        let length: Float
        let lmMinimum: Float
        let lmFirst: Float
        let lmLast: Float
    }

    private static let clean = ModeWeights(
        beamAverage: -0.297148, lmAverage: 0.041505, beamTotal: 0.239405, lmTotal: 0.319322,
        length: -0.471878, lmMinimum: -0.034082, lmFirst: -0.044728, lmLast: 0.111026
    )
    private static let noisyHard = ModeWeights(
        beamAverage: 0.233580, lmAverage: 0.096056, beamTotal: 0.162392, lmTotal: 0.295117,
        length: -0.191862, lmMinimum: -0.056827, lmFirst: -0.149985, lmLast: 0.076882
    )
    private static let noisySoft = ModeWeights(
        beamAverage: 0.442901, lmAverage: -0.006285, beamTotal: 0.169165, lmTotal: 0.272696,
        length: 0.200122, lmMinimum: -0.070165, lmFirst: -0.072567, lmLast: 0.111686
    )

    private static let beamWithEndWeight: Float = 0.241783
    private static let lmSecondMinimumWeight: Float = 0.051212
    private static let lmMiddleWeight: Float = 0.005317
    private static let lengthFromBeamLeaderWeight: Float = -0.354090
    private static let lengthSquaredWeight: Float = 0.003944
    private static let adjacentRepeatWeight: Float = 0.413963
    private static let repeatWeight: Float = -0.443044

    // Mean, weakest, bigram, segment, and crossing from ChineseCollocationGrammar.
    private static let grammarWeights: [Float] = [0.326704, 0.197955, -0.121067, -0.225178, 0.062494]

    static func scores(candidates: [Candidate], baseline: [Float], input: Input,
                       grammarFeatures: (String) -> [Float]) -> [Float]? {
        guard candidates.count > 1, candidates.count == baseline.count,
              candidates.allSatisfy({ (1...maxTokenCount).contains($0.tokens.count) && $0.beamScore.isFinite }),
              baseline.allSatisfy(\.isFinite) else { return nil }

        let weights: ModeWeights = switch input {
        case .clean: clean
        case .noisyHard: noisyHard
        case .noisySoft: noisySoft
        }

        var baselineLeader = 0
        var beamLeader = 0
        for index in candidates.indices.dropFirst() {
            if baseline[index] > baseline[baselineLeader] { baselineLeader = index }
            if candidates[index].beamAverage > candidates[beamLeader].beamAverage { beamLeader = index }
        }
        // Exact personalized and document-backed winners keep their current ranking.
        guard !candidates[baselineLeader].hasExactBias else { return nil }

        let leaderLength = Float(candidates[beamLeader].tokens.count)
        var adjustments = [Float](repeating: 0, count: candidates.count)
        for (index, candidate) in candidates.enumerated() {
            guard !Task.isCancelled else { return nil }
            if candidate.hasExactBias { continue }
            let stats = candidate.lm
            let length = Float(candidate.tokens.count)
            let lmMiddle = length > 2 ? (stats.sum - stats.first_tok - stats.last_tok) / (length - 2) : stats.avg
            let adjacentRepeats = zip(candidate.tokens, candidate.tokens.dropFirst()).reduce(into: 0) { count, pair in
                if pair.0 == pair.1 { count += 1 }
            }
            let repeats = candidate.tokens.count - Set(candidate.tokens).count
            let grammar = grammarFeatures(candidate.title)
            guard grammar.count == grammarWeights.count else { return nil }

            var score = weights.beamAverage * candidate.beamAverage + weights.beamTotal * candidate.beamScore
            score += weights.lmAverage * stats.avg + weights.lmTotal * stats.sum + weights.lmMinimum * stats.min_tok
            score += weights.lmFirst * stats.first_tok + weights.lmLast * stats.last_tok
            score += weights.length * length + lengthSquaredWeight * length * length
            score += beamWithEndWeight * candidate.beamScore / (length + 1)
            score += lmSecondMinimumWeight * stats.second_min_tok + lmMiddleWeight * lmMiddle
            score += lengthFromBeamLeaderWeight * abs(length - leaderLength)
            score += adjacentRepeatWeight * Float(adjacentRepeats) + repeatWeight * Float(repeats)
            for (value, weight) in zip(grammar, grammarWeights) {
                score += value * weight
            }
            guard score.isFinite else { return nil }
            adjustments[index] = score
        }

        // Center the adjustment so an exact biased runner-up keeps its original score.
        let reference = adjustments[baselineLeader]
        let scores = candidates.indices.map { index in
            candidates[index].hasExactBias ? baseline[index] : baseline[index] + (adjustments[index] - reference)
        }
        return scores.allSatisfy(\.isFinite) ? scores : nil
    }

    static func order(for scores: [Float]) -> [Int] {
        scores.indices.sorted { a, b in
            scores[a] == scores[b] ? a < b : scores[a] > scores[b]
        }
    }
}
