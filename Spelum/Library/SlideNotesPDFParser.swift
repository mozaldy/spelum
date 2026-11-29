import CoreGraphics
import Foundation
import PDFKit

nonisolated struct ExtractedSlideNotesPage: Equatable, Sendable {
    let pageIndex: Int
    let slideRect: CGRect
    let notesRect: CGRect
    let notesText: String
}

nonisolated struct ExtractedSlidesWithNotesPDF: Equatable, Sendable {
    let pages: [ExtractedSlideNotesPage]
    let croppedPDFData: Data
    let generatedScript: String
    let pagesWithNotesCount: Int
}

nonisolated enum SlideNotesPDFParser {
    static func extract(from url: URL) -> ExtractedSlidesWithNotesPDF? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return extract(from: data)
    }

    static func extract(from pdfData: Data) -> ExtractedSlidesWithNotesPDF? {
        guard !pdfData.isEmpty,
              let document = PDFDocument(data: pdfData),
              !document.isLocked,
              document.pageCount > 0,
              let dataProvider = CGDataProvider(data: pdfData as CFData),
              let cgDocument = CGPDFDocument(dataProvider),
              cgDocument.numberOfPages == document.pageCount else {
            return nil
        }

        guard let pageInfos = scanAllPages(document: document, cgDocument: cgDocument),
              let layout = resolveDocumentLayout(pageInfos: pageInfos),
              let extracted = extractAllPages(document: document, layout: layout),
              extracted.pagesWithNotesCount > 0,
              let croppedPDFData = makeCroppedSlidesPDF(
                  cgDocument: cgDocument,
                  pdfDocument: document,
                  slideRects: layout.slideRects
              ) else {
            return nil
        }

        return ExtractedSlidesWithNotesPDF(
            pages: extracted.pages,
            croppedPDFData: croppedPDFData,
            generatedScript: buildAnnotatedScript(from: extracted.pages),
            pagesWithNotesCount: extracted.pagesWithNotesCount
        )
    }

    static func buildAnnotatedScript(from pages: [ExtractedSlideNotesPage]) -> String {
        pages.map { page in
            let heading = "## Slide \(page.pageIndex + 1)"
            if page.notesText.isEmpty {
                return heading
            }
            return "\(heading)\n\(page.notesText)"
        }
        .joined(separator: "\n\n")
    }

    static func normalizeExtractedText(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\u{FB00}", with: "ff")
            .replacingOccurrences(of: "\u{FB01}", with: "fi")
            .replacingOccurrences(of: "\u{FB02}", with: "fl")
            .replacingOccurrences(of: "\u{FB03}", with: "ffi")
            .replacingOccurrences(of: "\u{FB04}", with: "ffl")
            .replacingOccurrences(of: "\u{FB05}", with: "ft")
            .replacingOccurrences(of: "\u{FB06}", with: "st")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        text = lines.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Presenter Notes Text Extraction

private nonisolated extension SlideNotesPDFParser {
    struct VisualLine {
        let bounds: CGRect
        let text: String
    }

    static func extractAllPages(
        document: PDFDocument,
        layout: ResolvedDocumentLayout
    ) -> (pages: [ExtractedSlideNotesPage], pagesWithNotesCount: Int)? {
        var extractedPages: [ExtractedSlideNotesPage] = []
        extractedPages.reserveCapacity(document.pageCount)
        var pagesWithNotesCount = 0

        for index in 0 ..< document.pageCount {
            guard let pdfPage = document.page(at: index) else { return nil }
            let pageBounds = pdfPage.bounds(for: .cropBox)
            let slideRect = layout.slideRects[index]
            let notesRect = layout.notesRects[index]
            let notesText = extractNotesText(
                from: pdfPage,
                pageIndex: index,
                pageBounds: pageBounds,
                slideRect: slideRect,
                notesRect: notesRect
            )
            if !notesText.isEmpty {
                pagesWithNotesCount += 1
            }
            extractedPages.append(
                ExtractedSlideNotesPage(
                    pageIndex: index,
                    slideRect: slideRect,
                    notesRect: notesRect,
                    notesText: notesText
                )
            )
        }
        return (extractedPages, pagesWithNotesCount)
    }

    static func extractNotesText(
        from page: PDFPage,
        pageIndex: Int,
        pageBounds: CGRect,
        slideRect: CGRect,
        notesRect: CGRect
    ) -> String {
        guard notesRect.width > 1, notesRect.height > 1,
              let selection = page.selection(for: notesRect) else {
            return ""
        }

        let rawLines = collectVisualLines(from: selection, on: page, maxAllowedY: slideRect.minY - 1)
        guard !rawLines.isEmpty else { return "" }

        var mergedLines = mergeBaselineFragments(from: rawLines)
        stripTrailingPageNumber(
            from: &mergedLines,
            pageIndex: pageIndex,
            pageBounds: pageBounds
        )
        guard !mergedLines.isEmpty else { return "" }

        let threshold = paragraphBreakThreshold(for: mergedLines)
        let formattedLines = formatVisualLines(mergedLines, paragraphBreakThreshold: threshold)
        return normalizeExtractedText(formattedLines.joined(separator: "\n"))
    }

    static func collectVisualLines(
        from selection: PDFSelection,
        on page: PDFPage,
        maxAllowedY: CGFloat
    ) -> [VisualLine] {
        var lines: [VisualLine] = []
        for lineSelection in selection.selectionsByLine() {
            let bounds = lineSelection.bounds(for: page)
            guard bounds.maxY <= maxAllowedY else { continue }
            let cleaned = normalizeExtractedText(
                (lineSelection.string ?? "").replacingOccurrences(of: "\n", with: " ")
            )
            guard !cleaned.isEmpty else { continue }
            lines.append(VisualLine(bounds: bounds, text: cleaned))
        }
        lines.sort { lhs, rhs in
            if abs(lhs.bounds.midY - rhs.bounds.midY) > 4 {
                return lhs.bounds.maxY > rhs.bounds.maxY
            }
            return lhs.bounds.minX < rhs.bounds.minX
        }
        return lines
    }

    static func mergeBaselineFragments(from sortedLines: [VisualLine]) -> [VisualLine] {
        var merged: [VisualLine] = []
        for line in sortedLines {
            if let last = merged.last,
               abs(last.bounds.midY - line.bounds.midY) <= 4 {
                let horizontalGap = line.bounds.minX - last.bounds.maxX
                let separator = horizontalGap > 2 ? " " : ""
                let combinedText = (last.text + separator + line.text)
                    .trimmingCharacters(in: .whitespaces)
                merged[merged.count - 1] = VisualLine(
                    bounds: last.bounds.union(line.bounds),
                    text: combinedText
                )
            } else {
                merged.append(line)
            }
        }
        return merged
    }

    static func stripTrailingPageNumber(
        from lines: inout [VisualLine],
        pageIndex: Int,
        pageBounds: CGRect
    ) {
        let expectedPageNumber = String(pageIndex + 1)
        guard let last = lines.last,
              last.text == expectedPageNumber,
              last.bounds.minY - pageBounds.minY < 42 else {
            return
        }
        let isIsolated = lines.count == 1
            || (lines[lines.count - 2].bounds.minY - last.bounds.maxY) > 20
        if isIsolated {
            lines.removeLast()
        }
    }

    static func paragraphBreakThreshold(for lines: [VisualLine]) -> CGFloat {
        var positiveGaps: [CGFloat] = []
        var lineHeights: [CGFloat] = []
        for idx in lines.indices {
            lineHeights.append(lines[idx].bounds.height)
            if idx > 0 {
                let gap = lines[idx - 1].bounds.minY - lines[idx].bounds.maxY
                if gap >= 0 {
                    positiveGaps.append(gap)
                }
            }
        }
        let sortedGaps = positiveGaps.sorted()
        let medianGap = sortedGaps.isEmpty ? 3.0 : sortedGaps[sortedGaps.count / 2]
        let sortedHeights = lineHeights.sorted()
        let medianHeight = sortedHeights.isEmpty ? 14.0 : sortedHeights[sortedHeights.count / 2]
        return medianGap + max(medianHeight * 0.65, 8.0)
    }

    static func formatVisualLines(
        _ lines: [VisualLine],
        paragraphBreakThreshold: CGFloat
    ) -> [String] {
        var output: [String] = []
        for idx in lines.indices {
            let text = lines[idx].text
            if idx > 0 {
                let gap = lines[idx - 1].bounds.minY - lines[idx].bounds.maxY
                if gap > paragraphBreakThreshold {
                    output.append("")
                } else if let prev = output.last, hasUnclosedStageDirection(prev) {
                    output[output.count - 1] = "\(prev) \(text)"
                    continue
                }
            }
            output.append(text)
        }
        return output
    }

    static func hasUnclosedStageDirection(_ line: String) -> Bool {
        var depth = 0
        for char in line {
            if char == "[" {
                depth += 1
            } else if char == "]", depth > 0 {
                depth -= 1
            }
        }
        return depth > 0
    }
}

// MARK: - Cropped Slide-Only PDF Generation

private nonisolated extension SlideNotesPDFParser {
    static func makeCroppedSlidesPDF(
        cgDocument: CGPDFDocument,
        pdfDocument: PDFDocument,
        slideRects: [CGRect]
    ) -> Data? {
        guard cgDocument.numberOfPages == slideRects.count, !slideRects.isEmpty else {
            return nil
        }

        let mutableData = NSMutableData()
        var initialBox = CGRect(origin: .zero, size: slideRects[0].size)
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &initialBox, nil) else {
            return nil
        }

        for index in 0 ..< slideRects.count {
            guard let cgPage = cgDocument.page(at: index + 1),
                  let pdfPage = pdfDocument.page(at: index) else {
                return nil
            }
            drawCroppedPage(
                cgPage: cgPage,
                pdfPage: pdfPage,
                slideRect: slideRects[index],
                into: context
            )
        }

        context.closePDF()
        let result = mutableData as Data
        return result.isEmpty ? nil : result
    }

    static func drawCroppedPage(
        cgPage: CGPDFPage,
        pdfPage: PDFPage,
        slideRect: CGRect,
        into context: CGContext
    ) {
        let rotation = ((pdfPage.rotation % 360) + 360) % 360
        let isQuarterTurn = rotation == 90 || rotation == 270
        let outputSize = isQuarterTurn
            ? CGSize(width: slideRect.height, height: slideRect.width)
            : slideRect.size
        var box = CGRect(origin: .zero, size: outputSize)

        context.beginPage(mediaBox: &box)
        context.saveGState()
        context.clip(to: box)

        if rotation == 0 {
            context.translateBy(x: -slideRect.minX, y: -slideRect.minY)
        } else {
            let pageBounds = pdfPage.bounds(for: .cropBox)
            let rotatedSize = isQuarterTurn
                ? CGSize(width: pageBounds.height, height: pageBounds.width)
                : pageBounds.size
            let drawingTransform = cgPage.getDrawingTransform(
                .cropBox,
                rect: CGRect(origin: .zero, size: rotatedSize),
                rotate: 0,
                preserveAspectRatio: true
            )
            let rotatedSlideRect = slideRect.applying(drawingTransform)
            context.translateBy(x: -rotatedSlideRect.minX, y: -rotatedSlideRect.minY)
            context.concatenate(drawingTransform)
        }

        context.drawPDFPage(cgPage)
        context.restoreGState()
        context.endPage()
    }
}
