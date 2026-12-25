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

        // Practical Mode: heading heuristic pre-scan
        if options.headingHeuristic {
            var heuristic = HeadingHeuristic()
            heuristic.analyze(children: document.body.children, styles: document.styles)
            context.headingHeuristic = heuristic
        }

        if options.includeFrontmatter {
            try writeFrontmatter(document: document, output: &output)
        }

        for (index, child) in document.body.children.enumerated() {
            try processBodyChild(child, context: &context, output: &output)

            // Tier 3: 收集元素級 metadata
            if options.fidelity == .marker {
                context.metadataCollector?.collectElement(child, index: index)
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
    private func processBodyChild<W: CommonConverterSwift.StreamingOutput>(
        _ child: BodyChild,
        context: inout ConversionContext,
        output: inout W
    ) throws {
        switch child {
        case .paragraph(let paragraph):
            try processParagraph(paragraph, context: &context, output: &output)
        case .table(let table):
            try processTable(table, context: &context, output: &output)
        case .contentControl(_, children: let children):
            for c in children {
                try processBodyChild(c, context: &context, output: &output)
            }
        case .bookmarkMarker, .rawBlockElement:
            // Body-level markers (ooxml-swift v0.19.6+ for #58) emit no
            // Markdown — they carry structural anchors only.
            break
        }
    }

    // MARK: - Paragraph Processing

    private func processParagraph<W: CommonConverterSwift.StreamingOutput>(
        _ paragraph: Paragraph,
        context: inout ConversionContext,
        output: inout W
    ) throws {
        // Horizontal rule: page break → ---（tier_min = 1）
        if paragraph.hasPageBreak || paragraph.properties.pageBreakBefore {
            try output.writeLine("---")
            try output.writeBlankLine()
            // 如果段落只有 page break 沒有文字，到此結束
            if paragraph.inlinePieces.isEmpty {
                return
            }
        }

        // Code block 偵測（tier_min = 1）
        if let styleName = paragraph.properties.style,
           isCodeStyle(styleName, styles: context.styles) {
            let rawText = collectPlainText(paragraph)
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
                try output.writeLine("> \(text)")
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
            let prefix = String(repeating: "#", count: headingLevel)
            try output.writeLine("\(prefix) \(text)")
            try output.writeBlankLine()
            return
        }
        // Heading heuristic fallback（Practical Mode）
        else if let headingLevel = context.headingHeuristic?.inferLevel(for: paragraph) {
            let prefix = String(repeating: "#", count: headingLevel)
            try output.writeLine("\(prefix) \(text)")
            try output.writeBlankLine()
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
            try output.writeLine("\(indent)\(prefix)\(text)")
            return
        }

        // 一般段落
        try output.writeLine(text)
        try output.writeBlankLine()
    }

    // MARK: - Paragraph Content Formatting

    /// 格式化段落完整內容：runs + hyperlinks + 公式 + footnote refs + images
    ///
    /// 資訊下沉原則：hyperlinks、footnotes、inline images 都在 Tier 1 表達。
    private func formatParagraphContent(
        _ paragraph: Paragraph,
        context: inout ConversionContext,
        inTableCell: Bool = false
    ) -> String {
        let pieces = paragraph.inlinePieces
        if !inTableCell, let display = displayMath(pieces, of: paragraph) { return display }

        // 1. runs（含 inline images、code spans、Layer B）、hyperlinks 與公式（tier_min = 1）
        var result = ""
        for piece in pieces {
            switch piece {
            case .run(let run):
                result += formatRun(run, context: &context, inTableCell: inTableCell)
            case .hyperlink(let hyperlink):
                result += formatHyperlink(hyperlink, context: context, inTableCell: inTableCell)
            case .math(let formulas, _):
                let math = inlineMath(formulas, inTableCell: inTableCell)
                // `$a$$b$` 會被讀成獨立公式的開頭
                if result.hasSuffix("$"), math.hasPrefix("$") { result += " " }
                result += math
            }
        }

        // 2. 插入 footnote references（tier_min = 1）
        for footnoteId in paragraph.footnoteIds {
            result += MarkdownInline.footnoteRef("\(footnoteId)")
            // 註冊到 context，稍後輸出 definition
            context.registerFootnote(id: footnoteId)
        }

        // 3. 插入 endnote references（合併為 footnote 語法，tier_min = 1）
        for endnoteId in paragraph.endnoteIds {
            let mappedId = "en\(endnoteId)"
            result += MarkdownInline.footnoteRef(mappedId)
            context.registerEndnote(id: endnoteId, mappedId: mappedId)
        }

        // Post-process: merge adjacent runs with same formatting
        // Word splits text into multiple runs even when formatting is identical.
        // This causes "**text1****text2**" instead of "**text1text2**".
        result = mergeAdjacentFormatting(result)

        return result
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
    private func displayMath(_ pieces: [InlinePiece], of paragraph: Paragraph) -> String? {
        guard paragraph.footnoteIds.isEmpty, paragraph.endnoteIds.isEmpty else { return nil }
        let content = pieces.filter { piece in
            guard case .run(let run) = piece else { return true }
            return run.drawing != nil || !run.text.allSatisfy(\.isWhitespace)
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

    /// 格式化單一 Run
    private func formatRun(
        _ run: Run,
        context: inout ConversionContext,
        inTableCell: Bool
    ) -> String {
        // Image（tier_min for reference = 1, tier_min for file = 2）
        if let drawing = run.drawing {
            let image = formatDrawing(drawing, context: &context)
            return inTableCell ? escapePipes(image) : image
        }

        var text = run.text

        // 跳過空文字
        if text.isEmpty { return "" }

        let props = run.properties
        let options = context.options

        // Inline code 偵測（tier_min = 1）：semantic type 為 codeBlock
        if let semantic = run.semantic, semantic.type == .codeBlock {
            return MarkdownInline.code(inTableCell ? escapePipes(text) : text)
        }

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
        _ hyperlink: Hyperlink,
        context: ConversionContext,
        inTableCell: Bool
    ) -> String {
        let url: String?
        switch hyperlink.type {
        case .external:
            // 外部連結：先用連結自己的 URL，再透過 relationshipId 查 hyperlinkReferences
            if let ownURL = hyperlink.url, !ownURL.isEmpty {
                url = ownURL
            } else {
                url = context.document.hyperlinkReferences
                    .first { $0.relationshipId == hyperlink.relationshipId }?.url
            }
        case .internal:
            // 內部連結（書籤）
            url = hyperlink.anchor.map { "#\($0)" }
        }

        // 公式不能跳脫，所以逐段組出連結文字，不用 `MarkdownInline.link`
        let label = hyperlink.inlinePieces.map { piece -> String in
            switch piece {
            case .run(let run):
                if inTableCell { return MarkdownEscaping.escape(run.text, context: .tableCell) }
                return url == nil ? run.text : MarkdownEscaping.escape(run.text, context: .paragraph)
            case .hyperlink:
                return ""
            case .math(let formulas, _):
                return inlineMath(formulas, inTableCell: inTableCell)
            }
        }.joined()
        guard let url else { return label }
        let target = MarkdownEscaping.escape(url, context: .url)
        return "[\(label)](\(inTableCell ? escapePipes(target) : target))"
    }

    // MARK: - Image / Drawing Formatting

    /// 格式化圖片（reference tier_min = 1, file tier_min = 2）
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
                try output.writeLine("[^\(id)]: \(footnote.text)")
            }
        }

        // Endnotes（使用 mapped ID）
        for (id, mappedId) in context.endnoteIdMapping.sorted(by: { $0.key < $1.key }) {
            if let endnote = context.document.endnotes.endnotes.first(where: { $0.id == id }) {
                try output.writeLine("[^\(mappedId)]: \(endnote.text)")
            }
        }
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
                let content = cell.paragraphs.map { para in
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

    /// 收集段落純文字（不含格式，用於 code block）
    private func collectPlainText(_ paragraph: Paragraph) -> String {
        plainText(of: paragraph.inlinePieces)
    }

    private func plainText(of pieces: [InlinePiece]) -> String {
        pieces.map { piece -> String in
            switch piece {
            case .run(let run): return run.text
            case .hyperlink(let hyperlink): return plainText(of: hyperlink.inlinePieces)
            case .math(let formulas, _): return inlineMath(formulas)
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
