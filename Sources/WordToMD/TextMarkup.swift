import CommonConverterSwift
import Foundation
import MarkdownSwift
import OOXMLSwift

/// 一段文字要加上的標記
struct TextMarkup {
    private struct Emphasis: Equatable {
        let bold: Bool
        let italic: Bool
    }

    private struct Decoration: Equatable {
        let strikethrough: Bool
        // 只有開啟 HTML extensions 時才輸出
        let underline: Bool
        let verticalAlign: VerticalAlign?
        let highlight: Bool
    }

    private let emphasis: Emphasis
    private let decoration: Decoration

    init(_ properties: RunProperties, options: ConversionOptions) {
        emphasis = Emphasis(bold: properties.bold, italic: properties.italic)
        let html = options.useHTMLExtensions
        decoration = Decoration(
            strikethrough: properties.strikethrough,
            underline: html && properties.underline != nil,
            verticalAlign: html ? properties.verticalAlign : nil,
            highlight: html && properties.highlight != nil)
    }

    /// 相鄰的幾段文字。Word 常把格式相同的文字拆成好幾個 run，所以共有的
    /// 標記只加一次：`**a****b**` 和 `~~a~~~~**b**~~` 都不會顯示成預期的格式。
    static func render(_ segments: [(text: String, markup: TextMarkup)]) -> String {
        joining(segments, by: \.markup.decoration) { decoration, segments in
            apply(decoration, to: joining(segments, by: \.markup.emphasis) { emphasis, segments in
                apply(emphasis, to: segments.map(\.text).joined())
            })
        }
    }

    /// 把 `key` 相同的相鄰元素分成一組，接起各組的結果
    private static func joining<Element, Key: Equatable>(
        _ elements: [Element], by key: (Element) -> Key, _ render: (Key, [Element]) -> String
    ) -> String {
        var groups: [(key: Key, elements: [Element])] = []
        for element in elements {
            if groups.last?.key == key(element) {
                groups[groups.count - 1].elements.append(element)
            } else {
                groups.append((key(element), [element]))
            }
        }
        return groups.map { render($0.key, $0.elements) }.joined()
    }

    private static func apply(_ emphasis: Emphasis, to text: String) -> String {
        surrounding(text) { text in
            switch (emphasis.bold, emphasis.italic) {
            case (true, true): return MarkdownInline.boldItalic(text)
            case (true, false): return MarkdownInline.bold(text)
            case (false, true): return MarkdownInline.italic(text)
            case (false, false): return text
            }
        }
    }

    private static func apply(_ decoration: Decoration, to text: String) -> String {
        var result = decoration.strikethrough ? surrounding(text, with: MarkdownInline.strikethrough) : text
        if decoration.underline { result = MarkdownInline.rawHTML("<u>\(result)</u>") }
        if decoration.verticalAlign == .superscript { result = MarkdownInline.rawHTML("<sup>\(result)</sup>") }
        if decoration.verticalAlign == .subscript { result = MarkdownInline.rawHTML("<sub>\(result)</sub>") }
        if decoration.highlight { result = MarkdownInline.rawHTML("<mark>\(result)</mark>") }
        return result
    }

    /// `**Name: **` 不是粗體：標記要緊貼文字，頭尾的空白留在外面
    private static func surrounding(_ text: String, with markers: (String) -> String) -> String {
        let core = text.trimmingCharacters(in: .whitespaces)
        guard !core.isEmpty, let range = text.range(of: core) else { return text }
        return text.replacingCharacters(in: range, with: markers(core))
    }
}

/// 段落裡各行的開頭
enum MarkdownLines {
    /// 去掉每一行開頭的空白（四個以上會變成程式碼區塊），並跳脫換行後
    /// 會被讀成清單、標題、引用或分隔線的開頭。
    static func normalized(_ paragraph: String) -> String {
        let hardBreak = MarkdownInline.hardBreakBackslash()
        let lines = paragraph.components(separatedBy: hardBreak).map { line in
            String(line.drop { $0 == " " || $0 == "\t" })
        }
        return ([lines[0]] + lines.dropFirst().map(escapingBlockStart)).joined(separator: hardBreak)
    }

    private static func escapingBlockStart(_ line: String) -> String {
        if let number = line.range(of: #"^[0-9]{1,9}(?=[.)](\s|$))"#, options: .regularExpression) {
            return line.replacingCharacters(in: number.upperBound..<number.upperBound, with: "\\")
        }
        let marker = #"^([-+*](\s|$)|#{1,6}(\s|$)|>|=+\s*$|-+\s*$|([-*_])(\s*\4){2,}\s*$|```|~~~)"#
        return line.range(of: marker, options: .regularExpression) == nil ? line : "\\" + line
    }
}
