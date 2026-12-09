import Foundation

/// A single worker backed by the unified `CAPYUNI1` (`UnifiedModel.bin`) backbone.
/// Calling from the main actor suspends until inference finishes.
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
           UnifiedMacModelEngine.hasUnifiedAsset(in: resources) {
            return resources
        }
        return Bundle.main.bundleURL.appendingPathComponent("Models", isDirectory: true)
    }

    private let unified: UnifiedMacModelEngine?

    init(folder: URL) {
        self.unified = UnifiedMacModelEngine.hasUnifiedAsset(in: folder)
            ? UnifiedMacModelEngine.shared(for: folder)
            : nil
    }

    /// Call on memory pressure or when the keyboard switches away from this model.
    func evict() {
        unified?.evict()
    }

    func prewarm() {
        guard !Task.isCancelled else { return }
        unified?.prewarm()
    }

    func score(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        return unified?.score(before: before, titles: titles)
    }

    func tokenScores(before: String, title: String) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        return unified?.tokenScores(before: before, title: title)
    }

    func scoreAll(before: String, titles: [String]) -> [Float]? {
        guard !Task.isCancelled else { return nil }
        return unified?.scoreAll(before: before, titles: titles)
    }

    func bosStats(sequences: [[UInt32]]) -> [SequenceStats]? {
        guard !Task.isCancelled else { return nil }
        return unified?.bosStats(sequences: sequences)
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
