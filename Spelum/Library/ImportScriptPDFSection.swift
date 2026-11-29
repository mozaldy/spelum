import SwiftUI

struct ImportScriptPDFSection: View {
    let stagedPDF: InspectedPDFDeck?
    let draftText: String
    let onChooseOrReplacePDF: () -> Void
    let onRemovePDF: () -> Void
    let onLoadExtractedNotes: (String) -> Void

    var body: some View {
        Section {
            if let stagedPDF {
                stagedPDFSummaryRow(stagedPDF)

                if let extractedScript = stagedPDF.extractedNotesScript,
                   draftText != extractedScript {
                    Button {
                        onLoadExtractedNotes(extractedScript)
                    } label: {
                        Label("Load Extracted Presenter Notes", systemImage: "text.badge.plus")
                    }
                    .accessibilityIdentifier("loadExtractedNotesButton")
                }

                Button(action: onChooseOrReplacePDF) {
                    Label("Replace PDF…", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("replacePDFButton")

                Button(role: .destructive, action: onRemovePDF) {
                    Label("Remove PDF", systemImage: "trash")
                }
                .accessibilityIdentifier("removePDFButton")
            } else {
                Button(action: onChooseOrReplacePDF) {
                    Label("Import Slides or Notes PDF…", systemImage: "rectangle.stack.badge.plus")
                }
                .accessibilityIdentifier("choosePDFButton")
                .accessibilityHint(
                    "Opens Files to import a Keynote Slides with Notes PDF or attach a static slide PDF."
                )
            }
        } header: {
            Text("Slides & Notes PDF")
        } footer: {
            Text(
                "Export from Keynote with Slides and Notes to auto-parse both your cropped slides " +
                "and speaker script, or attach a static slide PDF."
            )
        }
    }

    private func stagedPDFSummaryRow(_ pdf: InspectedPDFDeck) -> some View {
        HStack(spacing: 12) {
            Image(systemName: pdf.isSlidesWithNotes ? "doc.text.image.fill" : "doc.richtext.fill")
                .foregroundStyle(pdf.isSlidesWithNotes ? Color.green : Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(pdf.displayFileName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityIdentifier("selectedPDFNameLabel")
                Text("\(pdf.pageCount) \(pdf.pageCount == 1 ? "slide" : "slides")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("selectedPDFPageCountLabel")
                if pdf.isSlidesWithNotes {
                    Text(extractedNotesStatusSummary(for: pdf))
                        .font(.caption)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("extractedNotesStatusLabel")
                }
            }
            Spacer()
        }
    }

    private func extractedNotesStatusSummary(for pdf: InspectedPDFDeck) -> String {
        if pdf.extractedNotesSlideCount == pdf.pageCount {
            return "Cropped slides & script parsed from presenter notes"
        }
        return "Cropped slides · Notes found on \(pdf.extractedNotesSlideCount) of \(pdf.pageCount) slides"
    }
}
