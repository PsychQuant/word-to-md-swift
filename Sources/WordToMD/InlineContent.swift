import Foundation
import OOXMLSwift

/// 接受所有修訂後的一個段落
///
/// 段落標記被刪除時，內容接到下一段，樣式以留下的那一段為準（見 `BodyBlock`）。
struct AcceptedParagraph {
    let paragraph: Paragraph
    let hasPageBreak: Bool
    /// 不含頭尾的換行，也不含不顯示的欄位代碼和註解標記
    let fragments: [InlineFragment]

    /// `block` 不是段落時回傳 nil
    init?(_ block: BodyBlock) {
        guard let paragraph = block.paragraph else { return nil }
        self.paragraph = paragraph
        hasPageBreak = (block.joined + [paragraph]).contains(where: \.hasPageBreak)
        let visible = block.inlineFragments().filter { fragment in
            if case .reference(.comment, _) = fragment.content { return false }
            return !fragment.isFieldCode
        }
        func isBreak(_ fragment: InlineFragment) -> Bool {
            if case .lineBreak = fragment.content { return true }
            return false
        }
        let start = visible.firstIndex { !isBreak($0) } ?? visible.endIndex
        let end = visible.lastIndex { !isBreak($0) }.map { $0 + 1 } ?? start
        fragments = Array(visible[start..<end])
    }

    static func list(_ paragraphs: [Paragraph]) -> [AcceptedParagraph] {
        paragraphs.map(BodyChild.paragraph).blocks(showing: .accepted).compactMap(AcceptedParagraph.init)
    }

    var properties: ParagraphProperties { paragraph.properties }
    var pieces: [InlinePiece] { InlinePiece.pieces(from: fragments) }

    /// 連結以外的文字和格式，換行是 `"\n"`，定位字元是空白
    var ownText: [(text: String, properties: RunProperties)] { text(includingHyperlinks: false) }
    /// 全部的文字，包含連結
    var text: String { text(includingHyperlinks: true).map(\.text).joined() }

    private func text(includingHyperlinks: Bool) -> [(text: String, properties: RunProperties)] {
        fragments.compactMap { fragment in
            guard includingHyperlinks || fragment.hyperlink == nil else { return nil }
            let properties = fragment.formatting ?? RunProperties()
            switch fragment.content {
            case .text(let text): return (text, properties)
            case .lineBreak: return ("\n", properties)
            case .tab: return (" ", properties)
            default: return nil
            }
        }
    }
}

/// 段落或連結裡一段有順序的內容
enum InlinePiece {
    case text(String, RunProperties, isCode: Bool)
    case lineBreak
    case tab(RunProperties)
    case drawing(Drawing)
    /// `m:oMath` 是一個公式；`m:oMathPara`（獨立公式）可以有好幾個
    case math([OMMLToLaTeX.Formula], isDisplay: Bool)
    case footnote(Int)
    case endnote(Int)
    indirect case hyperlink(HyperlinkTarget, [InlinePiece])

    struct HyperlinkTarget {
        var relationshipId: String?
        var anchor: String?
        var url: String?
    }

    /// 同一個段落的片段；連結裡的片段收成一個 `.hyperlink`
    static func pieces(from fragments: [InlineFragment]) -> [InlinePiece] {
        let fragments = addingRubyAnnotations(to: fragments)
        var pieces: [InlinePiece] = []
        var index = 0
        while index < fragments.count {
            guard let (link, target) = fragments[index].hyperlink else {
                if let piece = piece(from: fragments[index]) { pieces.append(piece) }
                index += 1
                continue
            }
            let end = fragments[index...].firstIndex { $0.hyperlink?.index != link } ?? fragments.count
            pieces.append(.hyperlink(target, fragments[index..<end].compactMap(piece(from:))))
            index = end
        }
        return pieces
    }

    private static func piece(from fragment: InlineFragment) -> InlinePiece? {
        let properties = fragment.formatting ?? RunProperties()
        switch fragment.content {
        case .text(let text):
            return .text(text, properties, isCode: fragment.semantic?.type == .codeBlock)
        case .lineBreak:
            return .lineBreak
        case .tab:
            return .tab(properties)
        case .symbol(_, let code):
            return symbol(code).map { .text($0, properties, isCode: false) }
        case .formula(let xml, let isDisplay):
            return .math(OMMLToLaTeX.formulas(in: xml), isDisplay: isDisplay)
        case .drawing(let drawing):
            return .drawing(drawing)
        case .reference(.footnote, let id?):
            return .footnote(id)
        case .reference(.endnote, let id?):
            return .endnote(id)
        case .reference, .fieldCode, .unsupported:
            return nil
        }
    }

    /// 私用區的字碼（例如 Wingdings）只有搭配字型才有意義，不輸出
    private static func symbol(_ code: String?) -> String? {
        guard let value = code.flatMap({ UInt32($0, radix: 16) }), value >= 0x20,
              !(0xE000...0xF8FF).contains(value), let scalar = Unicode.Scalar(value) else { return nil }
        return String(Character(scalar))
    }

    /// 注音放在本文後面的括號裡：`漢字(かんじ)`
    private static func addingRubyAnnotations(to fragments: [InlineFragment]) -> [InlineFragment] {
        var result: [InlineFragment] = []
        for (index, fragment) in fragments.enumerated() {
            result.append(fragment)
            guard let (ruby, annotation) = fragment.ruby, !annotation.isEmpty,
                  index + 1 == fragments.count || fragments[index + 1].ruby?.index != ruby else { continue }
            result.append(InlineFragment(
                content: .text("(\(annotation))"), formatting: fragment.formatting, containers: fragment.containers))
        }
        return result
    }
}

extension InlineFragment {
    var hyperlink: (index: Int, target: InlinePiece.HyperlinkTarget)? {
        for container in containers {
            if case .hyperlink(let relationshipId, let anchor, let url, _) = container.kind {
                return (container.index, .init(relationshipId: relationshipId, anchor: anchor, url: url))
            }
        }
        return nil
    }

    fileprivate var ruby: (index: Int, annotation: String)? {
        for container in containers {
            if case .ruby(let annotation) = container.kind { return (container.index, annotation) }
        }
        return nil
    }
}

/// 解析 ooxml-swift 以原始 XML 交出的公式
enum InlineXML {
    static func childElements(of element: XMLElement) -> [XMLElement] {
        (element.children ?? []).compactMap { $0 as? XMLElement }
    }

    /// 片段用到的前綴可能宣告在文件更上層，這裡補上宣告才能解析
    static func parse(_ xml: String) -> XMLElement? {
        let pattern = try? NSRegularExpression(pattern: "[<\\s/]([A-Za-z_][\\w.-]*):[A-Za-z_]")
        let matches = pattern?.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) ?? []
        let prefixes = Set(matches.compactMap { Range($0.range(at: 1), in: xml).map { String(xml[$0]) } })
        let declarations = prefixes.subtracting(["xml", "xmlns"]).sorted()
            .map { " xmlns:\($0)=\"urn:\($0)\"" }.joined()
        let wrapped = "<root\(declarations)>\(xml)</root>"
        return try? XMLDocument(data: Data(wrapped.utf8), options: [.nodePreserveWhitespace]).rootElement()
    }
}
