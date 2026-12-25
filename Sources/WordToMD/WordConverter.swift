import Foundation
import CommonConverterSwift
import OOXMLSwift
import MarkdownSwift

/// Word 轉 Markdown 轉換器
///
/// 遵循資訊下沉原則（docs/lossless-conversion.md §3.4）：
/// 每個元素在能被表達的最低 Tier 中表達。
public struct WordConverter: DocumentConverter {
    public static let sourceFormat = "docx"

    public init() {}

    public func convert<W: CommonConverterSwift.StreamingOutput>(
        input: URL,
        output: inout W,
        options: ConversionOptions
    ) throws {
        let document = try DocxReader.read(from: input)
        try convert(document: document, output: &output, options: options)
    }

    /// 直接從 WordDocument 轉換（供 MCP 等已載入文件的場景使用）
    public func convert<W: CommonConverterSwift.StreamingOutput>(
        document: WordDocument,
        output: inout W,
        options: ConversionOptions = .default
    ) throws {
        // 建立轉換上下文（收集 footnote definitions 等跨段落資訊）
        var context = ConversionContext(document: document, options: options)

        // Tier 3: 收集文件級 metadata
        if options.fidelity == .marker {
            context.metadataCollector = MetadataCollector()
            context.metadataCollector?.collectDocument(document)
        }

        // Tier 2+: 初始化圖片提取器
        if options.fidelity >= .markdownWithFigures, let figDir = options.figuresDirectory {
            context.figureExtractor = FigureExtractor(directory: figDir)
            try context.figureExtractor?.createDirectory()
        }

        let blocks = document.body.children.blocks(showing: .accepted)

        // Practical Mode: heading heuristic pre-scan
        if options.headingHeuristic {
            var heuristic = HeadingHeuristic()
            heuristic.analyze(blocks.compactMap(AcceptedParagraph.init), styles: document.styles)
            context.headingHeuristic = heuristic
        }

        if options.includeFrontmatter {
            try writeFrontmatter(document: document, output: &output)
        }

        for block in blocks {
            try processBlock(block, context: &context, output: &output)

            // Tier 3: 收集元素級 metadata
            if options.fidelity == .marker {
                context.metadataCollector?.collectBlock(block, index: block.index)
            }
        }

        // 輸出 footnote definitions（資訊下沉：footnotes 屬於 Tier 1）
        try emitFootnoteDefinitions(context: context, output: &output)

        // Tier 3: 寫出 metadata sidecar
        if options.fidelity == .marker, let metaURL = options.metadataOutput {
            try context.metadataCollector?.writeYAML(to: metaURL)
        }
    }

    /// 從 WordDocument 直接轉為字串
    public func convertToString(
        document: WordDocument,
        options: ConversionOptions = .default
    ) throws -> String {
        var writer = CommonConverterSwift.StringOutput()
        try convert(document: document, output: &writer, options: options)
        return writer.content
    }

    // MARK: - Frontmatter

    private func writeFrontmatter<W: CommonConverterSwift.StreamingOutput>(
        document: WordDocument,
        output: inout W
    ) throws {
        try output.writeLine("---")

        let props = document.properties
        if let title = props.title, !title.isEmpty {
            try output.writeLine("title: \"\(escapeYAML(title))\"")
        }
        if let author = props.creator, !author.isEmpty {
            try output.writeLine("author: \"\(escapeYAML(author))\"")
        }
        if let subject = props.subject, !subject.isEmpty {
            try output.writeLine("subject: \"\(escapeYAML(subject))\"")
        }

        try output.writeLine("---")
        try output.writeBlankLine()
    }

    // MARK: - Body Child Dispatch

    /// Recursive dispatcher for BodyChild kinds. Handles paragraph, table,
    /// and block-level ContentControl wrappers (ooxml-swift v0.15.0+).
    /// Block-level SDTs are transparent to Markdown — children are emitted
    /// in order; the SDT wrapper itself produces no Markdown output.
    private func processBlock<W: CommonConverterSwift.StreamingOutput>(
        _ block: BodyBlock,
        context: inout ConversionContext,
        output: inout W
    ) throws {
        switch block.child {
        case .paragraph:
            guard let paragraph = AcceptedParagraph(block) else { return }
            try processParagraph(paragraph, context: &context, output: &output)
        case .table(let table):
            try processTable(table, context: &context, output: &output)
        case .contentControl(_, children: let children):
            for block in children.blocks(showing: .accepted) {
                try processBlock(block, context: &context, output: &output)
            }
        case .bookmarkMarker, .rawBlockElement:
            // Body-level markers (ooxml-swift v0.19.6+ for #58) emit no
            // Markdown — they carry structural anchors only.
            break
        }
    }

    // MARK: - Paragraph Processing

    private func processParagraph<W: CommonConverterSwift.StreamingOutput>(
        _ paragraph: AcceptedParagraph,
        context: inout ConversionContext,
        output: inout W
    ) throws {
        // Horizontal rule: page break → ---（tier_min = 1）
        if paragraph.hasPageBreak || paragraph.properties.pageBreakBefore {
            try output.writeLine("---")
            try output.writeBlankLine()
            // 如果段落只有 page break 沒有文字，到此結束
            if paragraph.pieces.isEmpty {
                return
            }
        }

        // Code block 偵測（tier_min = 1）
        if let styleName = paragraph.properties.style,
           isCodeStyle(styleName, styles: context.styles) {
            let rawText = plainText(of: paragraph.pieces)
            if !rawText.isEmpty {
                // 收集連續的 code style 段落，累積成一個 code block
                // 目前先簡單輸出單行 code block（用 fenced）
                try output.writeLine("```")
                try output.writeLine(rawText)
                try output.writeLine("```")
                try output.writeBlankLine()
            }
            return
        }

        // Blockquote 偵測（tier_min = 1）
        if let styleName = paragraph.properties.style,
           isBlockquoteStyle(styleName, styles: context.styles) {
            let text = formatParagraphContent(paragraph, context: &context)
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                try output.writeLine("> \(text.replacingOccurrences(of: "\n", with: "\n> "))")
                try output.writeBlankLine()
            }
            return
        }

        let text = formatParagraphContent(paragraph, context: &context)

        // 空段落 → 跳過
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            return
        }

        // Heading 偵測（style-based 優先）
        if let styleName = paragraph.properties.style,
           let headingLevel = detectHeadingLevel(styleName: styleName, styles: context.styles) {
            try writeHeading(text, level: headingLevel, output: &output)
            return
        }
        // Heading heuristic fallback（Practical Mode）
        else if let headingLevel = context.headingHeuristic?.inferLevel(for: paragraph) {
            try writeHeading(text, level: headingLevel, output: &output)
            return
        }

        // List 偵測
        if let numInfo = paragraph.properties.numbering {
            let isBullet = isListBullet(
                numId: numInfo.numId,
                level: numInfo.level,
                numbering: context.numbering
            )
            let prefix = isBullet ? "- " : "1. "
            let indent = String(repeating: "  ", count: numInfo.level)
            // 換行後縮到項目文字的位置，才會留在同一項
            let continuation = "\n" + indent + String(repeating: " ", count: prefix.count)
            try output.writeLine("\(indent)\(prefix)\(text.replacingOccurrences(of: "\n", with: continuation))")
            return
        }

        // 一般段落
        try output.writeLine(text)
        try output.writeBlankLine()
    }

    /// ATX 標題只能有一行，標題裡的換行改成空白
    private func writeHeading<W: CommonConverterSwift.StreamingOutput>(
        _ text: String,
        level: Int,
        output: inout W
    ) throws {
        let line = text.replacingOccurrences(of: MarkdownInline.hardBreakBackslash(), with: " ")
        try output.writeLine("\(String(repeating: "#", count: level)) \(line)")
        try output.writeBlankLine()
    }

    // MARK: - Paragraph Content Formatting

    /// 依來源順序格式化段落內容：文字、換行、連結、公式、圖片、註腳標記（tier_min = 1）
    private func formatParagraphContent(
        _ paragraph: AcceptedParagraph,
        context: inout ConversionContext,
        inTableCell: Bool = false
    ) -> String {
        let pieces = paragraph.pieces
        if !inTableCell, let display = displayMath(pieces) { return display }

        var result = ""
        for piece in pieces {
            switch piece {
            case .text(let text, let properties, let isCode):
                result += formatText(text, properties, isCode: isCode, options: context.options, inTableCell: inTableCell)
            case .lineBreak:
                result += inTableCell ? " " : MarkdownInline.hardBreakBackslash()
            case .tab:
                result += " "
            case .drawing(let drawing):
                result += formatDrawing(drawing, context: &context, inTableCell: inTableCell)
            case .hyperlink(let target, let content):
                result += formatHyperlink(target, content, context: &context, inTableCell: inTableCell)
            case .math(let formulas, _):
                let math = inlineMath(formulas, inTableCell: inTableCell)
                // `$a$$b$` 會被讀成獨立公式的開頭
                if result.hasSuffix("$"), math.hasPrefix("$") { result += " " }
                result += math
            case .footnote, .endnote:
                result += noteReference(piece, context: &context)
            }
        }

        // Post-process: merge adjacent runs with same formatting
        // Word splits text into multiple runs even when formatting is identical.
        // This causes "**text1****text2**" instead of "**text1text2**".
        result = mergeAdjacentFormatting(result)

        return result
    }

    /// 註腳標記；註記到 context，稍後輸出 definition。endnote 合併為 footnote 語法
    private func noteReference(_ piece: InlinePiece, context: inout ConversionContext) -> String {
        switch piece {
        case .footnote(let id):
            context.registerFootnote(id: id)
            return MarkdownInline.footnoteRef("\(id)")
        case .endnote(let id):
            let mappedId = "en\(id)"
            context.registerEndnote(id: id, mappedId: mappedId)
            return MarkdownInline.footnoteRef(mappedId)
        default:
            return ""
        }
    }

    // MARK: - Math

    /// 行內公式：`$…$`；轉不出來的留下看得見的標記，不無聲消失（#3）
    private func inlineMath(_ formulas: [OMMLToLaTeX.Formula], inTableCell: Bool = false) -> String {
        formulas.compactMap { formula -> String? in
            switch formula {
            case .latex(let latex):
                return latex.isEmpty ? nil : "$\(inTableCell ? escapePipes(latex) : latex)$"
            case .unsupported(let text):
                let marker = "【公式無法轉成 LaTeX：\(text)】"
                return inTableCell ? MarkdownEscaping.escape(marker, context: .tableCell) : marker
            }
        }.joined(separator: " ")
    }

    /// 段落裡只有一個 `m:oMathPara` 時輸出成獨立公式 `$$…$$`，其他情形回傳 nil
    private func displayMath(_ pieces: [InlinePiece]) -> String? {
        let content = pieces.filter { piece in
            switch piece {
            case .text(let text, _, _): return !text.allSatisfy(\.isWhitespace)
            case .lineBreak, .tab: return false
            default: return true
            }
        }
        guard content.count == 1, case .math(let formulas, isDisplay: true) = content[0] else { return nil }

        var latex: [String] = []
        for formula in formulas {
            guard case .latex(let text) = formula else { return nil }
            if !text.isEmpty { latex.append(text) }
        }
        switch latex.count {
        case 0: return nil
        case 1: return "$$\(latex[0])$$"
        default: return "$$\\begin{gathered} \(latex.joined(separator: " \\\\ ")) \\end{gathered}$$"
        }
    }

    /// 表格儲存格裡的 `|` 要跳脫，否則會切成兩格；GFM 讀儲存格時會先還原它
    private func escapePipes(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|")
    }

    // MARK: - Adjacent Formatting Merge

    /// 合併相鄰的同類格式標記
    ///
    /// Word 內部常把同格式文字拆成多個 runs（因 revision tracking、語言標記等），
    /// 導致輸出如 `**JSPS ****International ****Fellowships**`。
    /// 此函數將相鄰的 bold/italic/strikethrough 結束+開始標記合併。
    private func mergeAdjacentFormatting(_ text: String) -> String {
        var result = text
        // Bold-italic close+open: ***text1******text2*** → ***text1text2***
        result = result.replacingOccurrences(of: "******", with: "")
        // Bold close+open: **text1****text2** → **text1text2**
        result = result.replacingOccurrences(of: "****", with: "")
        // Italic close+open: *text1**text2* → *text1text2*
        // Note: only merge single-asterisk pairs, not bold markers
        // This is handled by processing longer patterns first (above)
        // Strikethrough close+open: ~~text1~~~~text2~~ → ~~text1text2~~
        result = result.replacingOccurrences(of: "~~~~", with: "")
        return result
    }

    // MARK: - Run Formatting

    /// 格式化一段文字
    private func formatText(
        _ text: String,
        _ props: RunProperties,
        isCode: Bool,
        options: ConversionOptions,
        inTableCell: Bool
    ) -> String {
        // Inline code（tier_min = 1）
        if isCode { return MarkdownInline.code(inTableCell ? escapePipes(text) : text) }

        var text = text
        // 只跳脫文字本身；整格一起跳脫會把下面加上的標記也變成文字（#4）
        if inTableCell { text = MarkdownEscaping.escape(text, context: .tableCell) }

        // Layer A: bold / italic / strikethrough（tier_min = 1）
        if props.bold && props.italic {
            text = MarkdownInline.boldItalic(text)
        } else if props.bold {
            text = MarkdownInline.bold(text)
        } else if props.italic {
            text = MarkdownInline.italic(text)
        }

        if props.strikethrough {
            text = MarkdownInline.strikethrough(text)
        }

        // Layer B: HTML extensions（tier_min = 1 when enabled, otherwise 3）
        if options.useHTMLExtensions {
            if props.underline != nil {
                text = MarkdownInline.rawHTML("<u>\(text)</u>")
            }
            if props.verticalAlign == .superscript {
                text = MarkdownInline.rawHTML("<sup>\(text)</sup>")
            }
            if props.verticalAlign == .subscript {
                text = MarkdownInline.rawHTML("<sub>\(text)</sub>")
            }
            if props.highlight != nil {
                text = MarkdownInline.rawHTML("<mark>\(text)</mark>")
            }
        }

        return text
    }

    // MARK: - Hyperlink Formatting

    /// 格式化超連結（tier_min = 1）
    private func formatHyperlink(
        _ link: InlinePiece.HyperlinkTarget,
        _ content: [InlinePiece],
        context: inout ConversionContext,
        inTableCell: Bool
    ) -> String {
        let url: String?
        if let ownURL = link.url, !ownURL.isEmpty {
            url = ownURL
        } else if let id = link.relationshipId {
            // 外部連結：透過 relationshipId 查 hyperlinkReferences
            url = context.document.hyperlinkReferences.first { $0.relationshipId == id }?.url
        } else {
            // 內部連結（書籤）
            url = link.anchor.map { "#\($0)" }
        }

        // 公式和圖片不能跳脫，所以逐段組出連結文字，不用 `MarkdownInline.link`
        var label = ""
        for piece in content {
            switch piece {
            case .text(let text, _, _):
                if inTableCell {
                    label += MarkdownEscaping.escape(text, context: .tableCell)
                } else {
                    label += url == nil ? text : MarkdownEscaping.escape(text, context: .paragraph)
                }
            case .lineBreak:
                label += inTableCell ? " " : MarkdownInline.hardBreakBackslash()
            case .tab:
                label += " "
            case .drawing(let drawing):
                label += formatDrawing(drawing, context: &context, inTableCell: inTableCell)
            case .math(let formulas, _):
                label += inlineMath(formulas, inTableCell: inTableCell)
            case .footnote, .endnote:
                label += noteReference(piece, context: &context)
            case .hyperlink:
                break  // 連結裡的片段不再分出連結
            }
        }
        guard let url else { return label }
        let target = MarkdownEscaping.escape(url, context: .url)
        return "[\(label)](\(inTableCell ? escapePipes(target) : target))"
    }

    // MARK: - Image / Drawing Formatting

    /// 格式化圖片（reference tier_min = 1, file tier_min = 2）
    private func formatDrawing(
        _ drawing: Drawing,
        context: inout ConversionContext,
        inTableCell: Bool
    ) -> String {
        let image = formatDrawing(drawing, context: &context)
        return inTableCell ? escapePipes(image) : image
    }

    private func formatDrawing(
        _ drawing: Drawing,
        context: inout ConversionContext
    ) -> String {
        let alt = drawing.description.isEmpty ? drawing.name : drawing.description

        // 查找對應的 ImageReference
        let imageRef = context.document.images.first { $0.id == drawing.imageId }

        // Tier 2+: 提取圖片檔案
        let preserveOriginal = context.options.preserveOriginalFormat
        if context.options.fidelity >= .markdownWithFigures,
           let imageRef = imageRef,
           context.figureExtractor != nil {
            if let relativePath = try? context.figureExtractor?.extract(
                imageRef,
                preserveOriginalFormat: preserveOriginal
            ) {
                // Tier 3: 收集 figure metadata
                if context.options.fidelity == .marker {
                    context.metadataCollector?.collectFigure(drawing, imageRef: imageRef, path: relativePath)
                }
                return MarkdownInline.image(alt, url: relativePath)
            }
        }

        // Tier 1: 僅放 reference（使用 imageId 作為 placeholder）
        let fileName = imageRef?.fileName ?? drawing.imageId
        return MarkdownInline.image(alt, url: fileName)
    }

    // MARK: - Footnote Definitions

    /// 在文件末尾輸出所有 footnote / endnote definitions
    private func emitFootnoteDefinitions<W: CommonConverterSwift.StreamingOutput>(
        context: ConversionContext,
        output: inout W
    ) throws {
        let hasFootnotes = !context.referencedFootnoteIds.isEmpty
        let hasEndnotes = !context.referencedEndnoteIds.isEmpty

        guard hasFootnotes || hasEndnotes else { return }

        try output.writeBlankLine()

        // Footnotes
        for id in context.referencedFootnoteIds.sorted() {
            if let footnote = context.document.footnotes.footnotes.first(where: { $0.id == id }) {
                try output.writeLine("[^\(id)]: \(noteText(footnote.paragraphs, fallback: footnote.text))")
            }
        }

        // Endnotes（使用 mapped ID）
        for (id, mappedId) in context.endnoteIdMapping.sorted(by: { $0.key < $1.key }) {
            if let endnote = context.document.endnotes.endnotes.first(where: { $0.id == id }) {
                try output.writeLine("[^\(mappedId)]: \(noteText(endnote.paragraphs, fallback: endnote.text))")
            }
        }
    }

    /// 註腳的純文字。`text` 是讀檔時接成的字串，含有已刪除的文字
    private func noteText(_ paragraphs: [Paragraph], fallback: String) -> String {
        guard !paragraphs.isEmpty else { return fallback }
        return AcceptedParagraph.list(paragraphs).map { plainText(of: $0.pieces) }.joined(separator: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Style Detection

    /// 偵測 code style（用於 inline code 和 code block）
    private func isCodeStyle(_ styleName: String, styles: [Style]) -> Bool {
        let lower = styleName.lowercased()
        let codePatterns = ["code", "source", "listing", "verbatim", "preformatted"]
        for pattern in codePatterns {
            if lower.contains(pattern) { return true }
        }
        // 檢查繼承鏈
        if let style = styles.first(where: { $0.id.lowercased() == lower }),
           let basedOn = style.basedOn {
            return isCodeStyle(basedOn, styles: styles)
        }
        return false
    }

    /// 偵測 blockquote style
    private func isBlockquoteStyle(_ styleName: String, styles: [Style]) -> Bool {
        let lower = styleName.lowercased()
        let quotePatterns = ["quote", "block text"]
        for pattern in quotePatterns {
            if lower.contains(pattern) { return true }
        }
        if let style = styles.first(where: { $0.id.lowercased() == lower }),
           let basedOn = style.basedOn {
            return isBlockquoteStyle(basedOn, styles: styles)
        }
        return false
    }

    // MARK: - List Detection

    private func isListBullet(numId: Int, level: Int, numbering: Numbering) -> Bool {
        guard let num = numbering.nums.first(where: { $0.numId == numId }) else {
            return true
        }
        guard let abstractNum = numbering.abstractNums.first(where: { $0.abstractNumId == num.abstractNumId }) else {
            return true
        }
        guard let levelDef = abstractNum.levels.first(where: { $0.ilvl == level }) else {
            return true
        }
        return levelDef.numFmt == .bullet
    }

    // MARK: - Heading Detection

    private func detectHeadingLevel(styleName: String, styles: [Style]) -> Int? {
        let lowerName = styleName.lowercased()

        let headingPatterns: [(String, Int)] = [
            ("heading1", 1), ("heading 1", 1), ("標題 1", 1), ("標題1", 1),
            ("heading2", 2), ("heading 2", 2), ("標題 2", 2), ("標題2", 2),
            ("heading3", 3), ("heading 3", 3), ("標題 3", 3), ("標題3", 3),
            ("heading4", 4), ("heading 4", 4), ("標題 4", 4), ("標題4", 4),
            ("heading5", 5), ("heading 5", 5), ("標題 5", 5), ("標題5", 5),
            ("heading6", 6), ("heading 6", 6), ("標題 6", 6), ("標題6", 6),
            ("title", 1), ("subtitle", 2),
        ]

        for (pattern, level) in headingPatterns {
            if lowerName == pattern {
                return level
            }
        }

        if let style = styles.first(where: { $0.id.lowercased() == lowerName }),
           let basedOn = style.basedOn {
            return detectHeadingLevel(styleName: basedOn, styles: styles)
        }

        return nil
    }

    // MARK: - Table Processing

    private func processTable<W: CommonConverterSwift.StreamingOutput>(
        _ table: Table,
        context: inout ConversionContext,
        output: inout W
    ) throws {
        guard !table.rows.isEmpty else { return }

        let columnCount = table.rows.map { $0.cells.count }.max() ?? 0
        guard columnCount > 0 else { return }

        let normalizedRows = table.rows.map { row -> [String] in
            var cells = row.cells.map { cell -> String in
                let content = AcceptedParagraph.list(cell.paragraphs).map { para in
                    formatParagraphContent(para, context: &context, inTableCell: true)
                }.joined(separator: " ")
                return content.replacingOccurrences(of: "\n", with: " ")
            }
            while cells.count < columnCount {
                cells.append("")
            }
            return cells
        }

        let headerRow = normalizedRows[0]
        try output.writeLine("| " + headerRow.joined(separator: " | ") + " |")

        let separator = Array(repeating: "---", count: columnCount)
        try output.writeLine("|" + separator.joined(separator: "|") + "|")

        for row in normalizedRows.dropFirst() {
            try output.writeLine("| " + row.joined(separator: " | ") + " |")
        }

        try output.writeBlankLine()
    }

    // MARK: - Helpers

    /// 純文字，不含格式（用於 code block 與註腳）
    private func plainText(of pieces: [InlinePiece]) -> String {
        pieces.map { piece -> String in
            switch piece {
            case .text(let text, _, _): return text
            case .lineBreak: return "\n"
            case .tab: return "\t"
            case .hyperlink(_, let content): return plainText(of: content)
            case .math(let formulas, _): return inlineMath(formulas)
            case .drawing, .footnote, .endnote: return ""
            }
        }.joined()
    }

    private func escapeYAML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Conversion Context

/// 轉換上下文：在整個文件轉換過程中共享的狀態
struct ConversionContext {
    let document: WordDocument
    let options: ConversionOptions
    var styles: [Style] { document.styles }
    var numbering: Numbering { document.numbering }

    // Footnote tracking
    var referencedFootnoteIds: Set<Int> = []
    var referencedEndnoteIds: Set<Int> = []
    var endnoteIdMapping: [Int: String] = [:]  // endnoteId → mapped footnote id

    // Tier 2+
    var figureExtractor: FigureExtractor?

    // Practical Mode
    var headingHeuristic: HeadingHeuristic?

    // Tier 3
    var metadataCollector: MetadataCollector?

    init(document: WordDocument, options: ConversionOptions) {
        self.document = document
        self.options = options
    }

    mutating func registerFootnote(id: Int) {
        referencedFootnoteIds.insert(id)
    }

    mutating func registerEndnote(id: Int, mappedId: String) {
        referencedEndnoteIds.insert(id)
        endnoteIdMapping[id] = mappedId
    }
}
