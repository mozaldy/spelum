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

        let pageCount = document.pageCount
        var pageInfos: [PageGeometryScan] = []
        pageInfos.reserveCapacity(pageCount)

        for index in 0 ..< pageCount {
            guard let pdfPage = document.page(at: index),
                  let cgPage = cgDocument.page(at: index + 1) else {
                return nil
            }
            let pageBounds = pdfPage.bounds(for: .cropBox)
            guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }
            pageInfos.append(scanPageGeometry(cgPage: cgPage, pageBounds: pageBounds))
        }

        guard let layout = resolveDocumentLayout(pageInfos: pageInfos) else {
            return nil
        }

        var extractedPages: [ExtractedSlideNotesPage] = []
        extractedPages.reserveCapacity(pageCount)
        var pagesWithNotesCount = 0

        for index in 0 ..< pageCount {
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

        // Require at least one page with substantive extracted presenter notes so
        // pure slide decks or blank templates are never misclassified as notes PDFs.
        guard pagesWithNotesCount > 0 else {
            return nil
        }

        guard let croppedPDFData = makeCroppedSlidesPDF(
            cgDocument: cgDocument,
            pdfDocument: document,
            slideRects: layout.slideRects
        ) else {
            return nil
        }

        let generatedScript = buildAnnotatedScript(from: extractedPages)
        return ExtractedSlidesWithNotesPDF(
            pages: extractedPages,
            croppedPDFData: croppedPDFData,
            generatedScript: generatedScript,
            pagesWithNotesCount: pagesWithNotesCount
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

        // Trim trailing spaces on each line while preserving intentional blank lines.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        text = lines.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Page Geometry Scanning

private nonisolated extension SlideNotesPDFParser {
    enum GeometryKind {
        case clip
        case stroke
        case xObject
        case fill
    }

    struct GeometryRect {
        let rect: CGRect
        let kind: GeometryKind
        let order: Int
    }

    struct PageGeometryScan {
        let pageBounds: CGRect
        let slideCandidate: GeometryRect?
        let notesClipCandidate: CGRect?
        let hasFullBleedContentClip: Bool
    }

    struct ResolvedDocumentLayout {
        let slideRects: [CGRect]
        let notesRects: [CGRect]
    }

    final class ScannerState {
        var ctm: CGAffineTransform = .identity
        var ctmStack: [CGAffineTransform] = []
        var pendingRect: CGRect?
        var rects: [GeometryRect] = []
        var orderCounter = 0

        func record(_ rect: CGRect, kind: GeometryKind) {
            let transformed = rect.applying(ctm).standardized
            guard transformed.width.isFinite,
                  transformed.height.isFinite,
                  transformed.width > 1,
                  transformed.height > 1 else {
                return
            }
            rects.append(GeometryRect(rect: transformed, kind: kind, order: orderCounter))
            orderCounter += 1
        }
    }

    static func makeOperatorTable() -> CGPDFOperatorTableRef? {
        guard let table = CGPDFOperatorTableCreate() else { return nil }

        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.ctmStack.append(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let previous = state.ctmStack.popLast() {
                state.ctm = previous
            }
            state.pendingRect = nil
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info else { return }
            var f: CGPDFReal = 0
            var e: CGPDFReal = 0
            var d: CGPDFReal = 0
            var c: CGPDFReal = 0
            var b: CGPDFReal = 0
            var a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f),
                  CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d),
                  CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b),
                  CGPDFScannerPopNumber(scanner, &a) else {
                return
            }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            let matrix = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
            state.ctm = matrix.concatenating(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info else { return }
            var h: CGPDFReal = 0
            var w: CGPDFReal = 0
            var y: CGPDFReal = 0
            var x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &h),
                  CGPDFScannerPopNumber(scanner, &w),
                  CGPDFScannerPopNumber(scanner, &y),
                  CGPDFScannerPopNumber(scanner, &x) else {
                return
            }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.pendingRect = CGRect(x: x, y: y, width: w, height: h).standardized
        }

        let clipCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect {
                state.record(rect, kind: .clip)
            }
        }
        CGPDFOperatorTableSetCallback(table, "W", clipCallback)
        CGPDFOperatorTableSetCallback(table, "W*", clipCallback)

        let strokeCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect {
                state.record(rect, kind: .stroke)
                state.pendingRect = nil
            }
        }
        CGPDFOperatorTableSetCallback(table, "S", strokeCallback)
        CGPDFOperatorTableSetCallback(table, "s", strokeCallback)

        let fillCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect {
                state.record(rect, kind: .fill)
                state.pendingRect = nil
            }
        }
        CGPDFOperatorTableSetCallback(table, "f", fillCallback)
        CGPDFOperatorTableSetCallback(table, "F", fillCallback)
        CGPDFOperatorTableSetCallback(table, "f*", fillCallback)
        CGPDFOperatorTableSetCallback(table, "B", fillCallback)
        CGPDFOperatorTableSetCallback(table, "B*", fillCallback)

        let clearPathCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.pendingRect = nil
        }
        CGPDFOperatorTableSetCallback(table, "n", clearPathCallback)
        CGPDFOperatorTableSetCallback(table, "m", clearPathCallback)
        CGPDFOperatorTableSetCallback(table, "l", clearPathCallback)
        CGPDFOperatorTableSetCallback(table, "c", clearPathCallback)
        CGPDFOperatorTableSetCallback(table, "v", clearPathCallback)
        CGPDFOperatorTableSetCallback(table, "y", clearPathCallback)

        CGPDFOperatorTableSetCallback(table, "Do") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.record(CGRect(x: 0, y: 0, width: 1, height: 1), kind: .xObject)
        }

        return table
    }

    static func scanPageGeometry(cgPage: CGPDFPage, pageBounds: CGRect) -> PageGeometryScan {
        let state = ScannerState()
        if let table = makeOperatorTable() {
            let stream = CGPDFContentStreamCreateWithPage(cgPage)
            let info = Unmanaged.passUnretained(state).toOpaque()
            let scanner = CGPDFScannerCreate(stream, table, info)
            CGPDFScannerScan(scanner)
            CGPDFScannerRelease(scanner)
            CGPDFContentStreamRelease(stream)
            CGPDFOperatorTableRelease(table)
        }

        let pageW = pageBounds.width
        let pageH = pageBounds.height
        let pageMidX = pageBounds.midX

        // A full-bleed clip covering >= 96% of both dimensions indicates a full-page slide export
        // (such as Keynote "Individual Slides" at 1920x1080).
        let hasFullBleedClip = state.rects.contains { entry in
            entry.kind == .clip
                && entry.rect.width >= pageW * 0.96
                && entry.rect.height >= pageH * 0.96
        }

        let upperCandidates = state.rects.filter { entry in
            isUpperSlideFrameCandidate(entry.rect, in: pageBounds, pageMidX: pageMidX)
        }
        let bestSlide = selectBestSlideCandidate(from: upperCandidates)

        let notesClip: CGRect?
        if let slideRect = bestSlide?.rect {
            notesClip = state.rects
                .filter { entry in
                    entry.kind == .clip
                        && entry.rect.maxY <= slideRect.minY + 2
                        && entry.rect.width >= pageW * 0.60
                        && entry.rect.height >= pageH * 0.18
                        && entry.rect.minY <= pageBounds.minY + pageH * 0.20
                }
                .max { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }?
                .rect
        } else {
            notesClip = nil
        }

        return PageGeometryScan(
            pageBounds: pageBounds,
            slideCandidate: bestSlide,
            notesClipCandidate: notesClip,
            hasFullBleedContentClip: hasFullBleedClip
        )
    }

    static func isUpperSlideFrameCandidate(
        _ rect: CGRect,
        in pageBounds: CGRect,
        pageMidX: CGFloat
    ) -> Bool {
        let pageW = pageBounds.width
        let pageH = pageBounds.height
        guard pageW > 0, pageH > 0 else { return false }

        let widthRatio = rect.width / pageW
        let heightRatio = rect.height / pageH
        let aspectRatio = rect.width / rect.height

        // Inset slide box in upper half of the page (covers Keynote 1024x768, US Letter / A4 portrait,
        // 16:9, 16:10, and 4:3 slides).
        guard widthRatio >= 0.35, widthRatio <= 0.96 else { return false }
        guard heightRatio >= 0.18, heightRatio <= 0.58 else { return false }
        guard aspectRatio >= 0.95, aspectRatio <= 2.40 else { return false }

        let normalizedMinY = (rect.minY - pageBounds.minY) / pageH
        let normalizedMaxY = (rect.maxY - pageBounds.minY) / pageH
        let centerOffsetRatio = abs(rect.midX - pageMidX) / pageW

        guard normalizedMinY >= 0.40 else { return false }
        guard normalizedMaxY >= 0.72, normalizedMaxY <= 0.995 else { return false }
        guard centerOffsetRatio <= 0.08 else { return false }

        return true
    }

    static func selectBestSlideCandidate(from candidates: [GeometryRect]) -> GeometryRect? {
        guard !candidates.isEmpty else { return nil }
        // Prefer clip rects over xObject/stroke/fill rects, and within the same tier prefer
        // the largest area (tie-breaking by earliest drawing order).
        func priority(_ kind: GeometryKind) -> Int {
            switch kind {
            case .clip: 4
            case .xObject: 3
            case .stroke: 2
            case .fill: 1
            }
        }

        // First find the largest candidate overall to anchor the outer slide boundary.
        guard let largest = candidates.max(by: {
            ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height)
        }) else {
            return nil
        }
        let largestArea = largest.rect.width * largest.rect.height

        // Among candidates within 92% of the largest area (e.g. Keynote's 504x284 clip inset
        // inside its 504.25x284.25 hairline border stroke), prefer higher kind priority.
        let nearLargest = candidates.filter { ($0.rect.width * $0.rect.height) >= largestArea * 0.92 }
        return nearLargest.max { lhs, rhs in
            let lp = priority(lhs.kind)
            let rp = priority(rhs.kind)
            if lp != rp { return lp < rp }
            let la = lhs.rect.width * lhs.rect.height
            let ra = rhs.rect.width * rhs.rect.height
            if abs(la - ra) > 2 { return la < ra }
            return lhs.order > rhs.order
        }
    }

    static func resolveDocumentLayout(pageInfos: [PageGeometryScan]) -> ResolvedDocumentLayout? {
        let total = pageInfos.count
        guard total > 0 else { return nil }

        // Full-bleed slide exports (like Keynote Individual Slides) clip every page to 100% bounds.
        let fullBleedPages = pageInfos.filter(\.hasFullBleedContentClip).count
        if fullBleedPages > total / 2 {
            return nil
        }

        let detectedSlideRects = pageInfos.compactMap { $0.slideCandidate?.rect }
        guard !detectedSlideRects.isEmpty else { return nil }

        // Find the consensus slide rectangle (cluster of rects within ±6pt).
        let consensusSlideRect = findConsensusRect(in: detectedSlideRects, tolerance: 6)
        let matchingSlidePages = pageInfos.filter { info in
            guard let rect = info.slideCandidate?.rect else { return false }
            return rectsMatch(rect, consensusSlideRect, tolerance: 6)
        }.count

        // Require strong cross-page geometric consistency so normal slide decks with varying
        // upper-half shapes or diagrams are never misclassified.
        let minimumMatchingPages = total == 1 ? 1 : max(2, Int(ceil(Double(total) * 0.70)))
        guard matchingSlidePages >= minimumMatchingPages else {
            return nil
        }

        let pagesWithExplicitNotesClip = pageInfos.filter { $0.notesClipCandidate != nil }.count
        let hasExplicitNotesClipSignal = pagesWithExplicitNotesClip >= minimumMatchingPages

        // If there is no explicit lower-half notes clip container (e.g. PowerPoint / Google Slides
        // portrait Notes Pages), require the page itself to be portrait or 4:3 (<= 1.42 aspect ratio),
        // never a widescreen 16:9 slide canvas.
        if !hasExplicitNotesClipSignal {
            let nonWidescreenPages = pageInfos.filter { info in
                (info.pageBounds.width / info.pageBounds.height) <= 1.42
            }.count
            guard nonWidescreenPages >= minimumMatchingPages else {
                return nil
            }
        }

        let consensusNotesClip: CGRect?
        let detectedNotesClips = pageInfos.compactMap(\.notesClipCandidate)
        if !detectedNotesClips.isEmpty {
            consensusNotesClip = findConsensusRect(in: detectedNotesClips, tolerance: 8)
        } else {
            consensusNotesClip = nil
        }

        var slideRects: [CGRect] = []
        var notesRects: [CGRect] = []
        slideRects.reserveCapacity(total)
        notesRects.reserveCapacity(total)

        for info in pageInfos {
            let slideRect: CGRect
            if let pageRect = info.slideCandidate?.rect,
               rectsMatch(pageRect, consensusSlideRect, tolerance: 6) {
                slideRect = pageRect
            } else {
                slideRect = consensusSlideRect.intersection(info.pageBounds)
            }
            let clampedSlide = slideRect.intersection(info.pageBounds)
            guard clampedSlide.width > 10, clampedSlide.height > 10 else { return nil }
            slideRects.append(clampedSlide)

            let notesRect: CGRect
            if let clip = info.notesClipCandidate ?? consensusNotesClip {
                let cappedHeight = max(0, min(clip.maxY, clampedSlide.minY - 2) - clip.minY)
                notesRect = CGRect(x: clip.minX, y: clip.minY, width: clip.width, height: cappedHeight)
            } else {
                let height = max(0, clampedSlide.minY - info.pageBounds.minY - 2)
                notesRect = CGRect(
                    x: info.pageBounds.minX,
                    y: info.pageBounds.minY,
                    width: info.pageBounds.width,
                    height: height
                )
            }
            notesRects.append(notesRect)
        }

        return ResolvedDocumentLayout(slideRects: slideRects, notesRects: notesRects)
    }

    static func findConsensusRect(in rects: [CGRect], tolerance: CGFloat) -> CGRect {
        var bestCluster: [CGRect] = [rects[0]]
        for anchor in rects {
            let cluster = rects.filter { rectsMatch($0, anchor, tolerance: tolerance) }
            if cluster.count > bestCluster.count {
                bestCluster = cluster
            }
        }
        let count = CGFloat(bestCluster.count)
        let avgX = bestCluster.map(\.minX).reduce(0, +) / count
        let avgY = bestCluster.map(\.minY).reduce(0, +) / count
        let avgW = bestCluster.map(\.width).reduce(0, +) / count
        let avgH = bestCluster.map(\.height).reduce(0, +) / count
        return CGRect(x: avgX, y: avgY, width: avgW, height: avgH)
    }

    static func rectsMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }
}

// MARK: - Presenter Notes Text Extraction

private nonisolated extension SlideNotesPDFParser {
    struct VisualLine {
        let bounds: CGRect
        let text: String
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

        let maxAllowedY = slideRect.minY - 1
        var rawLines: [VisualLine] = []

        for lineSelection in selection.selectionsByLine() {
            let bounds = lineSelection.bounds(for: page)
            // Never allow text overlapping the slide frame to bleed into presenter notes.
            guard bounds.maxY <= maxAllowedY else { continue }
            let cleaned = normalizeExtractedText(
                (lineSelection.string ?? "").replacingOccurrences(of: "\n", with: " ")
            )
            guard !cleaned.isEmpty else { continue }
            rawLines.append(VisualLine(bounds: bounds, text: cleaned))
        }

        guard !rawLines.isEmpty else { return "" }

        // Sort top-to-bottom (descending maxY in PDF coordinates), then left-to-right.
        rawLines.sort { lhs, rhs in
            if abs(lhs.bounds.midY - rhs.bounds.midY) > 4 {
                return lhs.bounds.maxY > rhs.bounds.maxY
            }
            return lhs.bounds.minX < rhs.bounds.minX
        }

        // Merge fragments sitting on the same visual baseline.
        var mergedLines: [VisualLine] = []
        for line in rawLines {
            if let last = mergedLines.last,
               abs(last.bounds.midY - line.bounds.midY) <= 4 {
                let horizontalGap = line.bounds.minX - last.bounds.maxX
                let separator = horizontalGap > 2 ? " " : ""
                let combinedText = (last.text + separator + line.text)
                    .trimmingCharacters(in: .whitespaces)
                mergedLines[mergedLines.count - 1] = VisualLine(
                    bounds: last.bounds.union(line.bounds),
                    text: combinedText
                )
            } else {
                mergedLines.append(line)
            }
        }

        // Strip standalone page-number footers (e.g., "1" or "10" at the bottom margin).
        let expectedPageNumber = String(pageIndex + 1)
        if let last = mergedLines.last,
           last.text == expectedPageNumber,
           last.bounds.minY - pageBounds.minY < 42,
           (mergedLines.count == 1 || (mergedLines[mergedLines.count - 2].bounds.minY - last.bounds.maxY) > 20) {
            mergedLines.removeLast()
        }

        guard !mergedLines.isEmpty else { return "" }

        // Compute typical line spacing to detect intentional paragraph breaks.
        var positiveGaps: [CGFloat] = []
        var lineHeights: [CGFloat] = []
        for idx in mergedLines.indices {
            lineHeights.append(mergedLines[idx].bounds.height)
            if idx > 0 {
                let gap = mergedLines[idx - 1].bounds.minY - mergedLines[idx].bounds.maxY
                if gap >= 0 {
                    positiveGaps.append(gap)
                }
            }
        }
        let sortedGaps = positiveGaps.sorted()
        let medianGap = sortedGaps.isEmpty ? 3.0 : sortedGaps[sortedGaps.count / 2]
        let sortedHeights = lineHeights.sorted()
        let medianHeight = sortedHeights.isEmpty ? 14.0 : sortedHeights[sortedHeights.count / 2]
        let paragraphBreakThreshold = medianGap + max(medianHeight * 0.65, 8.0)

        var outputLines: [String] = []
        for idx in mergedLines.indices {
            let text = mergedLines[idx].text
            if idx > 0 {
                let gap = mergedLines[idx - 1].bounds.minY - mergedLines[idx].bounds.maxY
                if gap > paragraphBreakThreshold {
                    outputLines.append("")
                } else if let prev = outputLines.last,
                          hasUnclosedStageDirection(prev) {
                    // Rejoin a wrapped [stage direction] onto one line so inline parser keeps it intact.
                    outputLines[outputLines.count - 1] = "\(prev) \(text)"
                    continue
                }
            }
            outputLines.append(text)
        }

        return normalizeExtractedText(outputLines.joined(separator: "\n"))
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
            let slideRect = slideRects[index]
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
                let drawingTransform = cgPage.getDrawingTransform(
                    .cropBox,
                    rect: CGRect(origin: .zero, size: isQuarterTurn
                        ? CGSize(width: pageBounds.height, height: pageBounds.width)
                        : pageBounds.size),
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

        context.closePDF()
        let result = mutableData as Data
        return result.isEmpty ? nil : result
    }
}
