import SwiftUI

/// 可编辑摘要（UI-SUMMARY-EDITABLE）：结构化块级编辑，回写 SummaryResponse。
struct SummaryEditorView: View {
    @Binding var summary: SummaryResponse

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionEditor("Session Summary", $summary.SessionSummary.blocks)
            sectionEditor("People", $summary.People.blocks)
            sectionEditor("Key Items & Decisions", $summary.KeyItemsDecisions.blocks)
            sectionEditor("Immediate Action Items", $summary.ImmediateActionItems.blocks)
            sectionEditor("Critical Deadlines", $summary.CriticalDeadlines.blocks)
            sectionEditor("Next Steps", $summary.NextSteps.blocks)
            ForEach($summary.MeetingNotes.sections, id: \.title) { $sec in
                sectionEditor(sec.title, $sec.blocks)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(16)
    }

    @ViewBuilder
    private func sectionEditor(_ title: String, _ blocks: Binding<[Block]>) -> some View {
        if !blocks.wrappedValue.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                ForEach(blocks) { $block in
                    TextField("", text: $block.content, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(block.type == .heading1 || block.type == .heading2 ? .headline : .body)
                }
            }
        }
    }
}
