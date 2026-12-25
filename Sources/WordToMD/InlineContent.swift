import Foundation
import OOXMLSwift

/// 段落或連結裡一段有順序的內容
enum InlinePiece {
    case run(Run)
    case hyperlink(Hyperlink)
    /// `m:oMath` 是一個公式；`m:oMathPara`（獨立公式）可以有好幾個
    case math([OMMLToLaTeX.Formula], isDisplay: Bool)
}

extension Paragraph {
    /// 依 Word 檔裡的順序列出段落內容（#2、#3、#5）
    ///
    /// `DocxReader` 從 1 開始把順序寫進 `position`。沒有編號的（用程式建立的
    /// 文件）排在後面，先 runs、後 hyperlinks，和 `DocxWriter` 寫出時相同。
    var inlinePieces: [InlinePiece] {
        // `DocxReader` 把移走的文字也放進 runs；它在移入的位置另有一份
        let movedAway = Set(revisions.filter { $0.type == .moveFrom }.map(\.id))
        var pieces: [(position: Int?, content: [InlinePiece])] = []
        for run in runs where !(run.revisionId.map(movedAway.contains) ?? false) {
            pieces.append((run.position, run.inlinePieces))
        }
        pieces += hyperlinks.map { ($0.position, [.hyperlink($0)]) }
        pieces += fieldSimples.map { ($0.position, $0.runs.flatMap(\.inlinePieces)) }
        pieces += contentControls.map { ($0.position, $0.inlinePieces) }
        pieces += smartTags.map { ($0.position, InlineXML.pieces(in: $0.rawXML)) }
        pieces += customXmlBlocks.map { ($0.position, InlineXML.pieces(in: $0.rawXML)) }
        pieces += bidiOverrides.map { ($0.position, InlineXML.pieces(in: $0.rawXML)) }
        pieces += unrecognizedChildren.map { ($0.position, InlineXML.pieces(in: $0.rawXML)) }

        func order(_ position: Int?) -> Int {
            guard let position, position > 0 else { return Int.max }
            return position
        }
        return pieces.enumerated()
            .sorted { (order($0.element.position), $0.offset) < (order($1.element.position), $1.offset) }
            .flatMap(\.element.content)
    }
}

extension Hyperlink {
    var inlinePieces: [InlinePiece] {
        guard !children.isEmpty else { return runs.flatMap(\.inlinePieces) }
        return children.flatMap { child -> [InlinePiece] in
            switch child {
            case .run(let run): return run.inlinePieces
            case .rawXML(let xml): return InlineXML.pieces(in: xml)
            }
        }
    }
}

private extension Run {
    var inlinePieces: [InlinePiece] {
        guard let rawXML, rawXML.contains("oMath") else { return [.run(self)] }
        return [.run(self)] + InlineXML.pieces(in: rawXML)
    }
}

private extension ContentControl {
    var inlinePieces: [InlinePiece] {
        InlineXML.pieces(in: content) + children.flatMap(\.inlinePieces)
    }
}

/// 讀 ooxml-swift 以原始 XML 保留的行內內容：文字、粗斜體與刪除線、公式
enum InlineXML {
    static func pieces(in xml: String) -> [InlinePiece] {
        guard xml.contains("<") else { return xml.isEmpty ? [] : [.run(Run(text: xml))] }
        guard let root = parse(xml) else {
            let text = xml.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return text.isEmpty ? [] : [.run(Run(text: text))]
        }
        return pieces(under: root)
    }

    static func childElements(of element: XMLElement) -> [XMLElement] {
        (element.children ?? []).compactMap { $0 as? XMLElement }
    }

    /// 片段用到的前綴可能宣告在文件更上層，這裡補上宣告才能解析
    private static func parse(_ xml: String) -> XMLElement? {
        let pattern = try? NSRegularExpression(pattern: "[<\\s/]([A-Za-z_][\\w.-]*):[A-Za-z_]")
        let matches = pattern?.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) ?? []
        let prefixes = Set(matches.compactMap { Range($0.range(at: 1), in: xml).map { String(xml[$0]) } })
        let declarations = prefixes.subtracting(["xml", "xmlns"]).sorted()
            .map { " xmlns:\($0)=\"urn:\($0)\"" }.joined()
        let wrapped = "<root\(declarations)>\(xml)</root>"
        return try? XMLDocument(data: Data(wrapped.utf8), options: [.nodePreserveWhitespace]).rootElement()
    }

    /// 不輸出的內容：已刪除或移走的文字、圖形，以及和 `Choice` 重複的 `Fallback`
    private static let skipped: Set<String> = ["del", "moveFrom", "drawing", "pict", "object", "Fallback"]

    private static func pieces(under element: XMLElement) -> [InlinePiece] {
        childElements(of: element).flatMap(pieces(of:))
    }

    private static func pieces(of element: XMLElement) -> [InlinePiece] {
        let name = element.localName ?? ""
        if skipped.contains(name) || name.hasSuffix("Pr") { return [] }
        switch name {
        case "oMath":
            return [.math([OMMLToLaTeX.formula(from: element)], isDisplay: false)]
        case "oMathPara":
            let formulas = childElements(of: element).filter { $0.localName == "oMath" }
            return [.math(formulas.map(OMMLToLaTeX.formula(from:)), isDisplay: true)]
        case "r":
            return runPieces(element)
        default:
            return pieces(under: element)
        }
    }

    private static func runPieces(_ element: XMLElement) -> [InlinePiece] {
        var properties = RunProperties()
        if let rPr = childElements(of: element).first(where: { $0.localName == "rPr" }) {
            properties.bold = isOn("b", in: rPr)
            properties.italic = isOn("i", in: rPr)
            properties.strikethrough = isOn("strike", in: rPr)
        }
        return childElements(of: element).flatMap { child -> [InlinePiece] in
            switch child.localName ?? "" {
            case "t": return [.run(Run(text: child.stringValue ?? "", properties: properties))]
            case "br", "cr", "tab": return [.run(Run(text: " ", properties: properties))]
            case "oMath", "oMathPara", "AlternateContent": return pieces(of: child)
            default: return []
            }
        }
    }

    private static func isOn(_ name: String, in properties: XMLElement) -> Bool {
        guard let element = childElements(of: properties).first(where: { $0.localName == name }) else { return false }
        let value = (element.attributes ?? []).first { $0.localName == "val" }?.stringValue
        return !["0", "false", "off"].contains(value ?? "")
    }
}
