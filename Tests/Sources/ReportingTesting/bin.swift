import DSL
import Foundation
import Reporting
import Search
import Testing

private enum ReportingTestFailure: Error {
    case failed
}

@main
struct ReportingTestingMain {
    static func main() async throws {
        let reporter = PlainTextTestReporter()
        let result = await TestRunner.run(
            ReportingTestSuite.suite,
            sink: reporter
        )
        let output = await reporter.rendered()
        if !output.isEmpty {
            print(output)
        }
        if result.isFailure {
            throw ReportingTestFailure.failed
        }
    }
}

enum ReportingTestSuite {
    static let suite = TestSuite("reporting", title: "Reusable structured reports") {
        Test("typed-data-and-provenance-roundtrip") {
            let dataset = try ReportDataset(
                id: "monthly-vat",
                columns: [
                    .init("month", kind: .text),
                    .init("vat", kind: .decimal),
                ],
                rows: [
                    .init(
                        values: [.text("2026-07"), .decimal(Decimal(string: "21.01")!)],
                        sources: [.init(namespace: "accounting.entry", identifier: "2445")]
                    ),
                ]
            )
            let document = try ReportDocument(
                title: "VAT review",
                datasets: [dataset],
                blocks: [
                    .narrative(.paragraph([.text("Verified totals") ])),
                    .table(.init(dataset: "monthly-vat", columns: ["month", "vat"])),
                    .chart(.init(dataset: "monthly-vat", kind: .bar, x: "month", y: "vat")),
                ]
            )
            let serialized = try JSONEncoder().encode(document)
            let restored = try JSONDecoder().decode(ReportDocument.self, from: serialized)
            try Expect.equal(restored, document, "Schema and values survive Codable roundtrip")
            try Expect.equal(restored.datasets[0].rows[0].sources[0].identifier, "2445", "Provenance retained")
        }

        Test("grouped-sums-counts-and-provenance") {
            let dataset = try ReportDataset(
                id: "source",
                columns: [
                    .init("month", kind: .text),
                    .init("amount", kind: .decimal),
                ],
                rows: [
                    .init(values: [.text("jan"), .decimal(Decimal(10))], sources: [.init(namespace: "entry", identifier: "1")]),
                    .init(values: [.text("jan"), .decimal(Decimal(15))], sources: [.init(namespace: "entry", identifier: "2")]),
                    .init(values: [.text("feb"), .decimal(Decimal(8))], sources: [.init(namespace: "entry", identifier: "3")]),
                ],
                coverage: .complete
            )
            let grouped = try ReportDatasetTransform.group(
                dataset,
                by: ["month"],
                measures: [
                    .init(name: "count", operation: .count),
                    .init(name: "total", operation: .sum, source: "amount"),
                ],
                id: "monthly"
            )
            try Expect.equal(grouped.coverage, .complete, "Complete source gives complete aggregate")
            try Expect.equal(grouped.rows.count, 2, "Two groups in first-seen order")
            try Expect.equal(grouped.rows[0].values[0], StructuredValue.text("jan"), "First group")
            try Expect.equal(grouped.rows[0].values[1], StructuredValue.integer(2), "Row count")
            try Expect.equal(grouped.rows[0].values[2], StructuredValue.decimal(25), "Exact sum")
            try Expect.equal(grouped.rows[0].sources.map(\.identifier), ["1", "2"], "Provenance preserved")

            let derived = try ReportDatasetTransform.percentage(
                grouped, baseColumn: "total", rate: 21,
                outputColumn: "vat", scale: 2, id: "monthly-vat"
            )
            try Expect.equal(derived.rows[0].values[3], StructuredValue.decimal(Decimal(string: "5.25")!), "VAT on first group")
            try Expect.equal(derived.rows[1].values[3], StructuredValue.decimal(Decimal(string: "1.68")!), "VAT on second group")
            try Expect.equal(derived.rows[0].sources, grouped.rows[0].sources, "Derivation preserves evidence")
            let restored = try JSONDecoder().decode(ReportDataset.self, from: JSONEncoder().encode(derived))
            try Expect.equal(restored, derived, "Roundtrip preserves coverage and measures")
        }

        Test("partial-data-and-null-numeric-guards") {
            let columns: [StructuredField] = [.init("amount", kind: .decimal)]
            let partial = try ReportDataset(
                id: "page", columns: columns,
                rows: [.init(values: [.decimal(5)])],
                coverage: .partial(offset: 0, total: 10)
            )
            try Expect.throwsError("Reject partial aggregates") {
                _ = try ReportDatasetTransform.group(partial, by: [], measures: [.init(name: "sum", operation: .sum, source: "amount")], id: "invalid")
            }
            let defaultUnknown = try ReportDataset(id: "unknown", columns: columns, rows: [])
            try Expect.throwsError("Reject unknown coverage") {
                _ = try ReportDatasetTransform.group(defaultUnknown, by: [], measures: [.init(name: "count", operation: .count)], id: "invalid")
            }
            let derivedPartial = try ReportDatasetTransform.percentage(
                partial, baseColumn: "amount", rate: 21,
                outputColumn: "vat", scale: 2, id: "partial-vat"
            )
            try Expect.equal(derivedPartial.coverage, partial.coverage, "Row-wise derivation keeps partial label")

            let missing = try ReportDataset(
                id: "missing", columns: columns,
                rows: [.init(values: [nil])], coverage: .complete
            )
            try Expect.throwsError("Null is not implicitly zero") {
                _ = try ReportDatasetTransform.group(missing, by: [], measures: [.init(name: "sum", operation: .sum, source: "amount")], id: "invalid")
            }
            try Expect.throwsError("Reject duplicate column name") {
                _ = try ReportDatasetTransform.percentage(
                    partial, baseColumn: "amount", rate: 21,
                    outputColumn: "amount", scale: 2, id: "invalid"
                )
            }
        }

        Test("legacy-datasets-default-to-unverified-coverage") {
            let dataset = try ReportDataset(
                id: "legacy", columns: [.init("value", kind: .integer)],
                rows: [.init(values: [.integer(1)])]
            )
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(dataset)) as! [String: Any]
            json.removeValue(forKey: "coverage")
            let decoded = try JSONDecoder().decode(
                ReportDataset.self,
                from: JSONSerialization.data(withJSONObject: json)
            )
            try Expect.equal(decoded.coverage, .unknown, "Missing historical coverage is never assumed complete")
        }

        Test("reject-invalid-columns-and-visual-references") {
            try Expect.throwsError("Mismatched row kind") {
                _ = try ReportDataset(
                    id: "broken",
                    columns: [.init("amount", kind: .decimal)],
                    rows: [.init(values: [.text("not a number")])]
                )
            }
            let dataset = try ReportDataset(
                id: "values",
                columns: [.init("label", kind: .text)],
                rows: [.init(values: [.text("a")])]
            )
            try Expect.throwsError("Missing column") {
                _ = try ReportDocument(
                    title: "broken",
                    datasets: [dataset],
                    blocks: [.table(.init(dataset: "values", columns: ["absent"]))]
                )
            }
            try Expect.throwsError("Text cannot be numeric measure") {
                _ = try ReportDocument(
                    title: "broken",
                    datasets: [dataset],
                    blocks: [.chart(.init(dataset: "values", kind: .line, x: "label", y: "label"))]
                )
            }
        }

        Test("facts-callout-timeline-graph-roundtrip-and-guards") {
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let document = try ReportDocument(
                title: "Proposal",
                datasets: [],
                blocks: [
                    .facts(.init(facts: [.init("when", "Tue 10:00")])),
                    .callout(.init(tone: .warning, content: .paragraph([.text("No location")]))),
                    .timeline(.init(start: start, end: start + 3600, timeZone: "Europe/Amsterdam", lanes: [
                        .init(label: "Levi", spans: [.init(start: start, end: start + 900, mark: .occupied)]),
                    ])),
                    .graph(.init(
                        nodes: [.init(id: "a", label: "A"), .init(id: "b", label: "B")],
                        edges: [.init(id: "ab", source: "a", destination: "b")]
                    )),
                ]
            )
            let restored = try JSONDecoder().decode(ReportDocument.self, from: JSONEncoder().encode(document))
            try Expect.equal(restored, document, "New blocks survive Codable roundtrip")

            try Expect.throwsError("Empty facts rejected") {
                _ = try ReportDocument(title: "x", datasets: [], blocks: [.facts(.init(facts: []))])
            }
            try Expect.throwsError("Timeline window must be ordered") {
                _ = try ReportDocument(title: "x", datasets: [], blocks: [
                    .timeline(.init(start: start, end: start, lanes: [])),
                ])
            }
            try Expect.throwsError("Edges must join known nodes") {
                _ = try ReportDocument(title: "x", datasets: [], blocks: [
                    .graph(.init(nodes: [.init(id: "a", label: "A")], edges: [.init(id: "e", source: "a", destination: "z")])),
                ])
            }
        }

        Test("markdown-and-html-exports") {
            let start = Date(timeIntervalSince1970: 1_763_449_200) // 2026-11-18 08:00 Amsterdam
            let dataset = try ReportDataset(
                id: "options",
                columns: [.init("option", kind: .text), .init("score", kind: .decimal)],
                rows: [
                    .init(values: [.text("A | first"), .decimal(Decimal(string: "0.67")!)]),
                    .init(values: [.text("10:00 one\n12:00 two"), nil]),
                ],
                coverage: .complete
            )
            let document = try ReportDocument(
                title: "Plan <draft>",
                datasets: [dataset],
                blocks: [
                    .facts(.init(facts: [.init("Recommended", "Tue 10:00")])),
                    .narrative(.list(style: .unordered, items: [.paragraph([.strong([.text("morning")])])])),
                    .callout(.init(tone: .warning, title: "Gaps", content: .paragraph([.text("No location")]))),
                    .table(.init(dataset: "options", columns: ["option", "score"])),
                    .timeline(.init(start: start, end: start + 8 * 3600, timeZone: "Europe/Amsterdam", lanes: [
                        .init(label: "Levi", spans: [.init(start: start + 7200, end: start + 10800, mark: .highlight, label: "A")]),
                    ])),
                ]
            )
            let markdown = ReportMarkdown.render(document)
            try Expect.true(markdown.hasPrefix("# Plan <draft>"), "Markdown title")
            try Expect.true(markdown.contains("- **Recommended**: Tue 10:00"), "Facts as a list")
            try Expect.true(markdown.contains("- **morning**"), "Narrative Markdown")
            try Expect.true(markdown.contains("> **Gaps**"), "Callout as a quote")
            try Expect.true(markdown.contains("| A \\| first | 0.67 |"), "Table cells escaped")
            try Expect.true(markdown.contains("| 10:00 one<br>12:00 two |"), "Line breaks inside a cell")
            try Expect.true(markdown.contains("- 10:00–11:00 highlight · A"), "Timeline spans in the zone")

            let html = ReportHTML.render(document)
            try Expect.true(html.contains("<title>Plan &lt;draft&gt;</title>"), "HTML escapes")
            try Expect.true(html.contains("class=\"callout warning\""), "Callout tone")
            try Expect.true(html.contains("<td class=\"num\">0.67</td>"), "Numeric cells aligned")
            try Expect.true(html.contains("<td>10:00 one<br>12:00 two</td>"), "Line breaks inside an HTML cell")
            try Expect.true(html.contains("class=\"highlight\" style=\"left:25.00%;width:12.50%\""), "Span placed on the axis")
            try Expect.true(html.contains("@page { size: A4"), "Printable")
        }

        Test("event-card") {
            let start = Date(timeIntervalSince1970: 1_763_449_200) // 2025-11-18 08:00 Amsterdam
            let event = ReportBlock.Event(
                title: "Weekly session",
                interval: .init(start: start + 7200, end: start + 7200 + 5400),
                timeZone: "Europe/Amsterdam",
                change: .update,
                previous: .init(start: start, end: start + 5400),
                calendar: "Trainer A",
                attendees: ["Trainer A", "Trainer B"],
                recurrence: "every week, 5 times",
                alerts: [1440, 15],
                travelMinutes: 30,
                url: "https://example.org/session",
                details: [.init("client", "1042")],
                warnings: ["Overlaps another event"],
                context: .init(start: start, end: start + 8 * 3600, timeZone: "Europe/Amsterdam", lanes: [
                    .init(label: "Trainer A", spans: [.init(start: start + 7200, end: start + 12600, mark: .highlight)]),
                ])
            )
            try Expect.equal(event.heading, "Changed event", "Heading names the change")
            try Expect.equal(event.lines.map(\.label), ["when", "was", "calendar", "with", "repeats", "travel", "alerts", "link", "client"], "Standard lines, then details")
            try Expect.equal(event.lines.first { $0.label == "alerts" }?.value, "15m before, 1d before", "Alerts soonest first")
            try Expect.equal(event.lines[0].value, "Tue 18 Nov 10:00–11:30 · 1h 30m", "When with length")
            let allDay = ReportBlock.Event(title: "Off", interval: .init(start: start, end: start + 86_400), timeZone: "Europe/Amsterdam", allDay: true)
            try Expect.true(allDay.lines[0].value.hasSuffix("· all day"), "All-day events")

            let document = try ReportDocument(title: "Book", datasets: [], blocks: [.event(event)])
            let restored = try JSONDecoder().decode(ReportDocument.self, from: JSONEncoder().encode(document))
            try Expect.equal(restored, document, "Event survives Codable roundtrip")
            try Expect.throwsError("Event interval must be ordered") {
                _ = try ReportDocument(title: "x", datasets: [], blocks: [
                    .event(.init(title: "x", interval: .init(start: start + 1, end: start))),
                ])
            }
            let markdown = ReportMarkdown.render(document)
            try Expect.true(markdown.contains("**Changed event: Weekly session**"), "Markdown card heading")
            try Expect.true(markdown.contains("- ⚠ Overlaps another event"), "Markdown warnings")
            let html = ReportHTML.render(document)
            try Expect.true(html.contains("class=\"event update\""), "HTML card tone")
            try Expect.true(html.contains("<dt>client</dt><dd>1042</dd>"), "HTML details")
        }

        Test("semantic-content-resolves-and-degrades") {
            let page = StructuredContent.PageKey(rawValue: "guide")
            let asset = StructuredContent.AssetKey(rawValue: "wordmark")
            let resolver = StructuredContentURLTable(
                pages: [page: "/guide"],
                assets: [asset: "/assets/wordmark.svg"]
            )
            let content = StructuredContent.collection([
                .paragraph([
                    .link(target: .page(page, anchor: .init(rawValue: "setup")), content: [.text("Guide")]),
                    .text(" and "),
                    .link(target: .page(.init(rawValue: "missing"), anchor: nil), content: [.text("missing")]),
                ]),
                .figure(
                    anchor: .init(rawValue: "mark"),
                    content: .image(source: .asset(asset), alt: "Wordmark"),
                    caption: [.text("The wordmark")]
                ),
                .quote(.paragraph([.text("Attention is prayer.")]), attribution: [.text("Simone Weil")]),
                .verse([[.text("first line")], [.text("    indented")]]),
                .rule,
            ])
            let document = try ReportDocument(title: "Semantic", datasets: [], blocks: [.narrative(content)])

            let markdown = ReportMarkdown.render(document, resolver: resolver)
            try Expect.true(markdown.contains("[Guide](/guide#setup)"), "Markdown page link resolves with anchor")
            try Expect.true(markdown.contains(" and missing"), "Unresolved page link is its text")
            try Expect.true(markdown.contains("![Wordmark](/assets/wordmark.svg)\n\n*The wordmark*"), "Markdown figure with caption")
            try Expect.true(markdown.contains("> — Simone Weil"), "Markdown quote attribution")
            try Expect.true(markdown.contains("first line  \n\u{00A0}\u{00A0}\u{00A0}\u{00A0}indented"), "Verse keeps breaks and indentation")
            try Expect.true(markdown.contains("* * *"), "Markdown rule")
            try Expect.true(ReportMarkdown.render(document).contains("*Wordmark*"), "Without a resolver an asset image is its alt text")

            let html = ReportHTML.render(document, resolver: resolver)
            try Expect.true(html.contains("<a href=\"/guide#setup\">Guide</a>"), "HTML page link")
            try Expect.true(html.contains("<figure id=\"mark\"><p><img src=\"/assets/wordmark.svg\" alt=\"Wordmark\"></p><figcaption>The wordmark</figcaption></figure>"), "HTML figure")
            try Expect.true(html.contains("<figcaption>— Simone Weil</figcaption>"), "HTML quote attribution")
            try Expect.true(html.contains("first line<br>&nbsp;&nbsp;&nbsp;&nbsp;indented"), "HTML verse")
            try Expect.true(html.contains("<hr>"), "HTML rule")

            let plain = RenderCapabilities.plainText
            let url = StructuredContent.LinkTarget.external("https://example.com")
            try Expect.equal(plain.link(url, content: [.text("site")], resolver: resolver), .textWithURL(url: "https://example.com"), "Without hyperlinks the URL is shown")
            try Expect.equal(plain.link(url, content: [.text("https://example.com")], resolver: resolver), .text, "A URL the text spells out isn't repeated")
            try Expect.equal(plain.link(.anchor(.init(rawValue: "a")), content: [.text("above")], resolver: resolver), .text, "Anchors drop without hyperlinks")
            try Expect.equal(plain.image(.asset(asset), resolver: resolver), .alt, "Plain text shows alt")
            var linksOnly = plain
            linksOnly.hyperlinks = true
            try Expect.equal(linksOnly.image(.asset(asset), resolver: resolver), .link(url: "/assets/wordmark.svg"), "Hyperlinks without images link the alt text")
        }

        // Security scan 2026-12-12, F26: report text the model wrote must not
        // become a live script link in exported HTML.
        Test("html-refuses-script-links-and-images") {
            let hostile = [
                "javascript:alert(1)",
                "javascript://x%0aalert(1)",
                " JaVa\tScRiPt:alert(1)",
                "\u{01}javascript:alert(1)",
                "vbscript:msgbox(1)",
                "data:text/html,<script>alert(1)</script>",
                "file:///etc/passwd",
            ]
            var inlines: [StructuredContent.Inline] = []
            for (index, target) in hostile.enumerated() {
                inlines.append(.link(target: .external(target), content: [.text("bad\(index)")]))
            }
            inlines += [
                .link(target: .external("https://example.com"), content: [.text("web")]),
                .link(target: .external("mailto:team@example.com"), content: [.text("mail")]),
                .link(target: .external("docs/guide.html"), content: [.text("relative")]),
            ]
            let content = StructuredContent.collection([
                .paragraph(inlines),
                .figure(anchor: nil, content: .image(source: .external("javascript:alert(1)"), alt: "evil"), caption: []),
                .figure(anchor: nil, content: .image(source: .external("https://example.com/a.png"), alt: "good"), caption: []),
            ])
            let document = try ReportDocument(title: "Links", datasets: [], blocks: [.narrative(content)])
            let html = ReportHTML.render(document).lowercased()

            for scheme in ["javascript", "vbscript", "data:text", "file:"] {
                try Expect.false(html.contains("href=\"\(scheme)") || html.contains("src=\"\(scheme)"), "no live \(scheme) target")
            }
            try Expect.false(html.contains("href=\" java"), "no whitespace-prefixed script link")
            for index in hostile.indices {
                try Expect.true(html.contains("bad\(index)"), "refused link keeps its text \(index)")
            }
            try Expect.true(html.contains("<a href=\"https://example.com\">web</a>"), "https link kept")
            try Expect.true(html.contains("<a href=\"mailto:team@example.com\">mail</a>"), "mailto link kept")
            try Expect.true(html.contains("<a href=\"docs/guide.html\">relative</a>"), "relative link kept")
            try Expect.true(html.contains("<img src=\"https://example.com/a.png\""), "https image kept")
            try Expect.true(html.contains("<em>evil</em>"), "script image is its alt text")
        }

        Test("document-enumerations-number-and-list") {
            let ader = StructuredContent.CitationKey(rawValue: "ader2019")
            let lindsay = StructuredContent.CitationKey(rawValue: "lindsay2000")
            let content = StructuredContent.collection([
                .listing(.contents),
                .heading(level: 1, anchor: nil, content: [.text("Why it fails")]),
                .prose("Punishment rarely helps \(cite: ader, at: .init(.page, "12")) and generalises poorly \(cite: lindsay).\(note: "Seen in shelters.")"),
                .heading(level: 2, anchor: nil, content: [.text("Why it fails")]),
                .prose("Again \(cite: ader, at: .init(.page, "12")) and \(cite: ader)."),
                .figure(anchor: nil, content: .paragraph([.text("chart")]), caption: [.text("Outcomes")]),
                .listing(.bibliography),
            ])
            let resolved = StructuredContentEnumerations.resolve(content)
            let tables = resolved.enumerations

            try Expect.equal(tables.citations.entries.map(\.key), [ader, lindsay], "References in order of first appearance")
            try Expect.equal(tables.citations.entry(ader)?.occurrences, [1, 4, 5], "Each occurrence numbered on the shared counter")
            try Expect.equal(tables.footnotes.map(\.number), [3], "Footnotes share the counter")
            try Expect.equal(tables.citationUses[ader], [.init(pointers: [1, 4], locators: [.init(.page, "12")])], "Locator uses grouped")
            try Expect.equal(tables.headings.map(\.anchor.rawValue), ["why-it-fails", "why-it-fails-2"], "Heading anchors are unique slugs")
            try Expect.equal(tables.headings.map(\.number), [[1], [1, 1]], "Section numbers")
            try Expect.equal(tables.figures.map(\.anchor.rawValue), ["figure-1"], "Figure anchors")

            let document = try ReportDocument(title: "Enumerated", datasets: [], blocks: [.narrative(resolved.content)])
            let markdown = ReportMarkdown.render(document)
            try Expect.true(markdown.hasPrefix("# Enumerated\n\n- [Why it fails](#why-it-fails)\n  - [Why it fails](#why-it-fails-2)"), "Contents before its headings")
            try Expect.true(markdown.contains("helps [1] and generalises poorly [2].[3]"), "Marks numbered in tree order")
            try Expect.true(markdown.contains("*Figure 1. Outcomes*"), "Figure label")
            try Expect.true(markdown.contains("[1, 4, 5] ader2019 (p. 12 [1, 4])"), "Bibliography entry with pointers and uses")
            try Expect.true(markdown.contains("[3] Seen in shelters."), "Footnotes appended when no listing")

            let html = ReportHTML.render(document)
            try Expect.true(html.contains("<sup class=\"note-ref\"><a href=\"#ref-ader2019\">1</a></sup>"), "HTML note reference")
            try Expect.true(html.contains("<li id=\"ref-lindsay2000\"><span class=\"note-label\">[2]</span> lindsay2000</li>"), "HTML bibliography entry")
            try Expect.true(html.contains("<a href=\"#why-it-fails-2\">Why it fails</a>"), "HTML contents links")
        }
    }
}
