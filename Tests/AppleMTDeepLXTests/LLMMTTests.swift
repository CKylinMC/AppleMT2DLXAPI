import Foundation
import Testing

@MainActor
struct LLMMTTests {
    @Test func systemTargetUsesPreferredLanguageAndChineseScript() {
        #expect(LLMLanguage.systemTarget(["en-GB", "zh-Hans"])?.code == "EN-GB")
        #expect(LLMLanguage.systemTarget(["zh-TW"])?.name == "Traditional Chinese")
        #expect(LLMLanguage.systemTarget(["zh-Hans-HK"])?.name == "Simplified Chinese")
        #expect(LLMLanguage.systemTarget(["th-TH"])?.code == "TH")
        #expect(LLMLanguage.systemTarget(["xx", "ja-JP"])?.code == "JA")
        #expect(LLMLanguage.systemTarget(["xx"]) == nil)
    }

    @Test func formatsAreRebuiltFromOriginalAndValidationChecksMarkers() async throws {
        let source = "  # Intro\r\n<a title=\"a > b\">Render %s for {{name}} now</a>\r\n%%\r\n"
            + "- [x] Read [this page](https://example.test/a_(b)) or ``a`b``\r\n"
            + "```swift\r\nprint(\"Do not translate this\")\r\n```\r\n\t🙂 42"
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { command in
            let body = command.prompt.components(separatedBy: "\n\n").last ?? ""
            return LLMWorkerReply(text: "译 \(body)", stop: .end)
        }
        let expected = "  # 译 Intro\r\n<a title=\"a > b\">译 Render %s for {{name}} now</a>\r\n%%\r\n"
            + "- [x] 译 Read [this page](https://example.test/a_(b)) or ``a`b``\r\n"
            + "```swift\r\nprint(\"Do not translate this\")\r\n```\r\n\t🙂 42"
        #expect(result.results.map(\.text) == [expected])
        #expect(result.diagnostics.count == 3)
        let segment = try #require(try segment("Show %s and {{name}} here"))
        #expect(segment.restore("显示 ⟦0⟧ 和 ⟦1⟧。") == "显示 %s 和 {{name}}。")
        #expect(segment.restore("显示 ⟦1⟧ 和 ⟦0⟧。") == "显示 {{name}} 和 %s。")
        let positional = try #require(try self.segment("Show %s and %d here"))
        #expect(positional.restore("显示 ⟦1⟧ 和 ⟦0⟧。") == nil)
        #expect(segment.restore("显示 ⟦0⟧。") == nil)
        #expect(segment.restore("显示 ⟦0⟧ 和 ⟦1⟧。\n说明") == nil)
        #expect(segment.restore("<div>⟦0⟧、⟦1⟧</div>") == nil)
    }

    @Test func literalPercentPassesFirstAttemptAndFormatPlaceholdersStayProtected() async throws {
        let source = "Save 20% during checkout and get 25% off."
        let target = try #require(LLMLanguage(code: "EN"))
        let document = try LLMPipeline.plan(source, explicitSource: "FR", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            #expect(request.greedy)
            #expect(request.prompt.hasSuffix("\n\n" + source))
            return LLMWorkerReply(text: "100% complete", stop: .end)
        }
        #expect(result.results.first?.text == "100% complete")
        let percentFrench = try #require(try segment("Il reste 20% d’augmentation."))
        #expect(percentFrench.protected.isEmpty)

        let format = try #require(try segment("Print % d, %s, %1$ d, and %% with %06d now."))
        #expect(format.protected == ["% d", "%s", "%1$ d", "%%", "%06d"])
        #expect(format.restore("Here: ⟦0⟧, ⟦1⟧, ⟦2⟧, ⟦3⟧, ⟦4⟧.") == "Here: % d, %s, %1$ d, %%, %06d.")
        #expect(format.restore("Here: ⟦0⟧, ⟦1⟧, ⟦2⟧, ⟦3⟧, ⟦4⟧, %s.") == nil)
    }

    @Test func dynamicPrintfFormatsRoundTripAndIncompleteModelOutputRetries() async throws {
        let source = "Width %*d, precision %.*f, both %*.*f in the result."
        let format = try #require(try segment(source))
        #expect(format.protected == ["%*d", "%.*f", "%*.*f"])
        #expect(format.restore("Reordered ⟦1⟧, ⟦0⟧ and ⟦2⟧.") == nil)
        #expect(format.restore("Extra ⟦0⟧, ⟦1⟧, ⟦2⟧ and %*d.") == nil)

        let numbered = try #require(try segment("Numbers %3$*1$.*2$f and %4$d in the result."))
        #expect(numbered.protected == ["%3$*1$.*2$f", "%4$d"])
        #expect(numbered.restore("Reordered: ⟦1⟧ and ⟦0⟧.") == "Reordered: %4$d and %3$*1$.*2$f.")

        let target = try #require(LLMLanguage(code: "EN"))
        let document = try LLMPipeline.plan(source, explicitSource: "FR", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            #expect(request.prompt.hasSuffix("\n\nWidth ⟦0⟧, precision ⟦1⟧, both ⟦2⟧ in the result."))
            let response = request.greedy ? "Incomplete: ⟦0⟧ and ⟦1⟧." : "Values: ⟦0⟧, ⟦1⟧ and ⟦2⟧."
            return LLMWorkerReply(text: response, stop: .end)
        }
        #expect(result.results.map(\.text) == ["Values: %*d, %.*f and %*.*f."])
    }

    @Test func zeroPrecisionAndNSStringFormatsAreRestoredAfterRetry() async throws {
        let source = "Print %.f, %S and %C here."
        let format = try #require(try segment(source))
        #expect(format.protected == ["%.f", "%S", "%C"])
        #expect(format.restore("Values: ⟦0⟧, ⟦1⟧ and ⟦2⟧, extra %C.") == nil)
        let percent = try #require(try segment("Progress: 100% Complete."))
        #expect(percent.protected.isEmpty)

        let target = try #require(LLMLanguage(code: "EN"))
        let document = try LLMPipeline.plan(source, explicitSource: "DE", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: false
        ) { request in
            #expect(request.prompt.hasSuffix("\n\nPrint ⟦0⟧, ⟦1⟧ and ⟦2⟧ here."))
            let response = request.greedy ? "Incomplete: ⟦0⟧ and ⟦2⟧." : "Values: ⟦0⟧, ⟦1⟧ and ⟦2⟧."
            return LLMWorkerReply(text: response, stop: .end)
        }
        #expect(result.results.map(\.text) == ["Values: %.f, %S and %C."])
    }

    @Test func bareURLStopsAtChinesePunctuationWithoutChangingEncodedOrMarkdownLinks() async throws {
        let inputs = [
            "https://example.com，随后重试。",
            "https://example.com/a%EF%BC%8Cb：稍后再试。",
            "[重试](https://example.com/a，b)",
        ]
        let target = try #require(LLMLanguage(code: "EN"))
        let documents = try inputs.map { try LLMPipeline.plan($0, explicitSource: "ZH", target: target) }
        let result = try await LLMPipeline.translate(
            documents, target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            let body = request.prompt.components(separatedBy: "\n\n").last ?? ""
            let response: String
            switch body {
            case "，随后重试。": response = ", then retry."
            case "：稍后再试。": response = ": retry later."
            case "重试": response = "Retry"
            default:
                Issue.record("Unexpected model input: \(body)")
                response = body
            }
            return LLMWorkerReply(text: response, stop: .end)
        }
        #expect(result.results.map(\.text) == [
            "https://example.com, then retry.",
            "https://example.com/a%EF%BC%8Cb: retry later.",
            "[Retry](https://example.com/a，b)",
        ])
    }

    @Test func bareURLAfterPunctuationIsVerbatimDuringScriptConversion() async throws {
        let link = "https://example.com/檔案?name=繁體"
        let source = "請見：\(link)，稍後重試。"
        let format = try #require(try segment(source))
        #expect(format.protected == [link])
        let actual = try await simplify(source)
        #expect(actual.utf8.elementsEqual("请见：\(link)，稍后重试。".utf8))
    }

    @Test func bareURLAfterHanDoesNotExtendTheLatinWordBoundary() async throws {
        let link = "https://example.test/檔案?name=繁體"
        let source = "請見\(link)，隨後重試。"
        let simple = try await simplify(source)
        #expect(simple.utf8.elementsEqual("请见\(link)，随后重试。".utf8))
        let latin = try #require(try segment("prefix\(link)"))
        #expect(latin.protected.isEmpty)

        let target = try #require(LLMLanguage(code: "EN"))
        let document = try LLMPipeline.plan(source, explicitSource: "ZH-HANT", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: false
        ) { request in
            #expect(request.prompt.hasSuffix("\n\n請見⟦0⟧，隨後重試。"))
            #expect(!request.prompt.contains(link))
            return LLMWorkerReply(text: "See ⟦0⟧, then retry.", stop: .end)
        }
        let translated = try #require(result.results.first?.text)
        #expect(translated.utf8.elementsEqual("See \(link), then retry.".utf8))
    }

    @Test func implicitReferencesKeepOriginalKeysAndDefinitions() async throws {
        let before = "> [檔案\tkey]: </資料/檔案> \"顯示文字\"\r\n"
        let after = "\r\n\r\n[檔案]: /guide\r\n[档案]: /other\r\n[檔案\\]]: /檔案(a(b))\r\n[檔案 <code>檔案</code>]: /guide"
        let source = before + "\r\n[檔案][]、[檔案]、![檔案  KEY][]、![檔案\\]]、[檔案][檔案]、[檔案](/檔案)"
            + "\r\n查看 [檔案 <code>檔案</code>][]。" + after
        let expected = before + "\r\n[档案][檔案]、[档案][檔案]、![档案  KEY][檔案  KEY]、![档案\\]][檔案\\]]、[档案][檔案]、[档案](/檔案)"
            + "\r\n查看 [档案 <code>檔案</code>][檔案 <code>檔案</code>]。" + after
        let actual = try await simplify(source)
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func referenceLookupIgnoresOpaqueBlocksAndInvalidDefinitions() async throws {
        let code = "- ~~~markdown\r\n  [偽造]: /檔案\r\n  ~~~~\r\n"
        let html = "\r\n<!--\r\n[註解]: /檔案\r\n-->\r\n"
        let definitions = "\r\n\r\n[檔案]: /guide\r\n[無效]: /guide extra words\r\n\r\n正文。\r\n[續行]: /guide"
        let source = code + html + "\r\n[偽造][]、[註解]、[無效][]、[續行]、\\[檔案][]、`[檔案][]`。" + definitions
        let expected = code + html + "\r\n[伪造][]、[注解]、[无效][]、[续行]、\\[档案][]、`[檔案][]`。" + definitions
        let actual = try await simplify(source)
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func referenceKeyIsRestoredOutsideModelAndDoesNotSelectScriptConversion() async throws {
        let definition = "\n\n[檔案]: /guide/繁體"
        let source = "請讀 [檔案][] 然後重試。" + definition
        let target = try #require(LLMLanguage(code: "EN"))
        let document = try LLMPipeline.plan(source, explicitSource: "ZH-HANT", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            #expect(request.prompt.hasSuffix("\n\n請讀 ⟦0⟧檔案⟦1⟧ 然後重試。"))
            #expect(!request.prompt.contains("/guide"))
            return LLMWorkerReply(text: "Read ⟦0⟧the guide⟦1⟧ and retry.", stop: .end)
        }
        #expect(result.results.map(\.text) == ["Read [the guide][檔案] and retry." + definition])
        #expect(result.diagnostics.map(\.original) == ["請讀 [檔案][] 然後重試。"])

        let chinese = try #require(LLMLanguage(code: "ZH"))
        let sameScript = try LLMPipeline.plan("请读 [文件][] 然后重试。\n\n[文件]: /guide",
                                             explicitSource: "ZH", target: chinese)
        #expect(sameScript.needsModel)
    }

    @Test func topLevelIndentedCodeIsVerbatimButParagraphAndListIndentsTranslate() async throws {
        let initialCode = " \tlet title = \"e\u{301}\" \r\n    <!-- literal inside code\r\n \t\r\n\tlet count = 1\r\n"
        let source = initialCode + "After code\r\n    Hanging indent\r\n\r\n"
            + "1.  List item\n\n    List continuation\n\n"
            + "# Heading\n    let second = 2\nAfter heading code\n"
            + "~~~\n    Fenced code\n~~~~\n\tlet third = 3\nAfter fence"
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            LLMWorkerReply(text: "译 " + (request.prompt.components(separatedBy: "\n\n").last ?? ""), stop: .end)
        }
        let expected = initialCode + "译 After code\r\n    译 Hanging indent\r\n\r\n"
            + "1.  译 List item\n\n    译 List continuation\n\n"
            + "# 译 Heading\n    let second = 2\n译 After heading code\n"
            + "~~~\n    Fenced code\n~~~~\n\tlet third = 3\n译 After fence"
        let actual = try #require(result.results.first?.text)
        #expect(actual.utf8.elementsEqual(expected.utf8))
        #expect(result.diagnostics.map(\.original) == [
            "After code", "Hanging indent", "List item", "List continuation", "Heading", "After heading code", "After fence",
        ])
    }

    @Test func listCodeUsesTheContainingItemIndentAndSurvivesScriptConversion() async throws {
        let outerCode = "      let name = \"檔案\"  \r\n \t\r\n\t  let color = \"顏色\"\r\n"
        let innerCode = "        let path = \"檔案\"\r\n"
        let source = "- 範例：\r\n      懸掛縮排。\r\n\r\n" + outerCode
            + "  這是列表正文。\r\n  - 內層範例\r\n\r\n      內層續行。\r\n\r\n"
            + innerCode + "    內層結尾。\r\n\r\n  清單結尾。\r\n\r\n這是下一段。"
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "ZH-HANT", target: target)
        #expect(!document.needsModel)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: false
        ) { _ in
            Issue.record("A confirmed Chinese script conversion should stay local.")
            return LLMWorkerReply(stop: .failure)
        }
        let expected = "- 范例：\r\n      悬挂缩排。\r\n\r\n" + outerCode
            + "  这是列表正文。\r\n  - 内层范例\r\n\r\n      内层续行。\r\n\r\n"
            + innerCode + "    内层结尾。\r\n\r\n  清单结尾。\r\n\r\n这是下一段。"
        let actual = try #require(result.results.first?.text)
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func fencesCloseWithEnoughOfTheSameMarkerAndKeepFollowingProse() async throws {
        let source = "Before\r\n  ```swift\r\nlet value = 42\r\n  ````\t\r\nAfter backticks\n"
            + "~~~~\nContents\n~~~\nStill code\n````\nAlso code\n~~~~~\nAfter tildes\n```\nUnclosed"
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { command in
            LLMWorkerReply(text: "译 " + (command.prompt.components(separatedBy: "\n\n").last ?? ""), stop: .end)
        }
        let expected = "译 Before\r\n  ```swift\r\nlet value = 42\r\n  ````\t\r\n译 After backticks\n"
            + "~~~~\nContents\n~~~\nStill code\n````\nAlso code\n~~~~~\n译 After tildes\n```\nUnclosed"
        #expect(result.results.first?.text == expected)
        #expect(result.diagnostics.map(\.original) == ["Before", "After backticks", "After tildes"])
    }

    @Test func quotedFencesPreserveCodeAndStopAtTheEndOfTheirQuote() async throws {
        let nested = "> > ```swift\r\n>> ~~~~\r\n> > let filename = \"檔案\"\r\n>> ````\t\r\n"
        let unclosed = "> ~~~~\n> ~~~\n> let label = \"檔案\"\n"
        let source = "> 開始前。\r\n" + nested + "> 關閉後。\r\n\r\n" + unclosed + "離開引用後。"
        let expected = "> 开始前。\r\n" + nested + "> 关闭后。\r\n\r\n" + unclosed + "离开引用后。"
        let actual = try await simplify(source)
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func listFencesUseRelativeColumnsAndEndAtTheOriginalContainer() async throws {
        let afterEmptyItem = "-\r\n\r\n  ~~~swift\r\nlet outsideItem = \"檔案\"\r\n  ~~~\r\n"
        let bullet = "- ~~~swift\r\n  let title = \"檔案\"\r\n  ~~~~\t\r\n"
        let ordered = "\t~~~swift\r\n\tlet name = \"檔案\"\r\n\t~~~\r\n"
        let nested = "\t- > ````swift\r\n\t  > ```\r\n\t  > ~~~~~\r\n"
            + "\t  > let title = \"檔案\"\r\n\t  > `````\r\n"
        let unclosed = "\t- > ~~~~\r\n\t  > let title = \"檔案\"\r\n"
        let source = afterEmptyItem + "空項後。\r\n\r\n" + bullet + "  同項正文。\r\n\r\n1.  順序範例。\r\n\r\n" + ordered + nested
            + "\t  > 引用正文。\r\n" + unclosed + "\t- 下一項。\r\n\r\n列表後。"
        let expected = afterEmptyItem + "空项后。\r\n\r\n" + bullet + "  同项正文。\r\n\r\n1.  顺序范例。\r\n\r\n" + ordered + nested
            + "\t  > 引用正文。\r\n" + unclosed + "\t- 下一项。\r\n\r\n列表后。"
        let actual = try await simplify(source)
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func unclosedListFenceLeavesSiblingAndOutsideProseForTheModel() async throws {
        let fence = "> - ~~~swift\r\n>   let title = \"檔案\"\r\n"
        let source = fence + "> - Next item.\r\n\r\nAfter the quote."
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { request in
            #expect(!request.prompt.contains("let title"))
            let body = request.prompt.components(separatedBy: "\n\n").last ?? ""
            return LLMWorkerReply(text: "译 \(body)", stop: .end)
        }
        let actual = try #require(result.results.first?.text)
        #expect(actual.utf8.elementsEqual((fence + "> - 译 Next item.\r\n\r\n译 After the quote.").utf8))
        #expect(result.diagnostics.map(\.original) == ["Next item.", "After the quote."])
    }

    @Test func formattingStopsMidDocumentOnCancellation() {
        var checks = 0
        #expect(throws: CancellationError.self) {
            try LLMFormat.split(String(repeating: "Translate this line.\n", count: 100)) {
                checks += 1
                if checks == 8 { throw CancellationError() }
            }
        }
        #expect(checks == 8)
    }

    @Test func rulesMatchOnlyThisParagraphAndReportActualInjection() async throws {
        var rules = LLMRules()
        rules.globalEnabled = true
        rules.globalPrompt = "Use Unity menu names."
        rules.glossary = [
            .init(expression: "BlendShape", translation: "$1 混合形状"),
            .init(expression: "Shape", translation: "冲突项"),
            .init(expression: #"(?i)phys\s*bone"#, translation: "物理骨骼", isRegex: true),
            .init(expression: "car|truck", translation: "车辆", isRegex: true),
            .init(expression: "truck", translation: "卡车"),
            .init(expression: "設定", translation: "配置", languages: .init(source: "JA", target: "ZH-HANS")),
            .init(expression: "only in context", translation: "上下文不得匹配"),
        ]
        rules.conditions = [.init(name: "组件", pattern: #"(?i)parent\s+constraint"#, prompt: "Unity component.")]
        let target = try #require(LLMLanguage(code: "ZH"))
        let body = try #require(try segment("設定 BlendShape plus BlendShape and Phys Bone, Parent Constraint, car truck car."))
        let prompt = try LLMPipeline.buildPrompt(
            body, source: "JA", target: target, neighbor: "only in context", rules: try rules.compiled())
        #expect(prompt.text.contains("简体中文"))
        #expect(prompt.text.contains("BlendShape 翻译成 $1 混合形状"))
        #expect(prompt.text.components(separatedBy: "BlendShape 翻译成").count == 2)
        #expect(prompt.hints.first(where: { $0.label == "术语 · BlendShape" })?.ranges.count == 2)
        #expect(prompt.text.contains("Phys Bone 翻译成 物理骨骼"))
        #expect(prompt.text.contains("設定 翻译成 配置"))
        #expect(prompt.text.contains("Unity component."))
        #expect(prompt.text.contains("Shape 翻译成 冲突项"))
        #expect(prompt.text.components(separatedBy: "car、truck 翻译成 车辆").count == 2)
        #expect(prompt.text.contains("truck 翻译成 卡车"))
        let regexHint = try #require(prompt.hints.first { $0.label == "术语 · car|truck" })
        let literalHint = try #require(prompt.hints.first { $0.label == "术语 · truck" })
        #expect(regexHint.included && regexHint.ranges.count == 3)
        #expect(literalHint.included && literalHint.ranges == [regexHint.ranges[1]])
        #expect(!prompt.text.contains("上下文不得匹配"))
        let other = try LLMPipeline.buildPrompt(body, source: nil, target: target, neighbor: nil, rules: try rules.compiled())
        #expect(!other.text.contains("設定 翻译成 配置"))

        rules.globalPrompt = String(repeating: "g", count: 1000)
        rules.conditions[0].prompt = String(repeating: "c", count: 1000)
        let budgeted = try LLMPipeline.buildPrompt(body, source: "JA", target: target, neighbor: nil, rules: try rules.compiled())
        #expect(budgeted.hints.first(where: { $0.id == "global" })?.included == false)
        #expect(budgeted.text.hasSuffix(body.masked))
        let omittedTerms = try LLMPipeline.buildPrompt(
            body, source: "JA", target: target, neighbor: nil, rules: try rules.compiled(), optionalBudget: 0)
        #expect(omittedTerms.hints.first { $0.id == regexHint.id }?.content == regexHint.content)
        #expect(omittedTerms.hints.first { $0.id == regexHint.id }?.included == false)
        #expect(!omittedTerms.text.contains("车辆"))
    }

    @Test(arguments: [
        ("PT", ["PT"]), ("PT-PT", ["PT-*", "PT-PT"]), ("PT-BR", ["PT-*", "PT-BR"]),
    ])
    func glossaryScopesAreExactOnBothSidesWhileConditionsKeepMatchingFamilies(
        code: String, expected: [String]
    ) throws {
        let segment = try #require(try segment("car"))
        let portuguese = try #require(LLMLanguage(code: code))
        let english = try #require(LLMLanguage(code: "EN"))
        #expect(LLMSource.infer("car", explicit: code).code == code)
        #expect(LLMRules.LanguageRange.regionalWildcard(for: "PT") == "PT-*")
        #expect(LLMRules.LanguageRange.regionalWildcard(for: "ZH") == nil)
        #expect(!LanguageCodes.isValidTargetCode("PT-*"))
        for isSource in [true, false] {
            var rules = LLMRules()
            rules.glossary = ["PT", "PT-*", "PT-PT", "PT-BR"].map { (code: String) in
                .init(expression: "car", translation: "rendering \(code)",
                      languages: isSource ? .init(source: code) : .init(target: code))
            }
            rules.conditions = [
                .init(name: "旧范围", pattern: "car", prompt: "Family match.",
                      languages: isSource ? .init(source: "PT-BR") : .init(target: "PT-BR")),
            ]
            let prompt = try LLMPipeline.buildPrompt(
                segment, source: isSource ? code : "EN", target: isSource ? english : portuguese,
                neighbor: nil, rules: rules.compiled())
            let expectedIDs = rules.glossary.filter { term in
                expected.contains(term.languages.source ?? term.languages.target ?? "")
            }.map { $0.id.uuidString }
            #expect(prompt.hints.filter { $0.label.hasPrefix("术语") }.map(\.id) == expectedIDs)
            #expect(prompt.text.contains("Family match."))
        }
    }

    @Test(arguments: ["a|", "^$", #"\s*"#, #"(a+)+"#, #"a.*a.*"#, #"a\1"#, #"a{1,1000}"#])
    func unsafeOrEmptyPatternsAreRejected(pattern: String) {
        #expect(throws: LLMRules.Issue.self) {
            try LLMRules.compile(.init(name: "样例", pattern: pattern, prompt: "提示"))
        }
    }

    @Test func onlyConfirmedChineseChangesScriptLocally() throws {
        let zh = try #require(LLMLanguage(code: "ZH"))
        let qualified = try LLMPipeline.plan("開啟 <code>繁體</code> 設定", explicitSource: "ZH-HANT", target: zh)
        #expect(!qualified.needsModel)
        #expect(try LLMPipeline.plan("設定", explicitSource: nil, target: zh).needsModel)
        #expect(try LLMPipeline.plan("中文", explicitSource: "ZH-HANS", target: zh).needsModel)
        #expect(try LLMPipeline.plan("%%\n🙂 %s <code>設定</code>", explicitSource: nil, target: zh).needsModel == false)
    }

    @Test func v2AndFreeKeepWireContractAndUseSeparatePolicy() async throws {
        try await withHarness { store, llm, router, _, _ in
            try store.update {
                $0.authEnabled = true
                $0.apiKey = "fixture"
                $0.enabledLanguages = ["EN"]
                $0.defaultTargetCode = "EN"
                $0.forceDefaultTarget = true
            }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }

            let body = #"{"text":["This is English, and it has several words.","%%","設定"],"target_lang":"AUTO"}"#
            let denied = await post(router, body, path: "/v2/translate", authenticated: false)
            #expect(denied.status == 401)
            let response = await post(router, body, path: "/v2/translate")
            #expect(response.status == 200)
            let json = try decode(response)
            let rows = try #require(json["translations"] as? [[String: String]])
            #expect(rows.compactMap { $0["text"] } == ["译：This is English, and it has several words.", "%%", "译：設定"])
            #expect(rows.allSatisfy { $0.keys.sorted() == ["detected_source_language", "text"] })

            let free = try decode(await post(router, #"{"text":"Music","source_lang":"EN","target_lang":"FR"}"#))
            #expect(free["target_lang"] as? String == "FR")
            #expect(free["method"] as? String == "Free")
            #expect(free["alternatives"] is NSNull)
            let v1 = try decode(await post(router, #"{"text":"打开檔案","source_lang":"ZH","target_lang":"ZH"}"#,
                                         path: "/v1/translate"))
            #expect(v1["data"] as? String == "打开档案")
            #expect(v1["method"] as? String == "Pro")

            let form = await post(router, "text=Hello&text=World&source_lang=EN&target_lang=ZH", path: "/v2/translate",
                                  contentType: "application/x-www-form-urlencoded")
            #expect(form.status == 200)
            #expect(await post(router, #"{"text":[""],"target_lang":"JA"}"#, path: "/v2/translate").status == 400)
            #expect(await post(router, #"{"text":"Hello","target_lang":"WRONG"}"#).status == 400)
        }
    }

    @Test func modelSourceLanguageIsPassedOnlyWhenEnabledAndExplicit() async throws {
        try await withHarness { _, llm, router, fake, _ in
            llm.cacheEnabled = false // 此用例逐次检查传给模型的原始提示。
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            #expect(!llm.passExplicitSource)
            let german = #"{"text":"Gift","source_lang":"DE","target_lang":"ZH"}"#
            let english = #"{"text":"Gift","source_lang":"EN","target_lang":"ZH"}"#
            let auto = #"{"text":"Gift","source_lang":"AUTO","target_lang":"ZH"}"#
            let unspecified = #"{"text":"Gift","target_lang":"ZH"}"#
            let baseline = "将以下文本翻译为简体中文，注意只需要输出翻译后的结果，不要额外解释：\n\nGift"
            #expect(try decode(await post(router, german))["source_lang"] as? String == "DE")
            #expect(try decode(await post(router, english))["source_lang"] as? String == "EN")
            #expect(await fake.prompts == [baseline, baseline])
            llm.passExplicitSource = true
            #expect(try decode(await post(router, german))["source_lang"] as? String == "DE")
            #expect(try decode(await post(router, english))["source_lang"] as? String == "EN")
            #expect(await post(router, auto).status == 200)
            #expect(await post(router, unspecified).status == 200)
            let prompts = await fake.prompts
            try #require(prompts.count == 6)
            #expect(prompts[2].contains("源语言：German"))
            #expect(prompts[3].contains("源语言：English"))
            #expect(Array(prompts.suffix(2)) == [baseline, baseline])
        }
    }

    @Test func llmSettingsPersistIndependentlyOfAppleSettings() throws {
        let suite = "in.ckyl.applemtdeeplx.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stats = ServerStats()
        let store = SettingsStore(defaults: defaults)
        try store.update { $0.timeoutSeconds = 19 }
        let llm = LLMController(stats: stats, defaults: defaults)
        #if arch(x86_64)
        #expect(!llm.available)
        #endif
        #expect(llm.queueTimeoutSeconds == 10)
        #expect(llm.executionTimeoutSeconds == 30)
        llm.passExplicitSource = true
        llm.queueTimeoutSeconds = 1
        llm.executionTimeoutSeconds = 60
        let loaded = LLMController(stats: stats, defaults: defaults)
        #expect(loaded.passExplicitSource)
        #expect(loaded.queueTimeoutSeconds == 1)
        #expect(loaded.executionTimeoutSeconds == 60)
        #expect(SettingsStore(defaults: defaults).settings.timeoutSeconds == 19)
    }

    @Test func preparationAndSwitchKeepAppleAndDrainCapturedLLMRequests() async throws {
        try await withHarness(queueLimit: 1) { store, llm, router, fake, stats in
            try store.update { $0.defaultTargetCode = "ZH" }
            let initial = try #require(store.settings.defaultTargetCode)
            await fake.setPreparing(true)
            llm.select(.llm)
            #expect(llm.selected == .llm && llm.actual == .apple)
            let body = #"{"text":"Hello world","source_lang":"EN","target_lang":"ZH"}"#
            #expect(try decode(await post(router, body))["data"] as? String == "Apple:Hello world")
            llm.pause()
            #expect(llm.phase == .paused && llm.actual == .apple)
            await fake.setPreparing(false)
            llm.resume()
            try await eventually { llm.actual == .llm }

            var rules = LLMRules()
            rules.globalEnabled = true
            rules.globalPrompt = "first settings snapshot"
            try llm.saveRules(rules)
            await fake.setGenerating(true)
            let inFlight = Task { await post(router, body) }
            try await eventually { await stats.snapshot().running == 1 }
            let later = #"{"text":"Still in order","source_lang":"EN","target_lang":"ZH"}"#
            let queued = Task { await post(router, later) }
            try await eventually { await stats.snapshot().queued == 1 }
            rules.globalPrompt = "second settings snapshot"
            try llm.saveRules(rules)
            llm.select(.apple)
            #expect(try decode(await post(router, body))["data"] as? String == "Apple:Hello world")
            #expect(store.settings.defaultTargetCode == initial)
            let preparations = await fake.preparations
            llm.select(.llm)
            #expect(llm.actual == .llm && llm.phase == .ready)
            let full = await post(router, body)
            #expect(full.status == 429)
            #expect(full.headers["Retry-After"] == "1")
            #expect(await fake.preparations == preparations)
            #expect(await fake.selfTests == 1)
            await fake.setGenerating(false)
            #expect(try decode(await inFlight.value)["data"] as? String == "译：Hello world")
            #expect(try decode(await queued.value)["data"] as? String == "译：Still in order")
            let prompts = await fake.prompts
            #expect(prompts.count == 2 && prompts.allSatisfy { $0.contains("first settings snapshot") })
            #expect(prompts.first?.hasSuffix("Hello world") == true)
            #expect(prompts.last?.hasSuffix("Still in order") == true)
            #expect(llm.rules.globalPrompt == "second settings snapshot")
        }
    }

    @Test func coldReselectionWaitsForPreviousWorkerBeforeSelfTest() async throws {
        try await withHarness { _, llm, _, fake, stats in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            await fake.setGenerating(true)
            await fake.holdCancelledWorker(true)
            defer { Task { await fake.holdCancelledWorker(false) } }

            let context = try #require(llm.acquire())
            var hasLease = true
            defer { if hasLease { llm.release() } }
            let oldJob = Task {
                try await context.queue.submit(timing: .total(.seconds(5))) { execution in
                    _ = try await context.queue.generate(.init(prompt: "Previous job", maxTokens: 10, greedy: true), execution)
                    return LLMTranslation(results: [])
                }
            }
            defer { oldJob.cancel() }
            try await eventually { await fake.prompts.count == 1 }
            oldJob.cancel()
            await #expect(throws: TranslationEngineError.self) { try await oldJob.value }
            llm.release()
            hasLease = false
            try await eventually { await fake.cancelledCalls == 1 }

            llm.select(.apple)
            llm.select(.llm)
            try await eventually { await fake.preparations == 2 }
            #expect(llm.actual == .apple && llm.phase == .checking)
            #expect(await stats.snapshot().running == 1)
            #expect(await fake.selfTests == 1)
            await fake.holdCancelledWorker(false)
            try await eventually { llm.actual == .llm }
            #expect(llm.phase == .ready)
            #expect(await fake.selfTests == 2)
        }
    }

    @Test func malformedModelResultFailsWholeBatchAfterOneRetry() async throws {
        try await withHarness { _, llm, router, fake, _ in
            await fake.setFailing(true)
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let response = await post(
                router, #"{"text":["%%","Show %s before continuing"],"target_lang":"ZH"}"#, path: "/v2/translate")
            #expect(response.status == 503)
            #expect(try decode(response)["translations"] == nil)
            #expect(await fake.greedy == [true, false])
        }
    }

    @Test func queueFullAndDeadlineUseTheExistingRetryResponse() async throws {
        try await withHarness(queueLimit: 1) { _, llm, router, fake, stats in
            llm.executionTimeoutSeconds = 1
            llm.cacheEnabled = false // 用相同内容压满队列，独立验证过载行为。
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            await fake.setGenerating(true)
            let body = #"{"text":"Hello world","source_lang":"EN","target_lang":"ZH"}"#
            let inFlight = Task { await post(router, body) }
            try await eventually { await stats.snapshot().running == 1 }
            let queued = Task { await post(router, body) }
            try await eventually { await stats.snapshot().queued == 1 }

            let full = await post(router, body)
            #expect(full.status == 429)
            #expect(full.headers["Retry-After"] == "1")
            queued.cancel()
            #expect(await queued.value.status == 429)
            let timeout = await inFlight.value
            #expect(timeout.status == 429)
            #expect(timeout.headers["Retry-After"] == "1")
            await fake.setGenerating(false)
            #expect(await post(router, body).status == 200)
        }
    }

    @Test func executionGetsItsOwnTimeAfterWaiting() async throws {
        try await withHarness { _, llm, router, fake, stats in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            llm.executionTimeoutSeconds = 5
            llm.queueTimeoutSeconds = 3
            await fake.setGenerating(true)
            let first = Task { await post(router, #"{"text":"First document","target_lang":"ZH"}"#) }
            try await eventually { await stats.snapshot().running == 1 }
            llm.executionTimeoutSeconds = 1
            let second = Task { await post(router, #"{"text":"Second document","target_lang":"ZH"}"#) }
            try await eventually { await stats.snapshot().queued == 1 }
            try await Task.sleep(for: .milliseconds(1100))
            await fake.setGenerating(false)
            #expect(await first.value.status == 200)
            #expect(await second.value.status == 200)
        }
    }

    @Test func loopbackQueuedDisconnectAndWaitTimeoutNeverReachModel() async throws {
        try await withHarness { _, llm, router, fake, stats in
            llm.queueTimeoutSeconds = 5
            llm.executionTimeoutSeconds = 10
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router)
            defer { server.stop() }
            try await eventually { server.port != nil }
            let port = try #require(server.port)
            await fake.setGenerating(true)

            let active = try LoopbackHTTPClient(port: port)
            try active.post(#"{"text":"Active translation","target_lang":"ZH"}"#, close: true)
            try await eventually { await fake.prompts.count == 1 }

            let disconnected = try LoopbackHTTPClient(port: port)
            try disconnected.post(#"{"text":"Disconnected document","target_lang":"ZH"}"#)
            try await eventually { await stats.snapshot().queued == 1 }
            try disconnected.reset()
            try await eventually { await stats.snapshot().queued == 0 }

            llm.queueTimeoutSeconds = 1
            let expired = try LoopbackHTTPClient(port: port)
            try expired.post(#"{"text":"Expired document","target_lang":"ZH"}"#, close: true)
            let timeout = try #require(try await expired.response())
            #expect(timeout.status == 429)
            #expect(timeout.headers["Retry-After"] == "1")
            #expect(await fake.prompts.count == 1)
            await fake.setGenerating(false)
            #expect(try await active.response()?.status == 200)
            #expect(try await active.response() == nil)
            #expect(await fake.prompts.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func loopbackRunningCancellationStopsBatchAndKeepsSlotUntilWorkerReturns(disconnect: Bool) async throws {
        try await withHarness { _, llm, router, fake, stats in
            llm.executionTimeoutSeconds = disconnect ? 5 : 1
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router)
            defer { server.stop() }
            try await eventually { server.port != nil }
            let port = try #require(server.port)
            await fake.setGenerating(true)
            await fake.holdCancelledWorker(true)
            defer { Task { await fake.holdCancelledWorker(false) } }
            let active = try LoopbackHTTPClient(port: port)
            try active.post(
                #"{"text":["Show %s first","Later paragraph"],"target_lang":"ZH"}"#, path: "/v2/translate")
            try await eventually { await fake.prompts.count == 1 }
            if disconnect {
                try active.reset()
            } else {
                let timeout = try #require(try await active.response())
                #expect(timeout.status == 429)
                #expect(timeout.headers["Retry-After"] == "1")
                #expect(timeout.headers["Connection"] == "keep-alive")
            }
            try await eventually { await fake.cancelledCalls == 1 }

            let next = disconnect ? try LoopbackHTTPClient(port: port) : active
            try next.post(#"{"text":"Next request","target_lang":"ZH"}"#, close: true)
            try await eventually { await stats.snapshot().queued == 1 }
            #expect(await fake.prompts.count == 1)
            await fake.setGenerating(false)
            await fake.holdCancelledWorker(false)
            let response = try #require(try await next.response())
            #expect(response.status == 200)
            #expect(try decode(response)["data"] as? String == "译：Next request")
            #expect(await fake.greedy == [true, true])
        }
    }

    @Test func loopbackHalfCloseFinishesPipelineAndDiscardsIncompleteRequest() async throws {
        try await withHarness { _, llm, router, fake, stats in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router)
            defer { server.stop() }
            try await eventually { server.port != nil }
            let port = try #require(server.port)
            await fake.setGenerating(true)
            let blocker = try LoopbackHTTPClient(port: port)
            try blocker.post(#"{"text":"Block execution slot","target_lang":"ZH"}"#, close: true)
            try await eventually { await fake.prompts.count == 1 }

            let client = try LoopbackHTTPClient(port: port)
            try client.post(#"{"text":"First after FIN","target_lang":"ZH"}"#)
            try await eventually { await stats.snapshot().queued == 1 }
            try client.post(#"{"text":"Second after FIN","target_lang":"ZH"}"#, path: "/v1/translate")
            try client.send("POST /translate HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20\r\n\r\n{")
            try client.endWrites()
            await fake.setGenerating(false)

            let first = try #require(try await client.response())
            let second = try #require(try await client.response())
            #expect(first.status == 200 && second.status == 200)
            #expect(try decode(first)["data"] as? String == "译：First after FIN")
            #expect(try decode(second)["data"] as? String == "译：Second after FIN")
            #expect(try decode(second)["method"] as? String == "Pro")
            #expect(try await client.response() == nil)
            #expect(try await blocker.response()?.status == 200)
            #expect(await fake.prompts.count == 3)
        }
    }

    @Test func loopbackPipeliningAndKeepAlivePreserveOrderAndAppleStillAnswersAfterEOF() async throws {
        try await withHarness { _, llm, router, fake, _ in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router)
            defer { server.stop() }
            try await eventually { server.port != nil }
            let port = try #require(server.port)
            let client = try LoopbackHTTPClient(port: port)
            await fake.setGenerating(true)
            try client.post(#"{"text":"First response","target_lang":"ZH"}"#)
            try await eventually { await fake.prompts.count == 1 }
            try client.post(#"{"text":"Second response","target_lang":"ZH"}"#, path: "/v1/translate")
            await fake.setGenerating(false)
            let first = try #require(try await client.response())
            let second = try #require(try await client.response())
            #expect(try decode(first)["data"] as? String == "译：First response")
            #expect(first.headers["Connection"] == "keep-alive")
            #expect(try decode(second)["data"] as? String == "译：Second response")
            #expect(try decode(second)["method"] as? String == "Pro")

            try client.post(#"{"text":["Third response"],"target_lang":"ZH"}"#, path: "/v2/translate", close: true)
            let third = try #require(try await client.response())
            #expect(try decode(third)["translations"] as? [[String: String]] ==
                    [["text": "译：Third response", "detected_source_language": "EN"]])
            #expect(third.headers["Connection"] == "close")
            #expect(try await client.response() == nil)

            llm.select(.apple)
            let legacy = try LoopbackHTTPClient(port: port)
            try legacy.post(#"{"text":"Legacy response","source_lang":"EN","target_lang":"ZH"}"#)
            try legacy.endWrites()
            let apple = try #require(try await legacy.response())
            #expect(try decode(apple)["data"] as? String == "Apple:Legacy response")
            #expect(try await legacy.response() == nil)
            #expect(await fake.prompts.count == 3)
        }
    }

    @Test func workerDeliversShortFramesAndExitsBeforeNextJobAfterCancellation() async throws {
        let fixture = URL.temporaryDirectory.appending(path: "llm-worker-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let scriptedWorker = fixture.appending(path: "worker")
        let pidFile = fixture.appending(path: "active")
        let script = """
            #!/bin/sh
            while IFS= read -r request; do
                case "$request" in
                    *'"where"'*) printf '{"stop":"end","text":"%s"}\\n' "$1" ;;
                    *'"hold"'*) printf '%s\\n' "$$" > "$1/active" ;;
                    *) printf '%s' '{"stop":"end",'; printf '%s\\n' '"text":"reply"}' ;;
                esac
            done
            """
        try Data(script.utf8).write(to: scriptedWorker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptedWorker.path)
        let client = LLMWorkerClient(executable: scriptedWorker, model: fixture)
        let queue = LLMQueue(stats: ServerStats(), generate: client.generate, unload: client.unload)
        do {
            for _ in 0..<2 {
                let output = try await queue.submit(timing: .total(.seconds(5))) { execution in
                    let model = try await client.generate(.init(prompt: "fixture", maxTokens: 4, greedy: true), execution)
                    return LLMTranslation(results: [.init(text: model.text, detectedSourceCode: "EN")])
                }
                #expect(output.results.map(\.text) == ["reply"])
            }
            for path in [fixture.appending(path: "second"), fixture] {
                let output = try await queue.submit(timing: .total(.seconds(5))) { execution in
                    let reply = try await client.generate(.init(prompt: "where", maxTokens: 8, greedy: true,
                                                                 directory: path), execution)
                    return LLMTranslation(results: [.init(text: reply.text, detectedSourceCode: "EN")])
                }
                #expect(output.results.first?.text == path.path)
            }
            let held = Task {
                try await queue.submit(timing: .total(.seconds(5))) { execution in
                    _ = try await queue.generate(.init(prompt: "hold", maxTokens: 4, greedy: true), execution)
                    return LLMTranslation(results: [])
                }
            }
            defer { held.cancel() }
            func readPID() -> Int32? {
                guard let value = try? String(contentsOf: pidFile, encoding: .utf8),
                      let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
                else { return nil }
                return pid
            }
            try await eventually { readPID() != nil }
            let pid = try #require(readPID())
            held.cancel()
            await #expect(throws: TranslationEngineError.self) { try await held.value }
            let next = try await queue.submit(timing: .total(.seconds(5))) { execution in
                let exited = Darwin.kill(pid, 0) == -1 && errno == ESRCH
                #expect(exited)
                let reply = try await queue.generate(.init(prompt: "fixture", maxTokens: 4, greedy: true), execution)
                return LLMTranslation(results: [.init(text: reply.text, detectedSourceCode: "EN")])
            }
            #expect(next.results.map(\.text) == ["reply"])
            await client.unload()
        } catch {
            await client.unload()
            throw error
        }
    }

    @Test func modelStagingRejectsWrongDigestAndInstallsVerifiedFilesAtomically() async throws {
        let root = URL.temporaryDirectory.appending(path: "LLMMT-model-\(UUID())")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = LLMModelStore(root: root, assets: [
            .init(name: "config.json", bytes: 3,
                  sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        ])
        let staged = model.staging.appending(path: "config.json")
        try fm.createDirectory(at: model.staging, withIntermediateDirectories: true)
        try Data("xyz".utf8).write(to: staged)
        await #expect(throws: LLMModelStore.Failure.self) { try await model.prepare { _ in } }
        #expect(!fm.fileExists(atPath: model.installed.path))
        #expect(!fm.fileExists(atPath: staged.path))
        try Data("abc".utf8).write(to: staged)
        #expect(try await model.prepare { _ in } == model.installed)
        #expect(!fm.fileExists(atPath: model.staging.path))
        #expect(try await model.prepare { _ in } == model.installed)
        try model.remove()
        #expect(!fm.fileExists(atPath: model.installed.path))
    }

    @Test func styleAndPreservationUseOriginalSurfacesAndConditions() async throws {
        var rules = LLMRules()
        rules.styles = [.init(id: "tech", name: "技术", prompt: "技术文风")]
        rules.selectedStyleID = "tech"
        rules.globalEnabled = true
        rules.globalPrompt = "全局要求"
        rules.conditions = [.init(name: "命中", pattern: "agent", prompt: "本段说明", isRegex: false, caseSensitive: false)]
        rules.glossary = [
            .init(expression: "agent", translation: "错误覆盖"),
            .init(expression: #"(?i)\bagents?\b"#, isRegex: true, preserve: true),
            .init(expression: "agents", preserve: true),
            .init(expression: "test", translation: "测试")
        ]
        let target = try #require(LLMLanguage(code: "ZH"))
        let source = "Agent agents AGENTS\nTest Agent with agents and AGENTS."
        let doc = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        var compiled = try rules.compiled()
        compiled.extra = "临时要求"
        let result = try await LLMPipeline.translate([doc], target: target, rules: compiled, includeDiagnostics: true) { request in
            let fields = ["技术文风", "全局要求", "临时要求", "本段说明", "Test 翻译成 测试"]
            let indices = fields.compactMap { request.prompt.range(of: $0)?.lowerBound }
            #expect(indices.count == fields.count && indices.sorted() == indices)
            #expect(!request.prompt.contains("错误覆盖"))
            #expect(request.prompt.hasSuffix("Test ⟦0⟧ with ⟦1⟧ and ⟦2⟧."))
            return .init(text: "测试 ⟦0⟧、⟦1⟧ 和 ⟦2⟧。", stop: .end)
        }
        #expect(result.results.first?.text == "Agent agents AGENTS\n测试 Agent、agents 和 AGENTS。")
        #expect(result.diagnostics.first?.route == .preserved)
        #expect(result.diagnostics.last?.hints.first?.ranges.count == 3)
        let literal = try LLMRules.compile(.init(name: "C++", pattern: "C++", prompt: "code", isRegex: false))
        #expect(literal.regex.numberOfMatches(in: "C++ c++ C", range: NSRange(location: 0, length: 9)) == 1)
        let original = "Open <b>Agent</b> with {{name}} and `agents`."
        let formatted = try LLMPipeline.plan(original, explicitSource: "EN", target: target)
        let roundTrip = try await LLMPipeline.translate([formatted], target: target, rules: compiled, includeDiagnostics: true) {
            .init(text: $0.prompt.components(separatedBy: "\n\n").last ?? "", stop: .end)
        }
        #expect(roundTrip.diagnostics.first?.hints.first?.ranges.count == 1)
        #expect(roundTrip.results.first?.text == original)
    }

    @Test func preservedTermsMayMoveOnlyWithinTheSameStructure() async throws {
        let target = try #require(LLMLanguage(code: "ZH"))
        let rules = try LLMRules(glossary: [
            .init(expression: #"\b[AB]\b"#, isRegex: true, caseSensitive: true, preserve: true)
        ]).compiled()
        let text = "A is owned by B"
        let doc = try LLMPipeline.plan(text, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate([doc], target: target, rules: rules, includeDiagnostics: false) {
            #expect($0.greedy)
            #expect($0.prompt.hasSuffix("⟦0⟧ is owned by ⟦1⟧"))
            return .init(text: "⟦1⟧ 拥有 ⟦0⟧", stop: .end)
        }
        #expect(result.results.first?.text == "B 拥有 A")
        func lock(_ value: String) throws -> LLMFormat.Segment {
            try #require(try segment(value)).protecting(rules.terms, source: "EN", target: "ZH").segment
        }
        let plain = try lock(text)
        for bad in ["⟦1⟧ 拥有 ⟦1⟧", "⟦1⟧ 拥有", "⟦2⟧ 拥有 ⟦0⟧"] {
            #expect(plain.restore(bad) == nil)
        }
        let html = try lock("<b>A</b> and B")
        #expect(html.masked == "⟦0⟧⟦1⟧ and ⟦2⟧")
        #expect(html.restore("⟦2⟧⟦1⟧ 和 ⟦0⟧") == nil)
        let mixed = try lock("A and B pay %s then %d now")
        #expect(mixed.restore("⟦1⟧ 和 ⟦0⟧ 支付 ⟦2⟧、⟦3⟧") == "B 和 A 支付 %s、%d")
        #expect(mixed.restore("⟦1⟧ 和 ⟦0⟧ 支付 ⟦3⟧、⟦2⟧") == nil)
    }

    @Test func legacyWhitespaceRegexLoadsWithOtherRules() async throws {
        let suite = "legacy.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let json = """
        {"globalEnabled":true,"globalPrompt":"legacy global","conditionsEnabled":true,
         "conditions":[{"id":"\(UUID())","enabled":true,"name":"空格","pattern":"  ","prompt":"two spaces","languages":{}}],
         "glossaryEnabled":true,"glossary":[{"id":"\(UUID())","enabled":true,"expression":"agent",
         "translation":"智能体","isRegex":false,"caseSensitive":false,"languages":{}}]}
        """
        defaults.set(Data(json.utf8), forKey: "translation.llm.rules.v1")
        let stats = ServerStats()
        let fake = FakeWorker()
        let llm = LLMController(stats: stats, defaults: defaults, prepare: { _ in URL.temporaryDirectory },
                                makeQueue: { _ in LLMQueue(stats: stats) { request, _ in try await fake.translate(request) } })
        llm.select(.llm)
        try await eventually { llm.actual == .llm }
        #expect(llm.ruleLoadIssue == nil)
        let compiled = try llm.rules.compiled()
        let input = try #require(try segment("One  agent"))
        let prompt = try LLMPipeline.buildPrompt(input, source: "EN", target: #require(LLMLanguage(code: "ZH")),
                                                 neighbor: nil, rules: compiled)
        #expect(prompt.text.contains("two spaces"))
        #expect(prompt.text.contains("legacy global"))
        #expect(prompt.text.contains("智能体"))
        var rule = try #require(llm.rules.conditions.first)
        rule.isRegex = true
        #expect(try LLMRules.compile(rule).regex.pattern == "  ")
        rule.isRegex = false
        #expect(throws: LLMRules.Issue.blank) { try LLMRules.compile(rule) }
    }

    @Test func previousRulesDecodeAndStylesPersist() throws {
        let original = LLMRules(glossary: [.init(expression: "A", translation: "B")],
                                conditions: [.init(name: "old", pattern: "(?i)hello", prompt: "world")])
        let stored = try JSONEncoder().encode(original)
        let suite = "test.rules.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(stored, forKey: "translation.llm.rules.v1")
        let llm = LLMController(stats: .init(), defaults: defaults)
        var decoded = try JSONDecoder().decode(LLMRules.self, from: stored)
        #expect(try decoded.compiled().conditions[0].regex.numberOfMatches(
            in: "HELLO", range: NSRange(location: 0, length: 5)) == 1)
        #expect(try decoded.compiled().style.isEmpty)
        decoded.styles = [.init(id: "custom", name: "Custom", prompt: "customized")]
        try llm.saveRules(decoded)
        llm.selectStyle("custom")
        let data = try #require(defaults.data(forKey: "translation.llm.rules.v1"))
        #expect(try JSONDecoder().decode(LLMRules.self, from: data).compiled().style == "customized")
    }

    @Test func httpCacheCoalescesAndIgnoresLateWrites() async throws {
        try await withHarness { store, llm, router, fake, _ in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let body = #"{"text":"Hello world","target_lang":"ZH"}"#
            await fake.setGenerating(true)
            let first = Task { await post(router, body) }
            try await eventually { await fake.prompts.count == 1 }
            let second = Task { await post(router, body, path: "/v1/translate") }
            try await eventually { llm.cache.requests == 2 }
            first.cancel()
            #expect(await first.value.status == 429)
            await fake.setGenerating(false)
            #expect(await second.value.status == 200)
            llm.executionTimeoutSeconds = 17
            try store.update { $0.port = 34561 }
            #expect(try decode(await post(router, body))["method"] as? String == "Free")
            #expect(await fake.prompts.count == 1)
            #expect(llm.cache.hits == 1 && llm.cache.count == 1)
            llm.selectStyle("casual")
            #expect(llm.cache.count == 0)
            await fake.setGenerating(true)
            let late = Task { await post(router, body) }
            try await eventually { await fake.prompts.count == 2 }
            llm.cache.clear()
            await fake.setGenerating(false)
            #expect(await late.value.status == 200)
            #expect(llm.cache.count == 0)
            #expect(await fake.prompts.last?.contains("朋友") == true)
            llm.cacheEnabled = false
            #expect(await post(router, body).status == 200)
            #expect(await fake.prompts.count == 3 && llm.cache.count == 0)
        }
    }

    @Test func inflightRequestsRespectBothTimeoutsButShareCompletedResults() async throws {
        try await withHarness { _, llm, router, fake, stats in
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let body = #"{"text":"Same input","target_lang":"ZH"}"#
            await fake.setGenerating(true)
            let first = Task { await post(router, body) }
            defer { first.cancel() }
            try await eventually { await fake.prompts.count == 1 }

            llm.queueTimeoutSeconds = 1
            let shorterWait = Task { await post(router, body) }
            defer { shorterWait.cancel() }
            try await eventually { await stats.snapshot().queued == 1 }
            llm.executionTimeoutSeconds = 3
            let shorterExecution = Task { await post(router, body) }
            defer { shorterExecution.cancel() }
            try await eventually { await stats.snapshot().queued == 2 }
            #expect(await shorterWait.value.status == 429)
            #expect(await shorterExecution.value.status == 429)
            await fake.setGenerating(false)
            #expect(await first.value.status == 200)
            #expect(await post(router, body).status == 200)
            #expect(llm.cache.hits == 1 && llm.cache.count == 1)
            #expect(await fake.prompts.count == 1)
        }
    }

    @Test func laterFlightDoesNotOverwriteFirstCachedResult() async throws {
        let cache = LLMCache()
        let key = LLMCache.Key(generation: cache.generation, model: "fixture", source: nil,
                               target: "ZH", texts: [Data("sample".utf8)])
        let gate = FakeWorker()
        await gate.setGenerating(true)
        let late = Task {
            try await cache.resolve(key, timing: .total(.seconds(30))) {
                _ = try await gate.translate(.init(prompt: "waiting", maxTokens: 5, greedy: true))
                return LLMTranslation(results: [.init(text: "later", detectedSourceCode: "EN")])
            }
        }
        defer { late.cancel() }
        try await eventually { await gate.prompts.count == 1 }
        _ = try await cache.resolve(key, timing: .total(.seconds(5))) {
            LLMTranslation(results: [.init(text: "first", detectedSourceCode: "EN")])
        }
        await gate.setGenerating(false)
        #expect(try await late.value.results.first?.text == "later")
        let hit = try await cache.resolve(key, timing: .total(.seconds(10))) {
            Issue.record("Expected a cache hit")
            return LLMTranslation(results: [])
        }
        #expect(hit.results.first?.text == "first")
    }

    @Test func cacheExpirationAndEviction() async throws {
        let cache = LLMCache(capacity: 670, ttl: .milliseconds(120))
        func read(_ text: String) async throws {
            let key = LLMCache.Key(generation: cache.generation, model: "demo", source: nil, target: "ZH", texts: [Data(text.utf8)])
            _ = try await cache.resolve(key, timing: .total(.seconds(1))) {
                LLMTranslation(results: [.init(text: text, detectedSourceCode: "EN")])
            }
        }
        for text in ["A", "B", "A", "C", "A", "B"] { try await read(text) }
        #expect(cache.count == 2 && cache.hits == 2)
        try await eventually { cache.count == 0 }
        #expect(cache.bytes == 0)
    }

    @Test func cacheBatchEvictionPreservesRecencyAndAccounting() async throws {
        let unit = 322 // 固定开销 320 + 1 字节原文 + 1 字节译文
        let cache = LLMCache(capacity: 8 * unit)
        func read(_ id: UInt8, units: Int = 1) async throws -> Bool {
            let key = LLMCache.Key(generation: cache.generation, model: "demo", source: nil, target: "ZH", texts: [Data([id])])
            let hits = cache.hits
            _ = try await cache.resolve(key, timing: .total(.seconds(1))) {
                let text = String(repeating: "a", count: 1 + (units - 1) * unit)
                return LLMTranslation(results: [.init(text: text, detectedSourceCode: "EN")])
            }
            return cache.hits > hits
        }
        for id in UInt8(0)..<8 { #expect(try await !read(id)) }
        for id in [UInt8(0), 3, 3] { #expect(try await read(id)) }
        #expect(try await !read(8, units: 5)) // 淘汰 1、2、4、5、6
        #expect(cache.count == 4 && cache.bytes == cache.capacity)
        for id in [UInt8(7), 0, 3, 8] { #expect(try await read(id)) }
        #expect(try await !read(1))
        #expect(try await !read(9, units: 8))
        #expect(cache.count == 1 && cache.bytes == cache.capacity)
        #expect(try await !read(10, units: 9))
        #expect(try await read(9))
        cache.clear()
        #expect(cache.count == 0 && cache.bytes == 0 && cache.hits == 0 && cache.requests == 0)
        #expect(try await !read(9))
        #expect(cache.count == 1 && cache.bytes == unit)
    }

    private func streamRequest(_ text: String, translate: Bool = true) throws -> HTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: [
            "model": LocalModel.builtin.id + (translate ? ":translate" : ""), "stream": true,
            "stream_options": ["include_usage": true], "target_lang": "ZH",
            "messages": [["role": "user", "content": text]]
        ])
        return HTTPRequest(method: "POST", path: "/v1/chat/completions", query: [:], headers: [:], body: body)
    }

    @Test func streamedLiteralsAreBatchedAndAwaitedBeforeGeneration() async throws {
        try await withHarness { store, llm, router, fake, _ in
            try store.update { $0.chatEnabled = true }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let prefix = String(repeating: "\n", count: 20_000)
                + "~~~\n" + String(repeating: "🌿", count: 5_000) + "\n~~~\n"
            let request = try streamRequest(prefix + "Begin")
            let slow = PausedStream()
            let task = Task { await router.handle(request, stream: slow.write) }
            defer { task.cancel() }
            try await eventually { slow.active == 1 }
            #expect(slow.frames.count == 1)
            #expect(await fake.prompts.isEmpty)
            slow.paused = false
            #expect(await task.value.status == 200)
            #expect(slow.peak == 1)
            let frames = String(decoding: slow.frames.reduce(Data(), +), as: UTF8.self)
            #expect(frames.hasSuffix("data: [DONE]\n\n"))
            #expect(frames.contains("total_tokens"))
            var contents: [String] = []
            for line in frames.components(separatedBy: "\n\n") where line.hasPrefix("data: {") {
                let object = try JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any]
                let choices = object?["choices"] as? [[String: Any]]
                let delta = choices?.first?["delta"] as? [String: String]
                if let value = delta?["content"], !value.isEmpty { contents.append(value) }
            }
            #expect(contents.count == 6)
            #expect(contents.allSatisfy { $0.utf8.count <= 8195 })
            #expect(contents.last == "译：Begin")
            #expect(contents.joined() == prefix + "译：Begin")
        }
    }

    @Test(arguments: [true, false])
    func blockedStreamReleasesQueueAfterCancellationOrTimeout(cancel: Bool) async throws {
        try await withHarness { store, llm, router, fake, stats in
            try store.update { $0.chatEnabled = true }
            llm.executionTimeoutSeconds = cancel ? 5 : 1
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let request = try streamRequest("\nWaiting")
            let slow = PausedStream()
            let task = Task { await router.handle(request, stream: slow.write) }
            defer { task.cancel() }
            try await eventually { slow.active == 1 }
            if cancel { task.cancel() }
            #expect(await task.value.status == 429)
            try await eventually { await stats.snapshot().running == 0 }
            #expect(slow.active == 0 && slow.frames.count == 1)
            #expect(await fake.prompts.isEmpty)
            #expect(await post(router, #"{"text":"Next","target_lang":"ZH"}"#).status == 200)
        }
    }

    @Test func loopbackStreamingResetCancelsAfterFirstChunk() async throws {
        try await withHarness { store, llm, router, fake, stats in
            try store.update { $0.chatEnabled = true }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router)
            defer { server.stop() }
            try await eventually { server.port != nil }
            let client = try LoopbackHTTPClient(port: #require(server.port))
            await fake.setGenerating(true)
            let request = try streamRequest("\nAfter first chunk")
            try client.post(String(decoding: request.body, as: UTF8.self), path: request.path)
            try await eventually { await fake.prompts.count == 1 }
            try client.reset()
            try await eventually { await fake.cancelledCalls == 1 }
            try await eventually { await stats.snapshot().running == 0 }
        }
    }

    @Test(arguments: ["content", "done", "zero", "none"])
    func loopbackStreamWriteDeadlineAndKeepAlive(block: String) async throws {
        try await withHarness { store, llm, router, fake, stats in
            try store.update { $0.chatEnabled = true }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let server = try LoopbackHTTPServer(router: router, streamWriteTimeout: 0.1) { data in
                switch block {
                case "content": data.range(of: Data("chat.completion.chunk".utf8)) != nil
                case "done": data.range(of: Data("data: [DONE]".utf8)) != nil
                case "zero": data == Data("0\r\n\r\n".utf8)
                default: false
                }
            }
            defer { server.stop() }
            try await eventually { server.port != nil }
            let client = try LoopbackHTTPClient(port: #require(server.port))
            let request = try streamRequest("\nHello")
            if block == "none" { await fake.setGenerating(true) }
            try client.post(String(decoding: request.body, as: UTF8.self), path: request.path)
            if block == "none" {
                // 生成间隔大于写入时限：上一次写入完成后应已取消计时器。
                try await eventually { await fake.prompts.count == 1 }
                try await Task.sleep(for: .milliseconds(200))
                await fake.setGenerating(false)
                try client.post(#"{"text":"Next","target_lang":"ZH"}"#, close: true)
            }
            let wire = try await client.readUntilClose()
            #expect(!wire.contains("408 Request Timeout"))
            #expect(wire.contains("chat.completion.chunk") == (block != "content"))
            #expect(wire.contains("data: [DONE]") == (block == "none" || block == "zero"))
            #expect(wire.contains("total_tokens") == wire.contains("data: [DONE]"))
            #expect(wire.contains("\r\n0\r\n\r\nHTTP/1.1 200") == (block == "none"))
            try await eventually { await stats.snapshot().running == 0 }
            #expect(await post(router, #"{"text":"Another","target_lang":"ZH"}"#).status == 200)
        }
    }

    @Test func chatAuthStreamingAndRulesAreIsolatedFromDeepLX() async throws {
        try await withHarness { store, llm, router, fake, _ in
            let path = "/v1/chat/completions"
            let id = LocalModel.builtin.id
            let input = #"{"model":"\#(id)","messages":[{"role":"user","content":[{"type":"text","text":"Hi"}]}],"stream":true,"stream_options":{"include_usage":true}}"#
            #expect(await post(router, input, path: path).status == 404)
            try store.update { $0.chatEnabled = true; $0.chatAuth = true; $0.chatKey = "fixture" }
            #expect(await post(router, input, path: path, authenticated: false).status == 401)
            #expect(await post(router, input, path: path).status == 503)
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            llm.selectStyle("formal")
            let denied = HTTPRequest(method: "GET", path: "/v1/models", query: ["token": "fixture"],
                                     headers: ["authorization": "DeepL-Auth-Key fixture"], body: Data())
            #expect(await router.handle(denied).status == 401)
            let stream = await post(router, input, path: path)
            let frames = String(decoding: stream.body, as: UTF8.self)
            #expect(stream.status == 200 && frames.contains("chat.completion.chunk") && frames.contains("Hi"))
            #expect(frames.hasSuffix("data: [DONE]\n\n") && frames.contains("total_tokens"))
            let translation = #"{"model":"\#(id):translate","messages":[{"role":"user","content":"old"},{"role":"developer","content":"context here"},{"role":"user","content":"new"}],"target_lang":"ZH"}"#
            for _ in 0..<2 {
                #expect(await post(router, translation, path: path).status == 200)
            }
            let prompts = await fake.prompts
            #expect(prompts.count == 3 && prompts.first == "")
            #expect(prompts[1].contains("context here") && prompts[1].contains("书面语") && prompts[1].hasSuffix("new"))
            #expect(llm.cache.count == 0)
            #expect(await post(router, #"{"text":"Hi","target_lang":"EN"}"#, authenticated: false).status == 200)
        }
    }

    @Test(arguments: [0, 1])
    func recheckRetainsPriorVerificationOnlyWhenWaiting(queueLimit: Int) async throws {
        let suite = "self-test-queue.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let other = LocalModel(id: "fixture/unverified", revision: "other", assets: [], architecture: "qwen2")
        defaults.set(try JSONEncoder().encode([other]), forKey: "translation.llm.models")
        let stats = ServerStats()
        let fake = FakeWorker()
        func controller() -> LLMController {
            LLMController(stats: stats, defaults: defaults, prepare: { _ in URL.temporaryDirectory },
                          makeQueue: { _ in
                              LLMQueue(stats: stats, queueLimit: queueLimit) { request, _ in try await fake.translate(request) }
                          }, selfTestTimeout: .milliseconds(250))
        }
        let llm = controller()
        let store = SettingsStore(defaults: defaults)
        try store.update { $0.chatEnabled = true }
        let handler = DeepLXHandler(store: store, llm: llm) { texts, _, _ in
            texts.map { TranslationResult(text: "Apple:\($0)", detectedSourceCode: "EN") }
        }
        let router = Router(handler: handler, authGuard: AuthGuard())
        llm.select(.llm)
        try await eventually { llm.actual == .llm }
        let verified = llm.current
        await fake.setGenerating(true)
        let busy = Task { await post(router, #"{"text":"Busy","target_lang":"ZH"}"#) }
        defer { busy.cancel() }
        try await eventually { await fake.prompts.count == 1 }

        llm.use(other)
        try await eventually { !llm.busy }
        #expect(llm.actual == .apple && !llm.current.verified)
        #expect(try decode(await post(router, #"{"text":"Check","target_lang":"ZH"}"#))["data"] as? String == "Apple:Check")
        llm.use(verified)
        try await eventually { !llm.busy }
        #expect(await fake.selfTests == 1)
        #expect(llm.actual == .llm && controller().current == verified)
        guard case .failed(let message) = llm.phase else { Issue.record("Expected a retry option"); return }
        #expect(message.contains("重试"))
        let list = HTTPRequest(method: "GET", path: "/v1/models", query: [:], headers: [:], body: Data())
        let models = try #require(try decode(await router.handle(list))["data"] as? [[String: Any]])
        #expect(models.compactMap { $0["id"] as? String } == verified.apiIDs)
        await fake.setGenerating(false)
        #expect(await busy.value.status == 200)
        let chat = #"{"model":"\#(verified.id)","messages":[{"role":"user","content":"Hi"}]}"#
        #expect(await post(router, chat, path: "/v1/chat/completions").status == 200)
        #expect(try decode(await post(router, #"{"text":"Check","target_lang":"ZH"}"#))["data"] as? String == "译：Check")
        llm.resume()
        try await eventually { llm.phase == .ready }
        #expect(await fake.selfTests == 2)

        // 自检已得到执行槽，生成阶段耗尽总时限应撤销旧验证。
        await fake.setTesting(true)
        llm.use(verified)
        try await eventually { !llm.busy }
        #expect(await fake.selfTests == 3)
        #expect(llm.actual == .apple && llm.exposed.isEmpty)
        #expect(!controller().current.verified && !llm.current.translates)
        #expect(await post(router, chat, path: "/v1/chat/completions").status == 503)
    }

    @Test func installedModelRecheckUpdatesBothCapabilitiesAndPersistsFailure() async throws {
        let suite = "recheck.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stats = ServerStats()
        let fake = FakeWorker()
        func controller() -> LLMController {
            LLMController(stats: stats, defaults: defaults, prepare: { _ in URL.temporaryDirectory },
                          makeQueue: { _ in LLMQueue(stats: stats) { request, _ in try await fake.translate(request) } })
        }
        let llm = controller()
        let store = SettingsStore(defaults: defaults)
        try store.update { $0.chatEnabled = true }
        let handler = DeepLXHandler(store: store, llm: llm) { _, _, _ in [] }
        let router = Router(handler: handler, authGuard: AuthGuard())
        let id = LocalModel.builtin.id
        func listed() async throws -> [String] {
            let request = HTTPRequest(method: "GET", path: "/v1/models", query: [:], headers: [:], body: Data())
            let body = try decode(await router.handle(request))
            return try #require(body["data"] as? [[String: Any]]).compactMap { $0["id"] as? String }
        }
        func direct(_ name: String) async -> Int {
            let body = #"{"model":"\#(name)","messages":[{"role":"user","content":"Hi"}]}"#
            return await post(router, body, path: "/v1/chat/completions").status
        }

        llm.select(.llm)
        try await eventually { llm.actual == .llm }
        #expect(try await listed() == [id, id + ":translate"])
        await fake.setTesting(true)
        llm.use(llm.current)
        try await eventually { await fake.selfTests == 2 }
        #expect(try await listed().isEmpty)
        #expect(await direct(id) == 503)
        llm.pause()
        #expect(controller().current.translates && llm.current.verified)

        await fake.setSelfTestReply(.init(stop: .failure))
        await fake.setTesting(false)
        llm.resume()
        try await eventually { !llm.busy }
        #expect(llm.actual == .apple)
        #expect(try await listed().isEmpty)
        #expect(await direct(id) == 503)
        #expect(await direct(id + ":translate") == 503)
        let saved = controller().current
        #expect(!saved.verified && !saved.translates)

        await fake.setSelfTestReply(.init(text: "Good morning", stop: .end))
        llm.resume()
        try await eventually { !llm.busy }
        #expect(llm.actual == .apple)
        #expect(try await listed() == [id])
        #expect(await direct(id) == 200)
        #expect(await direct(id + ":translate") == 503)

        await fake.setSelfTestReply(.init(text: "早上好", stop: .end))
        llm.resume()
        try await eventually { llm.actual == .llm }
        #expect(try await listed() == [id, id + ":translate"])
        #expect(controller().current.translates)
    }

    #if arch(arm64)
    private func stage(_ store: LLMModelStore, _ text: String) throws {
        try FileManager.default.createDirectory(at: store.staging, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: store.staging.appending(path: "model.safetensors"))
    }

    private func withModelFiles(
        _ test: @MainActor (LLMModelStore, UserDefaults, FakeWorker, @MainActor () -> LLMController) async throws -> Void
    ) async throws {
        let suite = "models.\(UUID())"
        let root = URL.temporaryDirectory.appending(path: suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let assets: [LLMModelStore.Asset] = [.init(name: "model.safetensors", bytes: 3, sha256: nil)]
        let store = LLMModelStore(root: root, assets: assets)
        let fake = FakeWorker()
        try await test(store, defaults, fake) {
            let stats = ServerStats()
            return LLMController(stats: stats, defaults: defaults, modelStore: store, makeQueue: { _ in
                LLMQueue(stats: stats) { request, _ in try await fake.translate(request) }
            })
        }
    }

    @Test(arguments: [true, false])
    func stalledEndFrameAllowsReplacementAndDeletion(translate: Bool) async throws {
        try await withModelFiles { store, defaults, _, controller in
            let llm = controller()
            let settings = SettingsStore(defaults: defaults)
            try settings.update { $0.chatEnabled = true }
            let handler = DeepLXHandler(store: settings, llm: llm) { _, _, _ in [] }
            let router = Router(handler: handler, authGuard: AuthGuard())
            llm.select(.llm)
            try stage(store, "old")
            llm.download(.builtin)
            try await eventually { llm.actual == .llm }
            let request = try streamRequest("Hello", translate: translate)
            let end = PausedStream()
            let task = Task {
                await router.handle(request, stream: { data in
                    if data.range(of: Data("data: [DONE]".utf8)) != nil { try await end.write(data) }
                })
            }
            defer { task.cancel() }
            try await eventually { end.active == 1 }
            try stage(store, "new")
            llm.download(llm.current)
            try await eventually { !llm.busy }
            #expect(try Data(contentsOf: store.installed.appending(path: "model.safetensors")) == Data("new".utf8))
            #expect(await router.handle(request).status == 200)
            llm.deleteModel()
            try await eventually { llm.phase == .removed }
            #expect(!store.isInstalled && end.active == 1)
            end.paused = false
            #expect(await task.value.status == 200)
        }
    }

    @Test func deletedModelResumesNewRevisionAfterRestart() async throws {
        try await withModelFiles { store, _, fake, controller in
            let id = "fixture/versioned"
            let a = LocalModel(id: id, revision: "A", assets: [.init(name: "model.safetensors", bytes: 3, sha256: nil)],
                               architecture: "qwen2")
            let b = LocalModel(id: id, revision: "B", assets: [.init(name: "model.safetensors", bytes: 6, sha256: nil)],
                               architecture: "qwen3")
            let llm = controller()
            llm.select(.llm)
            try stage(a.store(in: store), "old")
            llm.download(a)
            try await eventually { !llm.busy }
            let installed = try #require(llm.exposed.first { $0.id == id })
            try stage(b.store(in: store), "failed")
            await fake.setFailing(true)
            llm.download(b)
            try await eventually { !llm.busy }
            #expect(controller().exposed == [installed])
            #expect(llm.hasPartial(b))
            await fake.setFailing(false)
            llm.deleteModel(installed)
            try await eventually { !llm.busy }
            #expect(llm.installed.isEmpty)

            // 用本地片段模拟暂停与续传，全程不连接外部仓库。
            try stage(b.store(in: store), "new")
            llm.download(b)
            llm.pause()
            let restored = controller()
            restored.restoreSelection()
            let pending = try #require(restored.models.first { $0.id == id })
            try #require(pending == b && restored.hasPartial(pending))
            #expect(restored.exposed.isEmpty)
            let file = pending.store(in: store).staging.appending(path: "model.safetensors")
            let handle = try FileHandle(forWritingTo: file)
            #expect(try handle.seekToEnd() == 3)
            try handle.write(contentsOf: Data("est".utf8))
            try handle.close()
            restored.download(pending)
            try await eventually { !restored.busy }
            #expect(restored.exposed.first?.revision == "B")
            #expect(!restored.hasPartial(b))
            #expect(try Data(contentsOf: restored.directory(b).appending(path: "model.safetensors")) == Data("newest".utf8))
        }
    }

    @Test func manualDownloadActivationReplacementAndNamedModel() async throws {
        try await withModelFiles { store, defaults, fake, controller in
            let llm = controller()
            let other = LocalModel(id: "fixture/second", revision: "other-version",
                                   assets: [.init(name: "model.safetensors", bytes: 3, sha256: nil)], architecture: "qwen2")
            let settings = SettingsStore(defaults: defaults)
            try settings.update { $0.chatEnabled = true }
            let handler = DeepLXHandler(store: settings, llm: llm) { _,_,_ in [] }
            let router = Router(handler: handler, authGuard: AuthGuard())
            llm.select(.llm)
            #expect(llm.phase == .removed && llm.actual == .apple)
            #expect(!FileManager.default.fileExists(atPath: store.staging.path))
            try stage(store, "abc")
            llm.download(.builtin)
            try await eventually { llm.actual == .llm }
            try stage(other.store(in: store), "def")
            llm.download(other)
            try await eventually { !llm.busy }
            #expect(llm.exposed.count == 2)
            let body = #"{"model":"fixture/second","messages":[{"role":"user","content":"Hi"}]}"#
            #expect(await post(router, body, path: "/v1/chat/completions").status == 200)
            #expect(await fake.directories.last == other.store(in: store).installed)
            #expect(llm.defaultID == LocalModel.builtin.id)
            llm.use(other)
            try await eventually { llm.actual == .llm }
            #expect(llm.current.id == other.id)
            llm.use(.builtin)
            try await eventually { llm.actual == .llm }
            try stage(store, "bad")
            await fake.setFailing(true)
            llm.download(llm.current)
            try await eventually { !llm.busy }
            #expect(llm.actual == .llm)
            #expect(llm.exposed.contains(llm.current) && llm.current.translates)
            #expect(try Data(contentsOf: store.installed.appending(path: "model.safetensors")) == Data("abc".utf8))
            await fake.setFailing(false)
            try stage(store, "new")
            llm.download(llm.current)
            try await eventually { !llm.busy }
            #expect(llm.phase == .ready)
            #expect(try Data(contentsOf: store.installed.appending(path: "model.safetensors")) == Data("new".utf8))
            llm.deleteModel(other)
            try await eventually { !llm.busy }
            #expect(llm.installed.count == 1)
            llm.deleteModel()
            try await eventually { llm.phase == .removed }
            #expect(llm.actual == .apple)
        }
    }
    #endif

    private func segment(_ text: String) throws -> LLMFormat.Segment? {
        try LLMFormat.split(text).compactMap { if case .text(let segment) = $0 { segment } else { nil } }.first
    }

    private func simplify(_ source: String) async throws -> String {
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "ZH-HANT", target: target)
        #expect(!document.needsModel)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: false
        ) { _ in
            Issue.record("A confirmed Chinese script conversion should stay local.")
            return LLMWorkerReply(stop: .failure)
        }
        return try #require(result.results.first?.text)
    }

    private func eventually(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func withHarness(
        queueLimit: Int = LLMQueue.defaultQueueLimit,
        _ test: @MainActor (SettingsStore, LLMController, Router, FakeWorker, ServerStats) async throws -> Void
    ) async throws {
        let suite = "in.ckyl.applemtdeeplx.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        let stats = ServerStats()
        let fake = FakeWorker()
        let llm = LLMController(stats: stats, defaults: defaults,
                                prepare: { _ in try await fake.prepare() },
                                makeQueue: { _ in
                                    LLMQueue(stats: stats, queueLimit: queueLimit) { request, _ in
                                        try await fake.translate(request)
                                    }
                                },
                                languages: { ["zh-Hans-CN", "en-US"] })
        llm.restoreSelection()
        let handler = DeepLXHandler(store: store, llm: llm) { texts, _, _ in
            texts.map { TranslationResult(text: "Apple:\($0)", detectedSourceCode: "EN") }
        }
        let router = Router(handler: handler, authGuard: AuthGuard())
        #expect(llm.actual == .apple)
        #expect(await fake.preparations == 0)
        defer { llm.select(.apple) }
        try await test(store, llm, router, fake, stats)
    }

    private func post(
        _ router: Router, _ text: String, path: String = "/translate", authenticated: Bool = true,
        contentType: String = "application/json"
    ) async -> HTTPResponse {
        var headers = ["content-type": contentType]
        if authenticated { headers["authorization"] = "Bearer fixture" }
        return await router.handle(HTTPRequest(method: "POST", path: path, query: [:], headers: headers, body: Data(text.utf8)))
    }

    private func decode(_ response: HTTPResponse) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
}

@MainActor
private final class PausedStream {
    var paused = true
    var frames: [Data] = []
    var active = 0
    var peak = 0

    func write(_ data: Data) async throws {
        active += 1
        defer { active -= 1 }
        peak = max(peak, active)
        frames.append(data)
        while paused { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private actor FakeWorker {
    private var testing = false
    private var selfTestReply = LLMWorkerReply(text: "早上好。", stop: .end)
    func setTesting(_ value: Bool) { testing = value }
    func setSelfTestReply(_ reply: LLMWorkerReply) { selfTestReply = reply }

    var directories = [URL]()
    var preparations = 0
    var selfTests = 0
    var prompts: [String] = []
    var greedy: [Bool] = []
    var cancelledCalls = 0
    private var preparing = false
    private var generating = false
    private var failing = false
    private var holdingCancelledWorker = false
    private var exitWaiter: CheckedContinuation<Void, Never>?

    func setPreparing(_ value: Bool) { preparing = value }
    func setGenerating(_ value: Bool) { generating = value }
    func setFailing(_ value: Bool) { failing = value }
    func holdCancelledWorker(_ value: Bool) {
        holdingCancelledWorker = value
        if !value {
            exitWaiter?.resume()
            exitWaiter = nil
        }
    }

    func prepare() async throws -> URL {
        preparations += 1
        while preparing { try await Task.sleep(for: .milliseconds(2)) }
        return URL.temporaryDirectory
    }

    func translate(_ request: LLMWorkerRequest) async throws -> LLMWorkerReply {
        if let directory = request.directory { directories.append(directory) }
        if request.prompt.hasSuffix("Good morning.") {
            if failing && request.directory?.lastPathComponent.hasSuffix(".partial") == true { return .init(stop: .failure) }
            selfTests += 1
            while testing { try await Task.sleep(for: .milliseconds(2)) }
            return selfTestReply
        }
        prompts.append(request.prompt)
        greedy.append(request.greedy)
        if let text = request.messages?.last?.content {
            try await request.onDelta?(text)
            return .init(text: text, stop: .end, inputTokens: 1, outputTokens: 1)
        }
        do {
            while generating { try await Task.sleep(for: .milliseconds(2)) }
        } catch {
            cancelledCalls += 1
            if holdingCancelledWorker { await withCheckedContinuation { exitWaiter = $0 } }
            throw error
        }
        if failing { return LLMWorkerReply(text: "漏掉占位符", stop: .end) }
        let body = request.prompt.components(separatedBy: "\n\n").last ?? ""
        return LLMWorkerReply(text: "译：\(body)", stop: .end)
    }
}
