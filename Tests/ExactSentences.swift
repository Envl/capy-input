import Foundation

@main
enum ExactSentences {
    static func main() {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let decoder = ExactSentenceDecoder(folder: folder) else { fatalError("Cannot load the Mac sentence decoder") }

        let paragraph = String(repeating: "前", count: 40) + "，"
        precondition(ChineseInputContext.paragraphSuffix(paragraph, limit: 32) == String(paragraph.suffix(32)))
        for (limit, xiaohe) in [(24, false), (12, true)] {
            precondition(ChineseInputContext.decoderPrefix(paragraph, keyCount: limit, xiaohe: xiaohe) == String(paragraph.suffix(16)))
            precondition(ChineseInputContext.decoderPrefix(paragraph, keyCount: limit + 1, xiaohe: xiaohe).isEmpty)
            precondition(ChineseInputContext.decoderPrefix(paragraph + "后", keyCount: limit + 1, xiaohe: xiaohe) == "后")
        }
        for boundary in ["\r\n", "\t", "\u{001f}", "\u{2028}", "\u{2029}"] {
            precondition(ChineseInputContext.paragraphSuffix("前" + boundary + "后。", limit: 32) == "后。")
            precondition(ChineseInputContext.paragraphSuffix("前" + boundary + "abc！", limit: 32).isEmpty)
        }

        let raw = "zvxbvevhtuhcbh"
        let target = "最新这张图好棒"
        for (keys, flypy) in [(raw, true), ("zuixinzhezhangtuhaobang", false)] {
            let native = ["最新这张图好办", "最新这张图好不", "最新这张图很棒", "最新"]
            let result = decoder.candidates(raw: keys, xiaohe: flypy, before: "", nativeTitles: native, coverage: "1110")
            precondition(result == ([], target))

            let withExact = decoder.candidates(raw: keys, xiaohe: flypy, before: "", nativeTitles: native + [target], coverage: "11101")
            precondition(withExact == ([5], target))
        }
        // Both readings consume all of the keys. The original Rime choice wins,
        // even when the neural decoder prefers a different homophone.
        let homophones = decoder.candidates(raw: "uijm", xiaohe: true, before: "", nativeTitles: ["事件", "时间"], coverage: "11")
        precondition(homophones == ([1, 2], "时间"))
        let literal = decoder.candidates(raw: "test", xiaohe: false, before: "", nativeTitles: ["Test"], coverage: "2")
        precondition(literal.nativeRanks == [1])
        let polyphone = decoder.candidates(raw: "chongqing", xiaohe: false, before: "", nativeTitles: ["重庆"], coverage: "1")
        precondition(polyphone.nativeRanks == [1])
        let partial = decoder.candidates(raw: raw, xiaohe: true, before: "", nativeTitles: ["自选", "最新"], coverage: "00")
        precondition(partial == ([], target))
        let oldFilter = decoder.candidates(raw: raw, xiaohe: true, before: "", nativeTitles: [target], coverage: "")
        precondition(oldFilter == ([], ""))
        print("Mac exact sentence checks passed")
    }
}
