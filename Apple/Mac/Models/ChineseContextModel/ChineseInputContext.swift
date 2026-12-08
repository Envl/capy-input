import Foundation

enum ChineseInputContext {
    static func paragraphSuffix(_ text: String, limit: Int) -> String {
        let recent = text.unicodeScalars.suffix(limit).reversed().prefix {
            $0.value >= 32 && !(0x7f...0x9f).contains($0.value)
                && $0.value != 0x2028 && $0.value != 0x2029
        }
        guard recent.contains(where: isHan) else { return "" }
        return String(String.UnicodeScalarView(recent.reversed()))
    }

    static func decoderPrefix(_ text: String, keyCount: Int, xiaohe: Bool) -> String {
        if keyCount <= (xiaohe ? 12 : 24) {
            return paragraphSuffix(text, limit: 16)
        }
        let recent = text.unicodeScalars.reversed().prefix(8).prefix(while: isHan)
        return String(String.UnicodeScalarView(recent.reversed()))
    }

    static func isHan(_ scalar: Unicode.Scalar) -> Bool { (0x3400...0x9fff).contains(scalar.value) }
}
