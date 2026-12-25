import Foundation

/// Converts a Word formula (`m:oMath`) to LaTeX.
///
/// A formula with an element this type does not know is not converted at all:
/// a partly converted formula would read as a different one. Its visible text
/// is kept so that the caller can say what is missing.
enum OMMLToLaTeX {
    enum Formula: Equatable {
        case latex(String)
        case unsupported(text: String)
    }

    /// `m:oMath` holds one formula, `m:oMathPara` one or more.
    static func formulas(in xml: String) -> [Formula] {
        guard let root = InlineXML.parse(xml).flatMap({ InlineXML.childElements(of: $0).first }) else {
            let text = xml.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return [.unsupported(text: text)]
        }
        guard root.localName == "oMathPara" else { return [formula(from: root)] }
        return InlineXML.childElements(of: root).filter { $0.localName == "oMath" }.map(formula(from:))
    }

    static func formula(from element: XMLElement) -> Formula {
        do {
            let latex = try Renderer().sequence(in: element)
            return .latex(latex.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return .unsupported(text: visibleText(of: element))
        }
    }

    private static func visibleText(of element: XMLElement) -> String {
        if element.localName == "t" { return element.stringValue ?? "" }
        return InlineXML.childElements(of: element).map(visibleText).joined()
    }
}

// MARK: - Rendering

private struct UnsupportedOMML: Error {}

private struct Renderer {
    /// In an equation array `&` marks the alignment, elsewhere it is a character.
    var ampersandAligns = false

    /// Elements that carry no visible content. Deleted text is one of them.
    private static let ignored: Set<String> = [
        "bookmarkStart", "bookmarkEnd", "commentRangeStart", "commentRangeEnd", "commentReference",
        "proofErr", "permStart", "permEnd", "del", "moveFrom", "moveFromRangeStart", "moveFromRangeEnd",
        "moveToRangeStart", "moveToRangeEnd", "lastRenderedPageBreak",
    ]

    func sequence(in element: XMLElement) throws -> String {
        var result = LaTeXBuilder()
        for child in InlineXML.childElements(of: element) {
            result.append(try render(child))
        }
        return result.text
    }

    private func render(_ element: XMLElement) throws -> String {
        let name = element.localName ?? ""
        if name.hasSuffix("Pr") || Self.ignored.contains(name) { return "" }

        switch name {
        case "r":
            return try run(element)
        case "f":
            return try fraction(element)
        case "sSub", "sSup", "sSubSup":
            return try atom(part("e", of: element)) + scripts(of: element)
        case "sPre":
            return try "{}" + scripts(of: element) + atom(part("e", of: element))
        case "rad":
            let degree = try part("deg", of: element)
            let hidden = degree.isEmpty || isOn("degHide", in: element)
            return try command("\\sqrt" + (hidden ? "" : "[\(degree)]"), part("e", of: element))
        case "nary":
            return try nary(element)
        case "d":
            return try delimiter(element)
        case "func":
            return try LaTeXBuilder.join([functionName(element), part("e", of: element)])
        case "limLow", "limUpp":
            return try limit(element)
        case "acc":
            return try accent(element)
        case "bar":
            let isTop = property("pos", of: element) == "top"
            return try command(isTop ? "\\overline" : "\\underline", part("e", of: element))
        case "groupChr":
            return try groupCharacter(element)
        case "m":
            let rows = try children("mr", of: element).map { row in
                try children("e", of: row).map(sequence).joined(separator: " & ")
            }
            return "\\begin{matrix} \(rows.joined(separator: " \\\\ ")) \\end{matrix}"
        case "eqArr":
            var aligned = self
            aligned.ampersandAligns = true
            let rows = try children("e", of: element).map(aligned.sequence)
            return "\\begin{aligned} \(rows.joined(separator: " \\\\ ")) \\end{aligned}"
        case "borderBox":
            return try command("\\boxed", part("e", of: element))
        case "phant":
            let content = try part("e", of: element)
            return property("show", of: element).map(Self.isOff) == true ? command("\\phantom", content) : content
        case "box":
            return try part("e", of: element)
        case "oMath", "ins", "moveTo", "sdt", "sdtContent":
            return try sequence(in: element)
        default:
            throw UnsupportedOMML()
        }
    }

    // MARK: Runs

    private func run(_ element: XMLElement) throws -> String {
        var text = ""
        for child in InlineXML.childElements(of: element) {
            switch child.localName ?? "" {
            case "t": text += child.stringValue ?? ""
            case "br", "tab": text += " "
            case let name where name.hasSuffix("Pr") || Self.ignored.contains(name): break
            default: throw UnsupportedOMML()
            }
        }
        guard !text.isEmpty else { return "" }
        if isOn("nor", in: element) { return "\\text{\(Self.escapeText(text))}" }

        let latex = LaTeXSymbols.latex(for: text, ampersandAligns: ampersandAligns)
        let letters = text.contains { $0.isASCII && $0.isLetter }
        guard letters else { return latex }
        switch property("scr", of: element) {
        case "double-struck": return "\\mathbb{\(latex)}"
        case "script": return "\\mathcal{\(latex)}"
        case "fraktur": return "\\mathfrak{\(latex)}"
        case "sans-serif": return "\\mathsf{\(latex)}"
        case "monospace": return "\\mathtt{\(latex)}"
        default: break
        }
        switch property("sty", of: element) {
        case "p": return LaTeXSymbols.functions.contains(text) ? "\\\(text)" : "\\mathrm{\(wordsInMath(text))}"
        case "b": return "\\mathbf{\(wordsInMath(text))}"
        case "bi": return "\\boldsymbol{\(latex)}"
        default: return latex
        }
    }

    /// Math mode ignores spaces, so `\mathrm{MSE of model}` would read "MSEofmodel".
    private func wordsInMath(_ text: String) -> String {
        text.components(separatedBy: " ")
            .map { LaTeXSymbols.latex(for: $0, ampersandAligns: ampersandAligns) }
            .joined(separator: "\\ ")
    }

    private static func escapeText(_ text: String) -> String {
        text.map { character -> String in
            switch character {
            case "\\": return "\\textbackslash{}"
            case "^": return "\\textasciicircum{}"
            case "~": return "\\textasciitilde{}"
            case "#", "$", "%", "&", "_", "{", "}": return "\\\(character)"
            default: return String(character)
            }
        }.joined()
    }

    // MARK: Structures

    private func scripts(of element: XMLElement) throws -> String {
        var result = ""
        if let sub = children("sub", of: element).first { result += try command("_", sequence(in: sub)) }
        if let sup = children("sup", of: element).first {
            let content = try sequence(in: sup)
            // `'` already is a superscript; inside one it has to be `\prime`.
            let isPrimes = !content.isEmpty && content.allSatisfy { $0 == "'" }
            result += command("^", isPrimes ? String(repeating: "\\prime", count: content.count) : content)
        }
        return result
    }

    private func fraction(_ element: XMLElement) throws -> String {
        let numerator = try part("num", of: element)
        let denominator = try part("den", of: element)
        switch property("type", of: element) {
        case "lin", "skw": return "{\(numerator)}/{\(denominator)}"
        case "noBar": return command("\\genfrac{}{}{0pt}{}", numerator, denominator)
        default: return command("\\frac", numerator, denominator)
        }
    }

    private func nary(_ element: XMLElement) throws -> String {
        let character = property("chr", of: element) ?? "∫"
        var head = LaTeXSymbols.operators[character] ?? LaTeXSymbols.latex(for: character)
        for (script, mark, hide) in [("sub", "_", "subHide"), ("sup", "^", "supHide")] where !isOn(hide, in: element) {
            let content = try part(script, of: element)
            if !content.isEmpty { head += command(mark, content) }
        }
        return try LaTeXBuilder.join([head, part("e", of: element)])
    }

    private func delimiter(_ element: XMLElement) throws -> String {
        let open = property("begChr", of: element) ?? "("
        let close = property("endChr", of: element) ?? ")"
        let separator = property("sepChr", of: element) ?? "|"
        guard let left = LaTeXSymbols.delimiters[open], let right = LaTeXSymbols.delimiters[close] else {
            throw UnsupportedOMML()
        }
        let elements = children("e", of: element)

        if open == "(", close == ")", elements.count == 1,
           let only = singleContentChild(of: elements[0]), only.localName == "f",
           property("type", of: only) == "noBar" {
            return try command("\\binom", part("num", of: only), part("den", of: only))
        }

        let between = separator == "|" ? "\\mid" : LaTeXSymbols.latex(for: separator)
        let contents = try elements.map(sequence)
        let inner = LaTeXBuilder.join(contents.enumerated().flatMap { $0.offset == 0 ? [$0.element] : [between, $0.element] })
        let tall = ["\\frac", "\\genfrac", "\\binom", "\\sum", "\\prod", "\\int", "\\begin", "\\sqrt",
                    "\\under", "\\over", "\\left"].contains { inner.contains($0) }
        return LaTeXBuilder.join(tall
            ? ["\\left" + (left.isEmpty ? "." : left), inner, "\\right" + (right.isEmpty ? "." : right)]
            : [left, inner, right])
    }

    private func functionName(_ element: XMLElement) throws -> String {
        guard let name = children("fName", of: element).first else { return "" }
        if let run = singleContentChild(of: name), run.localName == "r" { return try operatorName(run) ?? self.run(run) }
        return try sequence(in: name)
    }

    /// `\lim` or `\operatorname{argmax}`, or nil when the run is not a word.
    private func operatorName(_ run: XMLElement) -> String? {
        let text = children("t", of: run).compactMap(\.stringValue).joined().trimmingCharacters(in: .whitespaces)
        if LaTeXSymbols.functions.contains(text) { return "\\\(text)" }
        guard text.count > 1, text.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return "\\operatorname{\(text)}"
    }

    private func limit(_ element: XMLElement) throws -> String {
        let isLower = element.localName == "limLow"
        let limit = try part("lim", of: element)
        if let base = children("e", of: element).first,
           let run = singleContentChild(of: base), run.localName == "r",
           let name = operatorName(run) {
            let operatorWithLimits = name.hasPrefix("\\operatorname{")
                ? name.replacingOccurrences(of: "\\operatorname{", with: "\\operatorname*{") : name
            return command(operatorWithLimits + (isLower ? "_" : "^"), limit)
        }
        return try command(isLower ? "\\underset" : "\\overset", limit, part("e", of: element))
    }

    private func accent(_ element: XMLElement) throws -> String {
        let content = try part("e", of: element)
        let character = property("chr", of: element) ?? "\u{0302}"
        guard let (narrow, wide) = LaTeXSymbols.accents[character] else { throw UnsupportedOMML() }
        return command(atom(content) == content ? narrow : wide, content)
    }

    private func groupCharacter(_ element: XMLElement) throws -> String {
        let content = try part("e", of: element)
        let character = property("chr", of: element) ?? "⏟"
        let isTop = property("pos", of: element) == "top"
        switch (character, isTop) {
        case ("⏟", false): return command("\\underbrace", content)
        case ("⏞", true): return command("\\overbrace", content)
        default: return command(isTop ? "\\overset" : "\\underset", LaTeXSymbols.latex(for: character), content)
        }
    }

    // MARK: Helpers

    private func command(_ name: String, _ arguments: String...) -> String {
        name + arguments.map { "{\($0)}" }.joined()
    }

    /// Something a script can follow without braces: one character or one command.
    private func atom(_ latex: String) -> String {
        let isAtom = latex.count == 1
            || latex.range(of: "^\\\\[A-Za-z]+(\\{[^{}]*\\})?$", options: .regularExpression) != nil
        return isAtom ? latex : "{\(latex)}"
    }

    private func children(_ name: String, of element: XMLElement) -> [XMLElement] {
        InlineXML.childElements(of: element).filter { $0.localName == name }
    }

    private func part(_ name: String, of element: XMLElement) throws -> String {
        try children(name, of: element).first.map(sequence) ?? ""
    }

    private func singleContentChild(of element: XMLElement) -> XMLElement? {
        let content = InlineXML.childElements(of: element).filter { child in
            let name = child.localName ?? ""
            return !name.hasSuffix("Pr") && !Self.ignored.contains(name)
        }
        return content.count == 1 ? content[0] : nil
    }

    /// The `m:val` of a property in the element's own `m:…Pr`; nil when absent,
    /// "" when the property has no value.
    private func property(_ name: String, of element: XMLElement) -> String? {
        for properties in InlineXML.childElements(of: element) where properties.localName == "\(element.localName ?? "")Pr" {
            if let match = children(name, of: properties).first {
                return (match.attributes ?? []).first { $0.localName == "val" }?.stringValue ?? ""
            }
        }
        return nil
    }

    private func isOn(_ name: String, in element: XMLElement) -> Bool {
        property(name, of: element).map { !Self.isOff($0) } ?? false
    }

    private static func isOff(_ value: String) -> Bool {
        ["0", "false", "off"].contains(value)
    }
}

/// Joins pieces of LaTeX without letting one change the meaning of the next.
private struct LaTeXBuilder {
    private(set) var text = ""

    mutating func append(_ piece: String) {
        guard let first = piece.first else { return }
        if first.isASCII, first.isLetter, text.range(of: "\\\\[A-Za-z]+$", options: .regularExpression) != nil {
            text += " "        // `\alpha` + `x` is not `\alphax`
        } else if first == "'" || first == "^", text.hasSuffix("}") {
            text += "{}"       // `x^{2}'` and `x^{2}^{\circ}` are errors in TeX
        }
        text += piece
    }

    static func join(_ pieces: [String]) -> String {
        var builder = LaTeXBuilder()
        pieces.forEach { builder.append($0) }
        return builder.text
    }
}

// MARK: - Symbols

private enum LaTeXSymbols {
    static let functions: Set<String> = [
        "arccos", "arcsin", "arctan", "arg", "cos", "cosh", "cot", "coth", "csc", "deg", "det", "dim", "exp",
        "gcd", "hom", "inf", "ker", "lg", "lim", "liminf", "limsup", "ln", "log", "max", "min", "Pr", "sec",
        "sin", "sinh", "sup", "tan", "tanh",
    ]

    static let operators: [String: String] = [
        "∑": "\\sum", "∏": "\\prod", "∐": "\\coprod", "∫": "\\int", "∬": "\\iint", "∭": "\\iiint",
        "∮": "\\oint", "⋃": "\\bigcup", "⋂": "\\bigcap", "⋁": "\\bigvee", "⋀": "\\bigwedge",
        "⨁": "\\bigoplus", "⨂": "\\bigotimes", "⨀": "\\bigodot",
    ]

    static let delimiters: [String: String] = [
        "": "", "(": "(", ")": ")", "[": "[", "]": "]", "{": "\\{", "}": "\\}", "|": "|", "‖": "\\|", "/": "/",
        "⟨": "\\langle", "⟩": "\\rangle", "〈": "\\langle", "〉": "\\rangle",
        "⌊": "\\lfloor", "⌋": "\\rfloor", "⌈": "\\lceil", "⌉": "\\rceil",
    ]

    /// Combining and spacing forms, each with its narrow and wide command.
    static let accents: [String: (String, String)] = [
        "\u{0302}": ("\\hat", "\\widehat"), "^": ("\\hat", "\\widehat"),
        "\u{0303}": ("\\tilde", "\\widetilde"), "~": ("\\tilde", "\\widetilde"),
        "\u{0304}": ("\\bar", "\\overline"), "\u{0305}": ("\\bar", "\\overline"), "¯": ("\\bar", "\\overline"),
        "\u{0306}": ("\\breve", "\\breve"), "\u{030C}": ("\\check", "\\check"),
        "\u{0300}": ("\\grave", "\\grave"), "\u{0301}": ("\\acute", "\\acute"),
        "\u{0307}": ("\\dot", "\\dot"), "\u{0308}": ("\\ddot", "\\ddot"),
        "\u{20D7}": ("\\vec", "\\overrightarrow"), "→": ("\\vec", "\\overrightarrow"),
    ]

    private static let characters: [Character: String] = [
        "α": "\\alpha", "β": "\\beta", "γ": "\\gamma", "δ": "\\delta", "ε": "\\varepsilon", "ϵ": "\\epsilon",
        "ζ": "\\zeta", "η": "\\eta", "θ": "\\theta", "ϑ": "\\vartheta", "ι": "\\iota", "κ": "\\kappa",
        "λ": "\\lambda", "μ": "\\mu", "ν": "\\nu", "ξ": "\\xi", "π": "\\pi", "ϖ": "\\varpi", "ρ": "\\rho",
        "ϱ": "\\varrho", "σ": "\\sigma", "ς": "\\varsigma", "τ": "\\tau", "υ": "\\upsilon", "φ": "\\varphi",
        "ϕ": "\\phi", "χ": "\\chi", "ψ": "\\psi", "ω": "\\omega",
        "Γ": "\\Gamma", "Δ": "\\Delta", "Θ": "\\Theta", "Λ": "\\Lambda", "Ξ": "\\Xi", "Π": "\\Pi",
        "Σ": "\\Sigma", "Υ": "\\Upsilon", "Φ": "\\Phi", "Ψ": "\\Psi", "Ω": "\\Omega",
        "×": "\\times", "÷": "\\div", "·": "\\cdot", "⋅": "\\cdot", "±": "\\pm", "∓": "\\mp", "∗": "\\ast",
        // As `*`, four in a row would look like Markdown bold markers to merge.
        "*": "\\ast", "∘": "\\circ", "⊕": "\\oplus", "⊗": "\\otimes", "∙": "\\bullet", "−": "-",
        "≤": "\\leq", "≥": "\\geq", "≠": "\\neq", "≈": "\\approx", "≡": "\\equiv", "∼": "\\sim", "~": "\\sim",
        "≃": "\\simeq", "≅": "\\cong", "∝": "\\propto", "≪": "\\ll", "≫": "\\gg", "≺": "\\prec", "≻": "\\succ",
        "→": "\\rightarrow", "←": "\\leftarrow", "↔": "\\leftrightarrow", "⇒": "\\Rightarrow",
        "⇐": "\\Leftarrow", "⇔": "\\Leftrightarrow", "↦": "\\mapsto", "↑": "\\uparrow", "↓": "\\downarrow",
        "∈": "\\in", "∉": "\\notin", "∋": "\\ni", "⊂": "\\subset", "⊃": "\\supset", "⊆": "\\subseteq",
        "⊇": "\\supseteq", "∪": "\\cup", "∩": "\\cap", "∖": "\\setminus", "∅": "\\emptyset",
        "∀": "\\forall", "∃": "\\exists", "¬": "\\neg", "∧": "\\wedge", "∨": "\\vee", "⊥": "\\perp",
        "∥": "\\parallel", "∣": "\\mid", "‖": "\\|", "∴": "\\therefore", "∵": "\\because",
        "∞": "\\infty", "∂": "\\partial", "∇": "\\nabla", "√": "\\surd", "∠": "\\angle", "ℓ": "\\ell",
        "ℏ": "\\hbar", "ℜ": "\\Re", "ℑ": "\\Im", "°": "^{\\circ}", "†": "\\dagger",
        "…": "\\ldots", "⋯": "\\cdots", "⋮": "\\vdots", "⋱": "\\ddots", "′": "'", "″": "''", "‴": "'''",
        "ℝ": "\\mathbb{R}", "ℕ": "\\mathbb{N}", "ℤ": "\\mathbb{Z}", "ℚ": "\\mathbb{Q}", "ℂ": "\\mathbb{C}",
        "ℙ": "\\mathbb{P}",
        "⟨": "\\langle", "⟩": "\\rangle", "⌊": "\\lfloor", "⌋": "\\rfloor", "⌈": "\\lceil", "⌉": "\\rceil",
        "\\": "\\backslash", "#": "\\#", "$": "\\$", "%": "\\%", "&": "\\&", "_": "\\_", "{": "\\{", "}": "\\}",
        "^": "\\text{\\textasciicircum}",
        // `$a<b$` would start an HTML tag in Markdown.
        "<": " < ", ">": " > ",
        "\u{2061}": "", "\u{2062}": "", "\u{2063}": "", "\u{200B}": "",
        "\u{00A0}": "~", "\u{2009}": "\\,", "\u{2003}": "\\quad", "\n": " ", "\t": " ",
    ]

    /// Unknown characters stay as they are; LaTeX engines for Unicode read them.
    static func latex(for text: String, ampersandAligns: Bool = false) -> String {
        LaTeXBuilder.join(text.map { character -> String in
            if character == "&", ampersandAligns { return "&" }
            return characters[character] ?? mathAlphanumeric(character) ?? String(character)
        })
    }

    /// 𝑥, 𝐱, 𝔼 and the like, which some editors write instead of a style.
    private static func mathAlphanumeric(_ character: Character) -> String? {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return nil }
        let plain = String(character).precomposedStringWithCompatibilityMapping
        switch scalar.value {
        case 0x210E: return "h"
        case 0x1D400...0x1D433: return "\\mathbf{\(plain)}"
        case 0x1D434...0x1D467: return plain
        case 0x1D468...0x1D49B: return "\\boldsymbol{\(plain)}"
        case 0x1D538...0x1D56B: return "\\mathbb{\(plain)}"
        case 0x1D6E2...0x1D71B: return plain.first.flatMap { characters[$0] } ?? plain
        default: return nil
        }
    }
}
