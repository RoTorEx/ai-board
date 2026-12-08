import SwiftUI

struct BoardMarkdown: View, Equatable {
    let source: String

    init(_ source: String) { self.source = source }

    var body: some View {
        let sections = sections()
        VStack(alignment: .leading, spacing: 7) {
            ForEach(sections.indices, id: \.self) { index in
                let blocks = sections[index]
                if blocks[0].tableID != nil {
                    table(blocks)
                } else {
                    block(blocks[0])
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct Block {
        let components: [PresentationIntent.IntentType]
        var text: AttributedString

        var tableID: Int? {
            components.first {
                if case .table = $0.kind { return true }
                return false
            }?.identity
        }

        var rowID: Int {
            components.first {
                switch $0.kind {
                case .tableRow, .tableHeaderRow: return true
                default: return false
                }
            }?.identity ?? 0
        }

        var column: Int {
            if case .tableCell(let column) = components.first?.kind { return column }
            return 0
        }

        var header: Bool {
            components.contains { $0.kind == .tableHeaderRow }
        }
    }

    private func sections() -> [[Block]] {
        guard let rich = try? AttributedString(markdown: source), !rich.characters.isEmpty else {
            return [[Block(components: [], text: AttributedString(source))]]
        }
        var blocks: [Block] = []
        for run in rich.runs {
            let components = run.presentationIntent?.components ?? []
            var text = AttributedString(rich[run.range])
            text.presentationIntent = nil
            if let link = text.link, !["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                text.link = nil
            }
            if let last = blocks.indices.last, blocks[last].components == components {
                blocks[last].text.append(text)
            } else {
                blocks.append(Block(components: components, text: text))
            }
        }
        var sections: [[Block]] = []
        for block in blocks {
            if let tableID = block.tableID, let last = sections.indices.last, sections[last][0].tableID == tableID {
                sections[last].append(block)
            } else {
                sections.append([block])
            }
        }
        return sections
    }

    @ViewBuilder
    private func block(_ block: Block) -> some View {
        switch block.components.first?.kind {
        case .header(let level):
            Text(block.text).font(level == 1 ? .title3.weight(.semibold) : .headline)
        case .codeBlock:
            ScrollView(.horizontal) {
                Text(block.text).font(.system(.callout, design: .monospaced)).padding(8)
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        default:
            let lists = block.components.filter { $0.kind == .orderedList || $0.kind == .unorderedList }
            let ordinal = block.components.compactMap { component -> Int? in
                if case .listItem(let ordinal) = component.kind { return ordinal }
                return nil
            }.first
            let quote = block.components.contains { $0.kind == .blockQuote }
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let ordinal {
                    Text(lists.first?.kind == .orderedList ? "\(ordinal)." : "•")
                        .foregroundStyle(.secondary)
                }
                Text(block.text).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(max(0, lists.count - 1) * 15 + (quote ? 9 : 0)))
            .overlay(alignment: .leading) {
                if quote { Rectangle().fill(.tertiary).frame(width: 2) }
            }
        }
    }

    private func table(_ blocks: [Block]) -> some View {
        let rows = Dictionary(grouping: blocks, by: \.rowID)
        let columns = (blocks.map(\.column).max() ?? 0) + 1
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(rows.keys.sorted(), id: \.self) { key in
                    if let cells = rows[key] {
                        GridRow {
                            ForEach(0..<columns, id: \.self) { column in
                                let cell = cells.first { $0.column == column }
                                Text(cell?.text ?? AttributedString())
                                    .fontWeight(cell?.header == true ? .semibold : nil)
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
    }
}
