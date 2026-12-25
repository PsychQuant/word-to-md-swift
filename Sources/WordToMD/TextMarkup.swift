import CommonConverterSwift
import Foundation
import MarkdownSwift
import OOXMLSwift

/// 一段文字要加上的標記
struct TextMarkup: Equatable {
    private let bold: Bool
    private let italic: Bool
    private let strikethrough: Bool
    // 只有開啟 HTML extensions 時才輸出
    private let underline: Bool
    private let verticalAlign: VerticalAlign?
    private let highlight: Bool

    init(_ properties: RunProperties, options: ConversionOptions) {
        bold = properties.bold
        italic = properties.italic
        strikethrough = properties.strikethrough
        let html = options.useHTMLExtensions
        underline = html && properties.underline != nil
        verticalAlign = html ? properties.verticalAlign : nil
        highlight = html && properties.highlight != nil
    }

    func apply(to text: String) -> String {
        // `**Name: **` 不是粗體：標記要緊貼文字，頭尾的空白留在外面
        let core = text.trimmingCharacters(in: .whitespaces)
        var result = text
        if !core.isEmpty, let range = text.range(of: core) {
            result.replaceSubrange(range, with: emphasized(core))
        }
        if underline { result = MarkdownInline.rawHTML("<u>\(result)</u>") }
        if verticalAlign == .superscript { result = MarkdownInline.rawHTML("<sup>\(result)</sup>") }
        if verticalAlign == .subscript { result = MarkdownInline.rawHTML("<sub>\(result)</sub>") }
        if highlight { result = MarkdownInline.rawHTML("<mark>\(result)</mark>") }
        return result
    }

    private func emphasized(_ text: String) -> String {
        var result = text
        if bold && italic {
            result = MarkdownInline.boldItalic(result)
        } else if bold {
            result = MarkdownInline.bold(result)
        } else if italic {
            result = MarkdownInline.italic(result)
        }
        return strikethrough ? MarkdownInline.strikethrough(result) : result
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
