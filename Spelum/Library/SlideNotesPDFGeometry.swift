import CoreGraphics
import Foundation
import PDFKit

nonisolated extension SlideNotesPDFParser {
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

    static func scanAllPages(
        document: PDFDocument,
        cgDocument: CGPDFDocument
    ) -> [PageGeometryScan]? {
        var pageInfos: [PageGeometryScan] = []
        pageInfos.reserveCapacity(document.pageCount)
        for index in 0 ..< document.pageCount {
            guard let pdfPage = document.page(at: index),
                  let cgPage = cgDocument.page(at: index + 1) else {
                return nil
            }
            let pageBounds = pdfPage.bounds(for: .cropBox)
            guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }
            pageInfos.append(scanPageGeometry(cgPage: cgPage, pageBounds: pageBounds))
        }
        return pageInfos
    }

    static func resolveDocumentLayout(pageInfos: [PageGeometryScan]) -> ResolvedDocumentLayout? {
        let total = pageInfos.count
        guard total > 0 else { return nil }

        let fullBleedPages = pageInfos.filter(\.hasFullBleedContentClip).count
        if fullBleedPages > total / 2 {
            return nil
        }

        let detectedSlideRects = pageInfos.compactMap { $0.slideCandidate?.rect }
        guard !detectedSlideRects.isEmpty else { return nil }

        let consensusSlideRect = findConsensusRect(in: detectedSlideRects, tolerance: 6)
        let matchingSlidePages = pageInfos.filter { info in
            guard let rect = info.slideCandidate?.rect else { return false }
            return rectsMatch(rect, consensusSlideRect, tolerance: 6)
        }.count

        let minimumMatchingPages = total == 1 ? 1 : max(2, Int(ceil(Double(total) * 0.70)))
        guard matchingSlidePages >= minimumMatchingPages else { return nil }

        guard satisfiesNotesLayoutSignal(
            pageInfos: pageInfos,
            minimumMatchingPages: minimumMatchingPages
        ) else {
            return nil
        }

        let detectedNotesClips = pageInfos.compactMap(\.notesClipCandidate)
        let consensusNotesClip = detectedNotesClips.isEmpty
            ? nil
            : findConsensusRect(in: detectedNotesClips, tolerance: 8)

        return buildResolvedRects(
            pageInfos: pageInfos,
            consensusSlideRect: consensusSlideRect,
            consensusNotesClip: consensusNotesClip
        )
    }
}

// MARK: - PDF Operator Scanning

private nonisolated extension SlideNotesPDFParser {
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

        let hasFullBleedClip = state.rects.contains { entry in
            entry.kind == .clip
                && entry.rect.width >= pageBounds.width * 0.96
                && entry.rect.height >= pageBounds.height * 0.96
        }

        let upperCandidates = state.rects.filter { entry in
            isUpperSlideFrameCandidate(entry.rect, in: pageBounds)
        }
        let bestSlide = selectBestSlideCandidate(from: upperCandidates)
        let notesClip = bestSlide.flatMap { slide in
            findNotesClip(in: state.rects, below: slide.rect, pageBounds: pageBounds)
        }

        return PageGeometryScan(
            pageBounds: pageBounds,
            slideCandidate: bestSlide,
            notesClipCandidate: notesClip,
            hasFullBleedContentClip: hasFullBleedClip
        )
    }

    static func makeOperatorTable() -> CGPDFOperatorTableRef? {
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        registerGraphicsStateOperators(on: table)
        registerRectAndClipOperators(on: table)
        registerPaintAndClearOperators(on: table)
        return table
    }

    static func registerGraphicsStateOperators(on table: CGPDFOperatorTableRef) {
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.ctmStack.append(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let previous = state.ctmStack.popLast() { state.ctm = previous }
            state.pendingRect = nil
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info, let matrix = SlideNotesPDFParser.popMatrix(from: scanner) else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.ctm = matrix.concatenating(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.record(CGRect(x: 0, y: 0, width: 1, height: 1), kind: .xObject)
        }
    }

    static func popNumbers(_ count: Int, from scanner: CGPDFScannerRef) -> [CGPDFReal]? {
        var values: [CGPDFReal] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            var num: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &num) else { return nil }
            values.append(num)
        }
        return values.reversed()
    }

    static func popMatrix(from scanner: CGPDFScannerRef) -> CGAffineTransform? {
        guard let vals = popNumbers(6, from: scanner) else { return nil }
        return CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
    }

    static func registerRectAndClipOperators(on table: CGPDFOperatorTableRef) {
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info, let vals = SlideNotesPDFParser.popNumbers(4, from: scanner) else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            state.pendingRect = CGRect(x: vals[0], y: vals[1], width: vals[2], height: vals[3]).standardized
        }
        let clipCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect { state.record(rect, kind: .clip) }
        }
        for name in ["W", "W*"] { CGPDFOperatorTableSetCallback(table, name, clipCallback) }
    }

    static func registerPaintAndClearOperators(on table: CGPDFOperatorTableRef) {
        let strokeCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect {
                state.record(rect, kind: .stroke)
                state.pendingRect = nil
            }
        }
        for name in ["S", "s"] { CGPDFOperatorTableSetCallback(table, name, strokeCallback) }

        let fillCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            let state = Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue()
            if let rect = state.pendingRect {
                state.record(rect, kind: .fill)
                state.pendingRect = nil
            }
        }
        for name in ["f", "F", "f*", "B", "B*"] { CGPDFOperatorTableSetCallback(table, name, fillCallback) }

        let clearPathCallback: CGPDFOperatorCallback = { _, info in
            guard let info else { return }
            Unmanaged<ScannerState>.fromOpaque(info).takeUnretainedValue().pendingRect = nil
        }
        for name in ["n", "m", "l", "c", "v", "y"] { CGPDFOperatorTableSetCallback(table, name, clearPathCallback) }
    }
}

// MARK: - Candidate Scoring & Layout Resolution

private nonisolated extension SlideNotesPDFParser {
    static func isUpperSlideFrameCandidate(_ rect: CGRect, in pageBounds: CGRect) -> Bool {
        let pageW = pageBounds.width
        let pageH = pageBounds.height
        guard pageW > 0, pageH > 0 else { return false }

        let widthRatio = rect.width / pageW
        let heightRatio = rect.height / pageH
        let aspectRatio = rect.width / rect.height
        let normalizedMinY = (rect.minY - pageBounds.minY) / pageH
        let normalizedMaxY = (rect.maxY - pageBounds.minY) / pageH
        let centerOffsetRatio = abs(rect.midX - pageBounds.midX) / pageW

        let sizeValid = (0.35 ... 0.96).contains(widthRatio)
            && (0.18 ... 0.58).contains(heightRatio)
            && (0.95 ... 2.40).contains(aspectRatio)
        let positionValid = normalizedMinY >= 0.40
            && (0.72 ... 0.995).contains(normalizedMaxY)
            && centerOffsetRatio <= 0.08
        return sizeValid && positionValid
    }

    static func findNotesClip(
        in rects: [GeometryRect],
        below slideRect: CGRect,
        pageBounds: CGRect
    ) -> CGRect? {
        rects
            .filter { entry in
                entry.kind == .clip
                    && entry.rect.maxY <= slideRect.minY + 2
                    && entry.rect.width >= pageBounds.width * 0.60
                    && entry.rect.height >= pageBounds.height * 0.18
                    && entry.rect.minY <= pageBounds.minY + pageBounds.height * 0.20
            }
            .max { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }?
            .rect
    }

    static func selectBestSlideCandidate(from candidates: [GeometryRect]) -> GeometryRect? {
        guard let largest = candidates.max(by: {
            ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height)
        }) else {
            return nil
        }

        let largestArea = largest.rect.width * largest.rect.height
        let nearLargest = candidates.filter { ($0.rect.width * $0.rect.height) >= largestArea * 0.92 }
        return nearLargest.max { lhs, rhs in
            let leftPriority = candidatePriority(lhs.kind)
            let rightPriority = candidatePriority(rhs.kind)
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            let leftArea = lhs.rect.width * lhs.rect.height
            let rightArea = rhs.rect.width * rhs.rect.height
            if abs(leftArea - rightArea) > 2 { return leftArea < rightArea }
            return lhs.order > rhs.order
        }
    }

    static func candidatePriority(_ kind: GeometryKind) -> Int {
        switch kind {
        case .clip: 4
        case .xObject: 3
        case .stroke: 2
        case .fill: 1
        }
    }

    static func satisfiesNotesLayoutSignal(
        pageInfos: [PageGeometryScan],
        minimumMatchingPages: Int
    ) -> Bool {
        let pagesWithExplicitNotesClip = pageInfos.filter { $0.notesClipCandidate != nil }.count
        if pagesWithExplicitNotesClip >= minimumMatchingPages {
            return true
        }
        let nonWidescreenPages = pageInfos.filter { info in
            (info.pageBounds.width / info.pageBounds.height) <= 1.42
        }.count
        return nonWidescreenPages >= minimumMatchingPages
    }

    static func buildResolvedRects(
        pageInfos: [PageGeometryScan],
        consensusSlideRect: CGRect,
        consensusNotesClip: CGRect?
    ) -> ResolvedDocumentLayout? {
        var slideRects: [CGRect] = []
        var notesRects: [CGRect] = []
        slideRects.reserveCapacity(pageInfos.count)
        notesRects.reserveCapacity(pageInfos.count)

        for info in pageInfos {
            let candidateRect: CGRect
            if let pageRect = info.slideCandidate?.rect,
               rectsMatch(pageRect, consensusSlideRect, tolerance: 6) {
                candidateRect = pageRect
            } else {
                candidateRect = consensusSlideRect.intersection(info.pageBounds)
            }
            let clampedSlide = candidateRect.intersection(info.pageBounds)
            guard clampedSlide.width > 10, clampedSlide.height > 10 else { return nil }
            slideRects.append(clampedSlide)
            notesRects.append(
                resolvedNotesRect(
                    for: info,
                    slideRect: clampedSlide,
                    consensusNotesClip: consensusNotesClip
                )
            )
        }
        return ResolvedDocumentLayout(slideRects: slideRects, notesRects: notesRects)
    }

    static func resolvedNotesRect(
        for info: PageGeometryScan,
        slideRect: CGRect,
        consensusNotesClip: CGRect?
    ) -> CGRect {
        if let clip = info.notesClipCandidate ?? consensusNotesClip {
            let cappedHeight = max(0, min(clip.maxY, slideRect.minY - 2) - clip.minY)
            return CGRect(x: clip.minX, y: clip.minY, width: clip.width, height: cappedHeight)
        }
        let height = max(0, slideRect.minY - info.pageBounds.minY - 2)
        return CGRect(
            x: info.pageBounds.minX,
            y: info.pageBounds.minY,
            width: info.pageBounds.width,
            height: height
        )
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
        return CGRect(
            x: bestCluster.map(\.minX).reduce(0, +) / count,
            y: bestCluster.map(\.minY).reduce(0, +) / count,
            width: bestCluster.map(\.width).reduce(0, +) / count,
            height: bestCluster.map(\.height).reduce(0, +) / count
        )
    }

    static func rectsMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }
}
