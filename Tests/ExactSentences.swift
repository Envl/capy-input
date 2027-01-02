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

        // Counterfactual 1-edit rescue: adjacent transposition & fat-finger double-tap
        // when Rime has no exact full-span match.
        let transposed = decoder.candidates(
            raw: "zuixinzhezhangtuhaobnag", xiaohe: false, before: "",
            nativeTitles: ["最新"], coverage: "0"
        )
        precondition(transposed == ([], target), "Expected transposition rescue to recover \(target), got \(transposed)")

        let doubleTap = decoder.candidates(
            raw: "zuixinzhezhangtuhaobangg", xiaohe: false, before: "",
            nativeTitles: ["最新"], coverage: "0"
        )
        precondition(doubleTap == ([], target), "Expected double-tap rescue to recover \(target), got \(doubleTap)")

        let shortTranspose = decoder.candidates(
            raw: "womne", xiaohe: false, before: "",
            nativeTitles: ["我"], coverage: "0"
        )
        precondition(shortTranspose == ([], "我们"), "Expected womne -> 我们, got \(shortTranspose)")

        let greetingTranspose = decoder.candidates(
            raw: "nihoa", xiaohe: false, before: "",
            nativeTitles: ["你"], coverage: "0"
        )
        precondition(greetingTranspose == ([], "你好"), "Expected nihoa -> 你好, got \(greetingTranspose)")

        let collidedTranspose = decoder.candidates(
            raw: "jintina", xiaohe: false, before: "",
            nativeTitles: ["今"], coverage: "0"
        )
        precondition(collidedTranspose == ([], "今天"), "Expected jintina -> 今天, got \(collidedTranspose)")

        // Mode 3 mixed-abbreviation sentence decoding when exact Mode 0 does not accept raw.
        let mixedAbbr = decoder.candidates(
            raw: "jtwmquchifan", xiaohe: false, before: "",
            nativeTitles: ["今天"], coverage: "0"
        )
        precondition(mixedAbbr.nativeRanks.isEmpty && !mixedAbbr.sentence.isEmpty,
                     "Expected Mode 3 abbreviation decode for jtwmquchifan, got \(mixedAbbr)")

        // Alternate Double-Pinyin layouts (ZRM, MSPY with `;`, ABC, PYJJ, ST with `;`) map cleanly to Flypy.
        for (scheme, code, expected) in [
            (DoublePinyinConverter.Scheme.mspy, "m;tm", "明天"),
            (.zrm, "jntm", "今天"),
            (.abc, "jctw", "今天"),
            (.pyjj, "mqtj", "明天"),
            (.st, "m;tj", "明天"),
        ] {
            let decoded = decoder.candidates(
                raw: code, doublePinyin: scheme, before: "",
                nativeTitles: [expected], coverage: "0"
            )
            precondition(decoded.sentence == expected, "Expected \(scheme) \(code) -> \(expected), got \(decoded)")
        }

        // Guarded single-character promotion: promotes exact context-backed single Han,
        // rejects extendable unfinished Full Pinyin prefixes (`huan` -> `huang`).
        let singleWin = decoder.singleCharacterWinner(
            before: "猜猜我是", raw: "shui", doublePinyin: nil, nativeTitles: ["说", "谁", "水", "睡"]
        )
        precondition(singleWin == 1, "Expected 猜猜我是 + shui -> 谁 (slot 1), got \(String(describing: singleWin))")

        let extendableGuard = decoder.singleCharacterWinner(
            before: "我们一起去", raw: "huan", doublePinyin: nil, nativeTitles: ["换", "还", "欢"]
        )
        precondition(extendableGuard == nil, "Expected extendable prefix 'huan' to be guarded, got \(String(describing: extendableGuard))")

        print("Mac exact sentence checks passed (mixedAbbr=\(mixedAbbr.sentence), singleWin=\(singleWin!))")
    }
}
