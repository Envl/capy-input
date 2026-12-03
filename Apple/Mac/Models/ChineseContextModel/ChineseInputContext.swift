import Foundation

enum ChineseInputContext {
    /// UIKit hosts may include the marked preedit in the document proxy.
    /// ASCII, whitespace and punctuation at the boundary suppress the model.
    static func context(before: String?, marked: String) -> String {
        guard var text = before?[...] else { return "" }
        if !marked.isEmpty, text.hasSuffix(marked) { text = text.dropLast(marked.count) }
        let suffix = text.unicodeScalars.reversed().prefix(8).prefix(while: isHan)
        return String(String.UnicodeScalarView(suffix.reversed()))
    }

    static func isHan(_ scalar: Unicode.Scalar) -> Bool { (0x3400...0x9fff).contains(scalar.value) }
}
