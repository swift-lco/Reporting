import DSL
import Foundation
import Search

/// Display forms shared by the document renderers.
enum ReportText {
    static func value(_ value: StructuredValue?) -> String {
        guard let value else { return "—" }
        switch value {
        case .text(let text): return text
        case .integer(let number): return String(number)
        case .decimal(let number): return NSDecimalNumber(decimal: number).stringValue
        case .date(let date): return ISO8601DateFormatter().string(from: date)
        case .boolean(let flag): return flag ? "yes" : "no"
        }
    }

    static func isNumeric(_ kind: StructuredValueKind) -> Bool {
        kind == .integer || kind == .decimal
    }

    static func coverage(_ coverage: ReportDataset.Coverage) -> String? {
        switch coverage {
        case .complete: return nil
        case .unknown: return "Coverage unknown; totals not verified."
        case .partial(let offset, let total):
            return "Partial data; offset \(offset), total \(total.map(String.init) ?? "?")."
        }
    }

    static func formatter(_ format: String, zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }

    static func range(_ start: Date, _ end: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let sameDay = calendar.isDate(start, inSameDayAs: end.addingTimeInterval(-1))
        let day = formatter("EEE d MMM HH:mm", zone: zone)
        return day.string(from: start) + " – " + (sameDay ? formatter("HH:mm", zone: zone) : day).string(from: end)
    }

    static func span(_ span: ReportBlock.Timeline.Span, zone: TimeZone, multiDay: Bool) -> String {
        let from = formatter(multiDay ? "EEE d MMM HH:mm" : "HH:mm", zone: zone).string(from: span.start)
        let to = formatter("HH:mm", zone: zone).string(from: span.end)
        return "\(from)–\(to)"
    }

    static func multiDay(_ timeline: ReportBlock.Timeline) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeline.zone
        return !calendar.isDate(timeline.start, inSameDayAs: timeline.end.addingTimeInterval(-1))
    }

    static func symbol(_ tone: ReportBlock.Callout.Tone) -> String {
        switch tone {
        case .info: "Note"
        case .success: "Done"
        case .warning: "Warning"
        case .failure: "Problem"
        }
    }
}

/// Markdown for pasting into notes, issues or mail.
public enum ReportMarkdown {
    private typealias Markdown = StructuredContentMarkdown

    public static let capabilities = RenderCapabilities.markdown

    /// `resolver` supplies URLs for page and asset links; without one they
    /// render as text.
    public static func render(
        _ document: ReportDocument,
        resolver: some StructuredContentURLResolving = StructuredContentURLTable()
    ) -> String {
        let writer = StructuredContentMarkdown(resolver: resolver, capabilities: capabilities)
        func markdown(_ content: StructuredContent) -> String { writer.markdown(content) }
        var datasets: [String: ReportDataset] = [:]
        for dataset in document.datasets { datasets[dataset.id] = dataset }
        var sections = ["# " + Markdown.text(document.title)]
        for block in document.blocks {
            let section: String
            switch block {
            case .narrative(let content):
                section = markdown(content)
            case .facts(let facts):
                section = (facts.title.map { "**\(Markdown.text($0))**\n\n" } ?? "")
                    + facts.facts.map { "- **\(Markdown.text($0.label))**: \(Markdown.text($0.value))" }.joined(separator: "\n")
            case .callout(let callout):
                let heading = "> **\(Markdown.text(callout.title ?? ReportText.symbol(callout.tone)))**"
                section = heading + "\n" + Markdown.quoted("\n" + markdown(callout.content))
            case .table(let spec):
                section = datasets[spec.dataset].map { table(spec, $0) } ?? "*Missing dataset: \(spec.dataset)*"
            case .chart(let spec):
                guard let dataset = datasets[spec.dataset] else {
                    section = "*Missing dataset: \(spec.dataset)*"
                    break
                }
                section = table(.init(dataset: spec.dataset, columns: [spec.x, spec.y], title: spec.title ?? "\(spec.y) by \(spec.x)"), dataset)
            case .timeline(let timeline):
                section = self.timeline(timeline)
            case .event(let event):
                var lines = ["**\(Markdown.text(event.heading)): \(Markdown.text(event.title))**", ""]
                lines += event.lines.map { "- **\(Markdown.text($0.label))**: \(Markdown.text($0.value))" }
                lines += event.warnings.map { "- ⚠ \(Markdown.text($0))" }
                if let context = event.context { lines += ["", self.timeline(context)] }
                section = lines.joined(separator: "\n")
            case .graph(let graph):
                let labels = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.label) })
                section = (graph.title.map { "**\(Markdown.text($0))**\n\n" } ?? "")
                    + graph.edges.map { edge in
                        "- \(Markdown.text(labels[edge.source] ?? edge.source)) → \(Markdown.text(labels[edge.destination] ?? edge.destination))"
                            + (edge.label.map { " (\(Markdown.text($0)))" } ?? "")
                    }.joined(separator: "\n")
            }
            if !section.isEmpty { sections.append(section) }
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    static func table(_ spec: ReportBlock.Table, _ dataset: ReportDataset) -> String {
        let indices = spec.columns.compactMap(dataset.columnIndex)
        var lines: [String] = []
        if let title = spec.title { lines += ["**\(Markdown.text(title))**", ""] }
        if let note = ReportText.coverage(dataset.coverage) { lines += ["*\(note)*", ""] }
        lines.append("| " + indices.map { Markdown.cell(dataset.columns[$0].name) }.joined(separator: " | ") + " |")
        lines.append("|" + indices.map { ReportText.isNumeric(dataset.columns[$0].kind) ? " ---: " : " --- " }.joined(separator: "|") + "|")
        for row in dataset.rows {
            lines.append("| " + indices.map { Markdown.cell(ReportText.value(row.values[$0])) }.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    static func timeline(_ timeline: ReportBlock.Timeline) -> String {
        let zone = timeline.zone
        let multiDay = ReportText.multiDay(timeline)
        var lines: [String] = []
        if let title = timeline.title { lines += ["**\(Markdown.text(title))**", ""] }
        lines.append("*\(ReportText.range(timeline.start, timeline.end, zone: zone)) · \(zone.identifier)*")
        for lane in timeline.lanes where !lane.spans.isEmpty {
            lines += ["", "**\(Markdown.text(lane.label))**", ""]
            for span in lane.spans.sorted(by: { $0.start < $1.start }) {
                lines.append("- \(ReportText.span(span, zone: zone, multiDay: multiDay)) \(span.mark.rawValue)"
                    + (span.label.map { " · \(Markdown.text($0))" } ?? ""))
            }
        }
        return lines.joined(separator: "\n")
    }
}
