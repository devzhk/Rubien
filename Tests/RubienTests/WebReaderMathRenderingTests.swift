#if os(macOS)
import Foundation
import JavaScriptCore
import XCTest
@testable import Rubien

final class WebReaderMathRenderingTests: XCTestCase {
    func testAutoRenderConfigurationIncludesKatexDisplayEnvironments() {
        let expectedEnvironments = [
            "equation", "equation*", "align", "align*", "alignat", "alignat*",
            "gather", "gather*", "CD",
        ]

        XCTAssertEqual(WebReaderMathRendering.displayEnvironments, expectedEnvironments)

        let javaScript = WebReaderMathRendering.autoRenderDelimiterEntriesJavaScript
        for environment in expectedEnvironments {
            XCTAssertTrue(
                javaScript.contains(#"left: '\\begin{\#(environment)}'"#),
                "Missing opening delimiter for \(environment)"
            )
            XCTAssertTrue(
                javaScript.contains(#"right: '\\end{\#(environment)}'"#),
                "Missing closing delimiter for \(environment)"
            )
        }
    }

    func testAutoRenderConfigurationKeepsLegacyTextDelimiters() {
        let javaScript = WebReaderMathRendering.autoRenderDelimiterEntriesJavaScript

        XCTAssertTrue(javaScript.contains("left: '$$'"))
        XCTAssertTrue(javaScript.contains("left: '$'"))
        XCTAssertTrue(javaScript.contains(#"left: '\\['"#))
        XCTAssertTrue(javaScript.contains(#"left: '\\('"#))
    }

    func testAutoRenderConfigurationDoesNotDescendIntoNativeMathML() {
        XCTAssertTrue(WebReaderMathRendering.autoRenderIgnoredTags.contains("math"))
        XCTAssertTrue(
            WebReaderMathRendering.autoRenderIgnoredTagEntriesJavaScript.contains("'math'")
        )
    }

    func testAutoRenderConfigurationDecodesToSingleBackslashRuntimeDelimiters() throws {
        let context = try XCTUnwrap(JSContext())
        let expression = "JSON.stringify([\(WebReaderMathRendering.autoRenderDelimiterEntriesJavaScript)])"
        let value = context.evaluateScript(expression)

        XCTAssertNil(context.exception)
        let json = try XCTUnwrap(value?.toString())
        let delimiters = try JSONDecoder().decode([Delimiter].self, from: Data(json.utf8))

        XCTAssertEqual(
            delimiters.first(where: { $0.left == #"\begin{equation}"# }),
            Delimiter(left: #"\begin{equation}"#, right: #"\end{equation}"#, display: true)
        )
        XCTAssertEqual(
            delimiters.first(where: { $0.left == #"\("# }),
            Delimiter(left: #"\("#, right: #"\)"#, display: false)
        )
    }

    func testLegacyDisplayMathNormalizationBridgesHTMLBreakInsideEnvironment() {
        let html = #"<p>before<br> \begin{equation}a \\ <br class="source-break" /> b\end{equation} <br>after</p>"#

        let normalized = WebReaderMathRendering.normalizingLegacyDisplayMath(in: html)

        let expectedMath = #"\begin{equation}a \\ "# + "\n" + #" b\end{equation}"#
        XCTAssertTrue(normalized.contains(expectedMath))
        XCTAssertTrue(normalized.hasPrefix("<p>before<br> "))
        XCTAssertTrue(normalized.hasSuffix(" <br>after</p>"))
        XCTAssertFalse(normalized.contains("source-break"))
    }

    func testLegacyDisplayMathNormalizationLeavesBreaksOutsideEnvironmentUntouched() {
        let html = #"<p>\begin{itemize}a<br>b\end{itemize}</p>"#

        XCTAssertEqual(WebReaderMathRendering.normalizingLegacyDisplayMath(in: html), html)
    }

    func testLegacyDisplayMathNormalizationConsumesQuotedGreaterThanInBreakAttributes() {
        let html = #"<p>\begin{equation}a<br title="> <em>must stay inert</em>" data-note='x > y'>b\end{equation}</p>"#

        let normalized = WebReaderMathRendering.normalizingLegacyDisplayMath(in: html)

        XCTAssertEqual(normalized, #"<p>\begin{equation}a"# + "\n" + #"b\end{equation}</p>"#)
        XCTAssertFalse(normalized.contains("<em>"))
        XCTAssertFalse(normalized.contains("must stay inert"))
    }

    func testLegacyDisplayMathNormalizationLeavesBreakLikeCustomElementsUntouched() {
        let inputs = [
            #"<p>\begin{equation}a<br-custom>b\end{equation}</p>"#,
            #"<p>\begin{equation}a<br"# + "\u{00A0}" + #"custom>b\end{equation}</p>"#,
        ]

        for html in inputs {
            XCTAssertEqual(WebReaderMathRendering.normalizingLegacyDisplayMath(in: html), html)
        }
    }

    func testLatexPreprocessorRemovesNonvisualLabelsOnly() throws {
        let context = try XCTUnwrap(JSContext())
        let script = """
        \(WebReaderMathRendering.latexPreprocessorFunctionJavaScript)
        JSON.stringify([
          rubienPrepareLatexForRendering('\\\\begin{equation}x\\\\label{eq:x}\\\\end{equation}'),
          rubienPrepareLatexForRendering('\\\\text{label remains}\\\\ref{eq:x}'),
          rubienPrepareLatexForRendering('x\\\\label {eq:spaced} + y')
        ]);
        """

        let value = context.evaluateScript(script)

        XCTAssertNil(context.exception)
        let json = try XCTUnwrap(value?.toString())
        XCTAssertEqual(
            try JSONDecoder().decode([String].self, from: Data(json.utf8)),
            [#"\begin{equation}x\end{equation}"#, #"\text{label remains}\ref{eq:x}"#, "x + y"]
        )
    }

    func testLossyMathMLConversionGetsRepairedAndKeepsItsEquationLabel() throws {
        let results = try evaluateJSONArray(of: String?.self, #"""
        [
          rubienNumberLatexFromMathML(
            rubienPrepareLatexForRendering(
              '(\\text{4}) \\underset{x , y}{min} a x^{- p} + b y^{- q} \\text{s}.\\text{t}. x + y = 1'),
            mathWithRows(['(4)'])),
          rubienNumberLatexFromMathML('\\begin{equation}\\min_{x,y} f(x)\\end{equation}', mathWithRows(['(4)'])),
          rubienNumberLatexFromMathML('\\begin{equation}x\\end{equation}', flattenedMath('(1)')),
          rubienNumberLatexFromMathML('\\begin{equation}x\\end{equation}', mathWithRows(['[4]']))
        ]
        """#, prelude: Self.mathMLStubs)

        XCTAssertEqual(results, [
            #"\underset{x , y}{\min} a x^{- p} + b y^{- q} \qquad\text{s.t.}\qquad x + y = 1\tag{4}"#,
            #"\begin{equation*}\min_{x,y} f(x)\tag{4}\end{equation*}"#,
            #"\begin{equation*}x\tag{1}\end{equation*}"#,
            nil,
        ])
    }

    func testDataLatexRerenderOnlyReplacesSuccessfulKatexOutput() throws {
        let context = try XCTUnwrap(JSContext())
        let script = """
        \(WebReaderMathRendering.latexPreprocessorFunctionJavaScript)
        function attemptRender(shouldThrow) {
          const mathEl = {
            replaced: false,
            replaceWith: function (_) { this.replaced = true; }
          };
          const span = {};
          const latex = shouldThrow ? 'invalid' : 'valid';
          const displayMode = false;
          const katex = {
            render: function (_, _, options) {
              if (shouldThrow && options.throwOnError) {
                throw new Error('invalid preserved LaTeX');
              }
            }
          };
          \(WebReaderMathRendering.dataLatexRenderAttemptJavaScript)
          return mathEl.replaced;
        }
        JSON.stringify([attemptRender(false), attemptRender(true)]);
        """

        let value = context.evaluateScript(script)

        XCTAssertNil(context.exception)
        let json = try XCTUnwrap(value?.toString())
        XCTAssertEqual(try JSONDecoder().decode([Bool].self, from: Data(json.utf8)), [true, false])
    }

    func testDataLatexRerenderKeepsSemanticMathMLUnlessColorStylingNeedsKatex() throws {
        let context = try XCTUnwrap(JSContext())
        let script = """
        \(WebReaderMathRendering.latexPreprocessorFunctionJavaScript)
        function attemptRender(latex, children) {
          const mathEl = {
            children: children,
            replaced: false,
            replaceWith: function (_) { this.replaced = true; }
          };
          const span = {};
          const displayMode = true;
          let katexCalls = 0;
          const katex = {
            render: function () { katexCalls++; }
          };
          \(WebReaderMathRendering.dataLatexRenderAttemptJavaScript)
          return [mathEl.replaced ? 1 : 0, katexCalls];
        }
        JSON.stringify([
          attemptRender('F_{arch} sim N^{-gamma}', [{ localName: 'mtable' }]),
          attemptRender('\\\\textcolor{red}{x}', [{ localName: 'mrow' }]),
          attemptRender('x + y', [])
        ]);
        """

        let value = context.evaluateScript(script)

        XCTAssertNil(context.exception)
        let json = try XCTUnwrap(value?.toString())
        XCTAssertEqual(
            try JSONDecoder().decode([[Int]].self, from: Data(json.utf8)),
            [[0, 0], [1, 1], [1, 1]]
        )
    }

    func testAuthorTeXDetectionRejectsLatexRebuiltFromMathML() throws {
        let results = try evaluateJSONArray(of: Bool.self, #"""
        [
          rubienLatexIsAuthorSource('\\begin{equation}x\\end{equation}'),
          rubienLatexIsAuthorSource('\\begin{gather*}a \\\\ b\\end{gather*}'),
          rubienLatexIsAuthorSource('\\begin{aligned}a &= b\\end{aligned}'),
          rubienLatexIsAuthorSource('x \\tag{2}'),
          rubienLatexIsAuthorSource('(\\text{6}) \\begin{matrix}L & = A \\\\ & + B\\end{matrix}'),
          rubienLatexIsAuthorSource('L & = A \\\\ & + B'),
          rubienLatexIsAuthorSource('(\\text{1}) a x^{p} \\geq 2')
        ]
        """#)

        XCTAssertEqual(results, [true, true, true, true, false, false, false])
    }

    func testEquationLabelsBecomeExplicitTagsInStarredEnvironments() throws {
        let results = try evaluateJSONArray(of: String?.self, #"""
        [
          rubienApplyEquationLabels(
            '\\begin{equation}\\begin{aligned}L &= A \\\\ &\\qquad + B\\end{aligned}\\end{equation}', ['6']),
          rubienApplyEquationLabels(
            '\\begin{gather}a \\\\ b \\\\[3pt] \\begin{cases} c \\\\ d \\end{cases}\\end{gather}',
            ['21', '22', '23']),
          rubienApplyEquationLabels('\\begin{align}a &= b \\notag \\\\ &= c\\end{align}', [null, '3']),
          rubienApplyEquationLabels('\\begin{align}a &= b \\\\ &= c\\end{align}', []),
          rubienApplyEquationLabels('\\begin{gather}a \\\\ b \\\\ \\end{gather}', ['1', '2']),
          rubienApplyEquationLabels('\\begin{alignat}{2}a &= b \\tag{A}\\end{alignat}', ['A']),
          rubienApplyEquationLabels('\\begin{aligned}a &= b\\end{aligned}', ['9']),
          rubienApplyEquationLabels(
            '\\begin{align}a &= [0,1) \\\\ [1,2) &= b \\\\ c &= d]\\end{align}', ['1', '2', '3']),
          rubienApplyEquationLabels('\\begin{gather}a \\\\ b\\end{gather}', ['1']),
          rubienApplyEquationLabels('\\begin{aligned}a \\\\ b\\end{aligned}', ['1', '2']),
          rubienApplyEquationLabels('\\begin{align}a &= b \\\\ c &= d\\end{align}.', []),
          rubienApplyEquationLabels('% main result\n\\begin{equation}x\\end{equation}', [])
        ]
        """#)

        XCTAssertEqual(results, [
            #"\begin{equation*}\begin{aligned}L &= A \\ &\qquad + B\end{aligned}\tag{6}\end{equation*}"#,
            #"\begin{gather*}a \tag{21}\\ b \tag{22}\\[3pt] \begin{cases} c \\ d \end{cases}\tag{23}\end{gather*}"#,
            #"\begin{align*}a &= b \notag \\ &= c\tag{3}\end{align*}"#,
            #"\begin{align*}a &= b \\ &= c\end{align*}"#,
            #"\begin{gather*}a \tag{1}\\ b \tag{2}\end{gather*}"#,
            #"\begin{alignat*}{2}a &= b \tag{A}\end{alignat*}"#,
            #"\begin{aligned}a &= b\end{aligned}\tag{9}"#,
            #"\begin{align*}a &= [0,1) \tag{1}\\ [1,2) &= b \tag{2}\\ c &= d]\tag{3}\end{align*}"#,
            nil,
            nil,
            nil,
            nil,
        ])
    }

    func testDataLatexRerenderMovesSourceEquationLabelsIntoKatex() throws {
        let results = try evaluateJSONArray(of: [String?].self, #"""
        (function () {
          function attemptRender(latex, mathEl, renderedText) {
            mathEl.replaced = false;
            mathEl.replaceWith = function (_) { this.replaced = true; };
            const span = {
              querySelector: function () {
                return { textContent: renderedText, querySelectorAll: function () { return []; } };
              }
            };
            const displayMode = true;
            let rendered = null;
            const katex = { render: function (tex) { rendered = tex; } };
            \#(WebReaderMathRendering.dataLatexRenderAttemptJavaScript)
            return [mathEl.replaced ? 'replaced' : 'native', rendered];
          }
          const authorTeX = '\\begin{equation}\\begin{aligned}L &= A\\end{aligned}\\label{eq:x}\\end{equation}';
          return [
            attemptRender(authorTeX, mathWithRows(['(6)'], '(6)L=A'), 'L=A'),
            attemptRender(authorTeX, flattenedMath('(6)', 'L=A(6)'), 'L=A'),
            attemptRender('(\\text{6}) \\begin{matrix}L & = A\\end{matrix}', mathWithRows(['(6)'], '(6)L=A'), 'L=A'),
            attemptRender(authorTeX, mathWithRows([''], 'L=A'), 'L=A'),
            attemptRender('\\begin{equation}\\P(X)\\end{equation}', mathWithRows(['(1)'], '(1)P(X)'), '¶(X)'),
            attemptRender('% note\n\\begin{equation}x\\end{equation}', mathWithRows([], 'x'), 'x')
          ];
        })()
        """#, prelude: Self.mathMLStubs)

        let tagged = #"\begin{equation*}\begin{aligned}L &= A\end{aligned}\tag{6}\end{equation*}"#
        XCTAssertEqual(results, [
            ["replaced", tagged],
            ["replaced", tagged],
            ["native", nil],
            ["native", nil],
            ["native", #"\begin{equation*}\P(X)\tag{1}\end{equation*}"#],
            ["native", nil],
        ])
    }

    func testBundledKatexRendersTransferredEquationLabelsWithoutAutoNumbers() throws {
        let katexURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Rubien/Resources/katex.min.js")
        let rendered = try evaluateJSONArray(of: Rendered.self, #"""
        [
          ['\\begin{equation}\\begin{aligned}L &= A \\\\ &\\qquad + B\\end{aligned}\\end{equation}', ['6']],
          ['\\begin{gather}a \\\\ b \\\\ c\\end{gather}', ['21', null, '23']]
        ].map(function (example) {
          const tex = rubienApplyEquationLabels(example[0], example[1]);
          const html = katex.renderToString(tex, { displayMode: true, throwOnError: true });
          const visible = html.slice(html.indexOf('katex-html'));
          const tags = visible.slice(visible.indexOf('class="tag"'))
            .replace(/^[^>]*>/, '').replace(/<[^>]+>/g, '')
            .split(String.fromCharCode(0x200b)).join('');
          return { tags: tags, autoNumbers: (visible.match(/class="eqn-num"/g) || []).length };
        })
        """#, prelude: try String(contentsOf: katexURL, encoding: .utf8))

        XCTAssertEqual(rendered, [Rendered(tags: "(6)", autoNumbers: 0), Rendered(tags: "(21)(23)", autoNumbers: 0)])
    }

    func testNativeEquationLabelsMoveToTheMarginOfDisplayMath() throws {
        let results = try evaluateJSONArray(of: String.self, #"""
        (function () {
          function place(math) {
            const placed = rubienPlaceNativeEquationLabels(el('div', {}, [math])).length;
            return placed + ' ' + serialize(math.firstElementChild);
          }
          return [
            // MathJax's assistive MathML, as Readability clips keep it: the
            // number is the first cell, in front of the equation.
            place(el('math', { display: 'block' }, [
              el('mtable', { displaystyle: 'true' }, [
                el('mlabeledtr', { id: 'mjx-eqn-1' }, [
                  el('mtd', {}, [el('mtext', {}, ['(1)'])]), ' ',
                  el('mtd', {}, [el('mi', {}, ['a'])])
                ])
              ])
            ])),
            // Unnumbered rows keep their columns lined up with numbered ones.
            place(el('math', { display: 'block' }, [
              el('mtable', {}, [
                el('mlabeledtr', {}, [el('mtd', {}, [el('mtext', {}, ['(3)'])]), el('mtd', {}, ['L']), el('mtd', {}, ['=A'])]),
                el('mtr', {}, [el('mtd', {}), el('mtd', {}, ['=B'])])
              ])
            ])),
            // Numbers the page put on the left stay on the left.
            place(el('math', { display: 'block' }, [
              el('mtable', { side: 'left' }, [
                el('mlabeledtr', {}, [el('mtd', {}, [el('mtext', {}, ['(2)'])]), el('mtd', {}, ['x'])])
              ])
            ])),
            place(el('math', { display: 'block' }, [
              el('mtable', { side: 'leftoverlap' }, [
                el('mlabeledtr', {}, [el('mtd', {}, [el('mtext', {}, ['(8)'])]), el('mtd', {}, ['z'])])
              ])
            ])),
            // Defuddle's flattened one-row form becomes a table again.
            place(el('math', { display: 'block' }, [
              el('mrow', {}, [el('mi', {}, ['x']), el('mspace', { width: '2em' }), el('mtext', {}, ['(6)'])])
            ])),
            place(el('math', { display: 'block' }, [
              el('semantics', {}, [
                el('mrow', {}, [el('mi', {}, ['y']), el('mspace', { width: '2em' }), el('mtext', {}, ['(7)'])]),
                el('annotation', {}, ['y'])
              ])
            ]))
          ];
        })()
        """#, prelude: Self.fakeMathMLDocument + WebReaderMathRendering.nativeEquationLabelFunctionJavaScript)

        XCTAssertEqual(results, [
            #"1 mtable[displaystyle=true].numbered(mtr[id=mjx-eqn-1](mtd.pad mtd(mi("a")) mtd.label(mtext("(1)"))))"#,
            #"1 mtable.numbered(mtr(mtd.pad mtd("L") mtd("=A") mtd.label(mtext("(3)"))) mtr(mtd.pad mtd mtd("=B") mtd.label))"#,
            #"1 mtable[side=left].numbered(mtr(mtd.label(mtext("(2)")) mtd("x") mtd.pad))"#,
            #"1 mtable[side=leftoverlap].numbered(mtr(mtd.label(mtext("(8)")) mtd("z") mtd.pad))"#,
            #"1 mtable[displaystyle=true].numbered(mtr(mtd.pad mtd(mi("x")) mtd.label(mtext("(6)"))))"#,
            #"1 semantics(mtable[displaystyle=true].numbered(mtr(mtd.pad mtd(mi("y")) mtd.label(mtext("(7)")))) annotation("y"))"#,
        ])
    }

    func testNativeEquationLabelsLeaveOtherMathAlone() throws {
        let results = try evaluateJSONArray(of: String.self, #"""
        (function () {
          function numbered() {
            return el('mtable', {}, [
              el('mlabeledtr', {}, [el('mtd', {}, [el('mtext', {}, ['(1)'])]), el('mtd', {}, ['a'])])
            ]);
          }
          function place(root, math) {
            const before = serialize(math);
            const placed = rubienPlaceNativeEquationLabels(root).length;
            return placed + (serialize(math) === before ? ' unchanged' : ' changed');
          }
          const inline = el('math', {}, [numbered()]);
          const katexCopy = el('math', { display: 'block' }, [numbered()]);
          // `\qquad\text{(for all x)}` flattens like a label but is prose.
          const trailingText = el('math', { display: 'block' }, [
            el('mrow', {}, [el('mi', {}, ['x']), el('mspace', { width: '2em' }), el('mtext', {}, ['(for all x)'])])
          ]);
          const noLabelCell = el('math', { display: 'block' }, [
            el('mtable', {}, [el('mlabeledtr', {}, [el('mi', {}, ['(1)']), el('mtd', {}, ['a'])])])
          ]);
          // Moving the number would reorder the text a highlight is anchored to.
          const highlighted = el('math', { display: 'block' }, [
            el('mtable', {}, [
              el('mlabeledtr', {}, [
                el('mtd', {}, [el('mtext', {}, [el('span', { 'data-annotation-id': '7' }, ['(1)'])])]),
                el('mtd', {}, ['a'])
              ])
            ])
          ]);
          const placedOnce = el('math', { display: 'block' }, [numbered()]);
          rubienPlaceNativeEquationLabels(el('div', {}, [placedOnce]));
          return [
            place(el('div', {}, [inline]), inline),
            place(el('div', {}, [el('span', { class: 'katex' }, [katexCopy])]), katexCopy),
            place(el('div', {}, [trailingText]), trailingText),
            place(el('div', {}, [noLabelCell]), noLabelCell),
            place(el('div', {}, [highlighted]), highlighted),
            place(el('div', {}, [placedOnce]), placedOnce)
          ];
        })()
        """#, prelude: Self.fakeMathMLDocument + WebReaderMathRendering.nativeEquationLabelFunctionJavaScript)

        XCTAssertEqual(results, Array(repeating: "0 unchanged", count: 6))
    }

    /// Minimal stand-ins for preserved MathML: a table whose rows are numbered
    /// with `<mlabeledtr>` (MathJax's assistive MathML), and the one-row form
    /// Defuddle 0.19+ flattens to `<mrow>…<mspace width="2em"/>(n)</mrow>`.
    private static let mathMLStubs = #"""
    function mathWithRows(labels, text) {
      const table = { localName: 'mtable', children: [] };
      labels.forEach(function (label) {
        table.children.push({
          localName: label === null ? 'mtr' : 'mlabeledtr',
          parentElement: table,
          firstElementChild: { textContent: label }
        });
      });
      return {
        children: [table], firstElementChild: table, textContent: text || '',
        querySelector: function () { return null; },
        querySelectorAll: function (selector) {
          return selector !== 'mlabeledtr' ? [] : table.children.filter(function (row) {
            return row.localName === 'mlabeledtr';
          });
        }
      };
    }
    function flattenedMath(label, text) {
      const spacer = {
        localName: 'mspace', getAttribute: function (name) { return name === 'width' ? '2em' : null; }
      };
      const row = {
        localName: 'mrow',
        lastElementChild: { localName: 'mtext', textContent: label, previousElementSibling: spacer }
      };
      return {
        children: [row], firstElementChild: row, textContent: text || '',
        querySelector: function () { return null; },
        querySelectorAll: function () { return []; }
      };
    }
    """#

    /// Just enough of a DOM for the native label pass: MathML elements built
    /// with `el(name, attributes, children)` (strings become text nodes),
    /// selectors of the form `name`, `name[attr="value"]` and `[attr]`, and
    /// `serialize` as `name[attr=value].class(children)`, with Rubien's label
    /// classes shortened to `.pad`, `.label` and `.numbered`.
    private static let fakeMathMLDocument = #"""
    const fakeDocument = {
      createElementNS: function (_, name) { return el(name, {}); }
    };
    function detach(node) {
      if (node.parentNode) node.parentNode.removeChild(node);
    }
    function matches(node, selector) {
      const parts = /^(\w*)(?:\[([\w-]+)(?:="([^"]*)")?\])?$/.exec(selector);
      if (!parts) throw new Error('unsupported selector ' + selector);
      if (parts[1] && node.localName !== parts[1]) return false;
      if (!parts[2]) return true;
      const value = node.getAttribute(parts[2]);
      return parts[3] === undefined ? value !== null : value === parts[3];
    }
    function el(name, attributes, children) {
      const element = {
        nodeType: 1,
        localName: name,
        ownerDocument: fakeDocument,
        parentNode: null,
        attributeMap: Object.assign({}, attributes),
        childNodes: [],
        getAttribute: function (key) {
          return Object.prototype.hasOwnProperty.call(this.attributeMap, key) ? this.attributeMap[key] : null;
        },
        setAttribute: function (key, value) { this.attributeMap[key] = String(value); },
        get classList() {
          const element = this;
          return {
            add: function (name) {
              const names = String(element.getAttribute('class') || '').split(' ').filter(Boolean);
              if (names.indexOf(name) < 0) names.push(name);
              element.setAttribute('class', names.join(' '));
            }
          };
        },
        get attributes() {
          const map = this.attributeMap;
          return Object.keys(map).map(function (key) { return { name: key, value: map[key] }; });
        },
        get parentElement() { return this.parentNode; },
        get children() { return this.childNodes.filter(function (node) { return node.nodeType === 1; }); },
        get firstChild() { return this.childNodes[0] || null; },
        get firstElementChild() { return this.children[0] || null; },
        get lastElementChild() { const kids = this.children; return kids[kids.length - 1] || null; },
        get nextSibling() {
          const siblings = this.parentNode ? this.parentNode.childNodes : [];
          const index = siblings.indexOf(this);
          return index >= 0 && index + 1 < siblings.length ? siblings[index + 1] : null;
        },
        get previousElementSibling() {
          const siblings = this.parentNode ? this.parentNode.children : [];
          const index = siblings.indexOf(this);
          return index > 0 ? siblings[index - 1] : null;
        },
        get textContent() { return this.childNodes.map(function (node) { return node.textContent; }).join(''); },
        appendChild: function (node) { return this.insertBefore(node, null); },
        insertBefore: function (node, reference) {
          detach(node);
          const index = reference ? this.childNodes.indexOf(reference) : -1;
          if (index < 0) this.childNodes.push(node); else this.childNodes.splice(index, 0, node);
          node.parentNode = this;
          return node;
        },
        removeChild: function (node) {
          this.childNodes.splice(this.childNodes.indexOf(node), 1);
          node.parentNode = null;
          return node;
        },
        replaceChild: function (node, old) {
          this.insertBefore(node, old);
          return this.removeChild(old);
        },
        closest: function (selector) {
          for (let node = this; node; node = node.parentNode) {
            const classes = String(node.getAttribute('class') || '').split(' ');
            if (selector === '.katex' && classes.indexOf('katex') >= 0) return node;
          }
          return null;
        },
        querySelectorAll: function (selector) {
          const found = [];
          (function walk(node) {
            node.children.forEach(function (child) {
              if (matches(child, selector)) found.push(child);
              walk(child);
            });
          })(this);
          return found;
        },
        querySelector: function (selector) { return this.querySelectorAll(selector)[0] || null; }
      };
      (children || []).forEach(function (child) {
        element.appendChild(typeof child === 'string' ? { nodeType: 3, textContent: child, parentNode: null } : child);
      });
      return element;
    }
    const shortClassNames = {
      'rubien-equation-label-pad': 'pad', 'rubien-equation-label': 'label', 'rubien-numbered-equations': 'numbered'
    };
    function serialize(node) {
      if (node.nodeType === 3) return node.textContent.trim() ? JSON.stringify(node.textContent) : '';
      const attributes = node.attributes
        .filter(function (attribute) { return attribute.name !== 'class'; })
        .sort(function (a, b) { return a.name < b.name ? -1 : 1; })
        .map(function (attribute) { return '[' + attribute.name + '=' + attribute.value + ']'; })
        .join('');
      const classes = String(node.getAttribute('class') || '').split(' ').filter(Boolean)
        .map(function (name) { return '.' + (shortClassNames[name] || name); })
        .join('');
      const children = node.childNodes.map(serialize).filter(Boolean);
      return node.localName + attributes + classes + (children.length ? '(' + children.join(' ') + ')' : '');
    }
    """#

    private func evaluateJSONArray<Element: Decodable>(
        of _: Element.Type,
        _ expression: String,
        prelude: String = ""
    ) throws -> [Element] {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(prelude)
        let value = context.evaluateScript("""
        \(WebReaderMathRendering.latexPreprocessorFunctionJavaScript)
        JSON.stringify(\(expression));
        """)
        XCTAssertNil(context.exception)
        let json = try XCTUnwrap(value?.toString())
        return try JSONDecoder().decode([Element].self, from: Data(json.utf8))
    }

    private struct Rendered: Decodable, Equatable {
        let tags: String
        let autoNumbers: Int
    }

    private struct Delimiter: Codable, Equatable {
        let left: String
        let right: String
        let display: Bool
    }
}
#endif
