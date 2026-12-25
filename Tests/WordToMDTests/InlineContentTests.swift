import XCTest
import OOXMLSwift
@testable import WordToMD

/// 段落裡連結、公式、欄位、內容控制項的順序與輸出（#2–#5）
final class InlineContentTests: XCTestCase {

    // MARK: - Helpers

    private func convert(_ paragraph: Paragraph) throws -> String {
        var document = WordDocument()
        document.appendParagraph(paragraph)
        return try convert(document)
    }

    private func convert(_ document: WordDocument) throws -> String {
        try WordConverter().convertToString(document: document)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 只有一格的表格裡，那一格的輸出
    private func convertCell(_ paragraph: Paragraph) throws -> String {
        var document = WordDocument()
        document.body.children.append(.table(Table(rows: [TableRow(cells: [TableCell(paragraphs: [paragraph])])])))
        let firstLine = try convert(document).components(separatedBy: "\n")[0]
        return firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "| "))
    }

    private func run(_ text: String, at position: Int, _ properties: RunProperties = RunProperties()) -> Run {
        var run = Run(text: text, properties: properties)
        run.position = position
        return run
    }

    private func link(_ text: String, at position: Int) -> Hyperlink {
        Hyperlink(id: "h\(position)", runs: [Run(text: text)], relationshipId: "rId\(position)",
                  url: "https://example.com/\(position)", position: position)
    }

    private func math(_ content: String, at position: Int) -> UnrecognizedChild {
        UnrecognizedChild(name: "oMath", rawXML: "<m:oMath>\(content)</m:oMath>", position: position)
    }

    private func r(_ text: String) -> String { "<m:r><m:t>\(text)</m:t></m:r>" }

    private func latex(_ content: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let pieces = InlineXML.pieces(in: "<m:oMath>\(content)</m:oMath>")
        guard pieces.count == 1, case .math(let formulas, isDisplay: false) = pieces[0],
              formulas.count == 1, case .latex(let latex) = formulas[0] else {
            XCTFail("不是一個轉得出來的公式：\(pieces)", file: file, line: line)
            return ""
        }
        return latex
    }

    // MARK: - 順序（#2）

    func testHyperlinksStayWhereTheyAre() throws {
        var paragraph = Paragraph()
        paragraph.runs = [run("before ", at: 1), run(" middle ", at: 3), run(" after", at: 5)]
        paragraph.hyperlinks = [link("one", at: 2), link("two", at: 4)]
        XCTAssertEqual(try convert(paragraph),
                       "before [one](https://example.com/2) middle [two](https://example.com/4) after")
    }

    func testUnnumberedContentComesLastRunsBeforeHyperlinks() throws {
        var paragraph = Paragraph()
        paragraph.runs = [Run(text: "added "), run("read ", at: 1)]
        paragraph.hyperlinks = [Hyperlink(id: "h", text: "link", anchor: "there")]
        XCTAssertEqual(try convert(paragraph), "read added [link](#there)")
    }

    func testCodeBlockKeepsTheOrder() throws {
        var paragraph = Paragraph()
        paragraph.properties.style = "Code"
        paragraph.runs = [run("open ", at: 1), run(" now", at: 3)]
        paragraph.hyperlinks = [link("url", at: 2)]
        XCTAssertEqual(try convert(paragraph), "```\nopen url now\n```")
    }

    func testOrderSurvivesAWordFile() throws {
        var paragraph = Paragraph()
        paragraph.runs = [run("see ", at: 1), run(" and ", at: 3), run(".", at: 5)]
        paragraph.hyperlinks = [Hyperlink(id: "h", runs: [Run(text: "there")], anchor: "there", position: 2)]
        paragraph.unrecognizedChildren = [math(r("x"), at: 4)]
        var document = WordDocument()
        document.appendParagraph(paragraph)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).docx")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocxWriter.writeData(document).write(to: url)
        XCTAssertEqual(try convert(DocxReader.read(from: url)), "see [there](#there) and $x$.")
    }

    // MARK: - 公式在段落裡（#3）

    func testInlineFormula() throws {
        var paragraph = Paragraph()
        paragraph.runs = [run("Let ", at: 1), run(" be.", at: 3)]
        paragraph.unrecognizedChildren = [math(r("x"), at: 2)]
        XCTAssertEqual(try convert(paragraph), "Let $x$ be.")
    }

    func testFormulaInsideARun() throws {
        var formula = Run(text: "")
        formula.rawXML = "<m:oMath>\(r("x"))</m:oMath>"
        XCTAssertEqual(try convert(Paragraph(runs: [Run(text: "Let "), formula, Run(text: " be.")])), "Let $x$ be.")
    }

    func testDisplayFormula() throws {
        var paragraph = Paragraph()
        let one = "<m:oMath>\(r("x"))</m:oMath>"
        paragraph.unrecognizedChildren = [UnrecognizedChild(name: "oMathPara", rawXML: "<m:oMathPara>\(one)</m:oMathPara>", position: 1)]
        XCTAssertEqual(try convert(paragraph), "$$x$$")
        XCTAssertEqual(try convertCell(paragraph), "$x$")

        paragraph.unrecognizedChildren = [UnrecognizedChild(name: "oMathPara", rawXML: "<m:oMathPara>\(one)\(one)</m:oMathPara>", position: 1)]
        XCTAssertEqual(try convert(paragraph), "$$\\begin{gathered} x \\\\ x \\end{gathered}$$")

        paragraph.runs = [run("so ", at: 0)]
        XCTAssertEqual(try convert(paragraph), "$x$ $x$so")
    }

    func testAdjacentFormulasDoNotOpenADisplayFormula() throws {
        var paragraph = Paragraph()
        paragraph.unrecognizedChildren = [math(r("x"), at: 1), math(r("y"), at: 2)]
        XCTAssertEqual(try convert(paragraph), "$x$ $y$")
    }

    func testFormulaInAHyperlink() throws {
        var paragraph = Paragraph()
        var hyperlink = link("the ", at: 1)
        hyperlink.children = [.run(Run(text: "the ")), .rawXML("<m:oMath><m:sSub><m:e>\(r("a"))</m:e><m:sub>\(r("i"))</m:sub></m:sSub></m:oMath>")]
        paragraph.hyperlinks = [hyperlink]
        XCTAssertEqual(try convert(paragraph), "[the $a_{i}$](https://example.com/1)")
    }

    func testFormulaThatCannotBeConvertedLeavesAMarker() throws {
        var paragraph = Paragraph()
        paragraph.runs = [run("Let ", at: 1)]
        paragraph.unrecognizedChildren = [math("\(r("x"))<m:unknown>\(r("y"))</m:unknown>", at: 2)]
        XCTAssertEqual(try convert(paragraph), "Let 【公式無法轉成 LaTeX：xy】")
    }

    // MARK: - 表格儲存格（#4）

    func testCellKeepsMarkdownAndEscapesText() throws {
        XCTAssertEqual(try convertCell(Paragraph(runs: [Run(text: "strong", properties: RunProperties(bold: true))])), "**strong**")
        XCTAssertEqual(try convertCell(Paragraph(text: "a|b *c*")), "a\\|b \\*c\\*")

        var paragraph = Paragraph()
        paragraph.hyperlinks = [Hyperlink(id: "h", runs: [Run(text: "p|q")], relationshipId: "rId1", url: "https://example.com/?a|b")]
        XCTAssertEqual(try convertCell(paragraph), "[p\\|q](https://example.com/?a\\|b)")
    }

    func testCellFormulaKeepsItsLaTeX() throws {
        var paragraph = Paragraph()
        let content = "<m:sSub><m:e>\(r("|α|"))</m:e><m:sub>\(r("i"))</m:sub></m:sSub>"
        paragraph.unrecognizedChildren = [math(content, at: 1)]
        XCTAssertEqual(try convertCell(paragraph), "${\\|\\alpha\\|}_{i}$")
    }

    // MARK: - 其他行內內容（#5）

    func testFieldsAndContentControlsAreKept() throws {
        var paragraph = Paragraph()
        paragraph.runs = [run("Figure ", at: 1), run(": ", at: 3), run(".", at: 5)]
        paragraph.fieldSimples = [FieldSimple(instr: " SEQ Figure ", runs: [Run(text: "1")], position: 2)]
        var control = ContentControl.richText(
            tag: "t", alias: "a",
            content: "<w:r><w:rPr><w:b/><w:i w:val=\"0\"/></w:rPr><w:t>bold</w:t></w:r><w:r><w:t> plain</w:t></w:r>")
        control.position = 4
        paragraph.contentControls = [control]
        XCTAssertEqual(try convert(paragraph), "Figure 1: **bold** plain.")
    }

    func testTrackedChangesShowTheCurrentText() throws {
        var paragraph = Paragraph()
        var movedAway = run("gone ", at: 3)
        movedAway.revisionId = 7
        paragraph.runs = [run("now ", at: 1), movedAway]
        paragraph.revisions = [Revision(id: 7, type: .moveFrom, author: "a")]
        paragraph.unrecognizedChildren = [
            UnrecognizedChild(name: "ins", rawXML: "<w:ins w:id=\"1\"><w:r><w:t>new </w:t></w:r><m:oMath>\(r("x"))</m:oMath></w:ins>", position: 2),
            UnrecognizedChild(name: "del", rawXML: "<w:del w:id=\"2\"><w:r><w:delText>old</w:delText></w:r><m:oMath>\(r("y"))</m:oMath></w:del>", position: 4),
        ]
        XCTAssertEqual(try convert(paragraph), "now new $x$")
    }

    func testWrappedTextIsKept() throws {
        var paragraph = Paragraph()
        paragraph.smartTags = [SmartTagBlock(rawXML: "<w:smartTag w:element=\"place\"><w:r><w:t>Taipei</w:t></w:r></w:smartTag>", position: 1)]
        XCTAssertEqual(try convert(paragraph), "Taipei")
    }

    // MARK: - LaTeX（#3）

    func testStructures() throws {
        let x = "<m:e>\(r("x"))</m:e>", i = "<m:sub>\(r("i"))</m:sub>", two = "<m:sup>\(r("2"))</m:sup>"
        let ab = "<m:num>\(r("a"))</m:num><m:den>\(r("b"))</m:den>"
        let cases: [(String, String)] = [
            ("<m:f>\(ab)</m:f>", "\\frac{a}{b}"),
            ("<m:f><m:fPr><m:type m:val=\"lin\"/></m:fPr>\(ab)</m:f>", "{a}/{b}"),
            ("<m:sSubSup>\(x)\(i)\(two)</m:sSubSup>", "x_{i}^{2}"),
            ("<m:sSup><m:e>\(r("xy"))</m:e>\(two)</m:sSup>", "{xy}^{2}"),
            ("<m:sSup>\(x)<m:sup>\(r("′"))</m:sup></m:sSup>", "x^{\\prime}"),
            ("<m:sPre>\(i)\(two)\(x)</m:sPre>", "{}_{i}^{2}x"),
            ("<m:rad><m:radPr><m:degHide m:val=\"1\"/></m:radPr><m:deg/>\(x)</m:rad>", "\\sqrt{x}"),
            ("<m:rad><m:deg>\(r("3"))</m:deg>\(x)</m:rad>", "\\sqrt[3]{x}"),
            ("<m:nary><m:naryPr><m:chr m:val=\"∑\"/></m:naryPr>\(i)\(two)\(x)</m:nary>", "\\sum_{i}^{2}x"),
            ("<m:nary><m:naryPr><m:supHide m:val=\"1\"/></m:naryPr>\(i)<m:sup/>\(x)</m:nary>", "\\int_{i}x"),
            ("<m:acc>\(x)</m:acc>", "\\hat{x}"),
            ("<m:acc><m:accPr><m:chr m:val=\"\u{0304}\"/></m:accPr><m:e>\(r("xy"))</m:e></m:acc>", "\\overline{xy}"),
            ("<m:bar><m:barPr><m:pos m:val=\"top\"/></m:barPr>\(x)</m:bar>", "\\overline{x}"),
            ("<m:groupChr>\(x)</m:groupChr>", "\\underbrace{x}"),
            ("<m:borderBox>\(x)</m:borderBox>", "\\boxed{x}"),
            ("<m:m><m:mr>\(x)\(x)</m:mr><m:mr>\(x)\(x)</m:mr></m:m>", "\\begin{matrix} x & x \\\\ x & x \\end{matrix}"),
            ("<m:eqArr><m:e>\(r("x&amp;=1"))</m:e><m:e>\(r("y&amp;=2"))</m:e></m:eqArr>",
             "\\begin{aligned} x&=1 \\\\ y&=2 \\end{aligned}"),
        ]
        for (xml, expected) in cases {
            XCTAssertEqual(try latex(xml), expected)
        }
    }

    func testDelimiters() throws {
        let x = "<m:e>\(r("x"))</m:e>"
        let half = "<m:f><m:num>\(r("1"))</m:num><m:den>\(r("2"))</m:den></m:f>"
        let choose = "<m:f><m:fPr><m:type m:val=\"noBar\"/></m:fPr><m:num>\(r("n"))</m:num><m:den>\(r("k"))</m:den></m:f>"
        XCTAssertEqual(try latex("<m:d>\(x)</m:d>"), "(x)")
        XCTAssertEqual(try latex("<m:d><m:e>\(half)</m:e></m:d>"), "\\left(\\frac{1}{2}\\right)")
        XCTAssertEqual(try latex("<m:d>\(x)\(x)</m:d>"), "(x\\mid x)")
        XCTAssertEqual(try latex("<m:d><m:e>\(choose)</m:e></m:d>"), "\\binom{n}{k}")
        XCTAssertEqual(try latex("<m:d><m:dPr><m:begChr m:val=\"{\"/><m:endChr m:val=\"\"/></m:dPr><m:e><m:eqArr>\(x)</m:eqArr></m:e></m:d>"),
                       "\\left\\{\\begin{aligned} x \\end{aligned}\\right.")
        XCTAssertEqual(try latex("<m:d><m:dPr><m:begChr m:val=\"⟨\"/><m:endChr m:val=\"⟩\"/></m:dPr>\(x)</m:d>"), "\\langle x\\rangle")
    }

    func testFunctionsAndLimits() throws {
        let x = "<m:e>\(r("x"))</m:e>"
        XCTAssertEqual(try latex("<m:func><m:fName>\(r("sin"))</m:fName>\(x)</m:func>"), "\\sin x")
        XCTAssertEqual(try latex("<m:func><m:fName>\(r("Var"))</m:fName>\(x)</m:func>"), "\\operatorname{Var}x")
        let limit = "<m:limLow><m:e>\(r("lim"))</m:e><m:lim>\(r("n→∞"))</m:lim></m:limLow>"
        XCTAssertEqual(try latex("<m:func><m:fName>\(limit)</m:fName>\(x)</m:func>"), "\\lim_{n\\rightarrow\\infty}x")
        XCTAssertEqual(try latex("<m:limUpp>\(x)<m:lim>\(r("d"))</m:lim></m:limUpp>"), "\\overset{d}{x}")
    }

    func testRuns() throws {
        XCTAssertEqual(try latex(r("αx")), "\\alpha x")
        XCTAssertEqual(try latex(r("α") + r("x")), "\\alpha x")
        XCTAssertEqual(try latex(r("50%")), "50\\%")
        XCTAssertEqual(try latex(r("a&lt;b")), "a < b")
        XCTAssertEqual(try latex(r("f′")), "f'")
        XCTAssertEqual(try latex("<m:r><m:rPr><m:nor/></m:rPr><m:t xml:space=\"preserve\">if x_1</m:t></m:r>"), "\\text{if x\\_1}")
        XCTAssertEqual(try latex("<m:r><m:rPr><m:sty m:val=\"b\"/></m:rPr><m:t>X</m:t></m:r>"), "\\mathbf{X}")
        XCTAssertEqual(try latex("<m:r><m:rPr><m:scr m:val=\"double-struck\"/></m:rPr><m:t>E</m:t></m:r>"), "\\mathbb{E}")
        let roman = "<m:r><m:rPr><m:sty m:val=\"p\"/></m:rPr><m:t>MSE of model</m:t></m:r>"
        XCTAssertEqual(try latex(roman), "\\mathrm{MSE\\ of\\ model}", "math mode ignores plain spaces")
        XCTAssertEqual(try latex(r("a****b")), "a\\ast\\ast\\ast\\ast b", "not Markdown bold markers")
        XCTAssertEqual(try latex("<m:sSup><m:e>\(r("x"))</m:e><m:sup>\(r("2"))</m:sup></m:sSup>" + r("°")),
                       "x^{2}{}^{\\circ}", "two superscripts in a row are an error in TeX")
        XCTAssertEqual(try latex(r("90°")), "90^{\\circ}")
        XCTAssertEqual(try latex(r("𝑥")), "x")
        XCTAssertEqual(try latex("<w:del>\(r("a"))</w:del><w:ins>\(r("b"))</w:ins>"), "b")
    }
}
