import CoreGraphics
import Foundation
import PDFKit
import SwiftData
import Testing
import UIKit
@testable import Spelum

@Suite("Slides-with-Notes PDF Import & Cropping")
@MainActor
struct SlideNotesPDFImportTests {
    @Test("Keynote-style Slides-with-Notes PDF extracts script, normalizes ligatures, and crops slides cleanly")
    func keynoteSlidesWithNotesExtractionAndImport() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "KeynoteNotesPDF")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("TIKOOMDEMO.pdf")
        try Self.writeSyntheticKeynoteNotesPDF(
            to: pdfURL,
            slides: [
                SyntheticNotesSlide(
                    slideTitle: "Demand exceeds capacity",
                    slideFillColor: UIColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1.0),
                    notesLines: [
                        "[STEP IN — EYE CONTACT, WARM & RELATABLE]",
                        "A nearby cell tower / can only handle so much tra\u{FB03}c at once. //"
                    ]
                ),
                SyntheticNotesSlide(
                    slideTitle: "Tikoom Overview",
                    slideFillColor: UIColor(red: 0.08, green: 0.12, blue: 0.16, alpha: 1.0),
                    notesLines: [
                        "[SLOW DOWN — CLEARLY ARTICULATE BOTH WORDS]",
                        "Completely. O\u{FB04}ine. \u{2193} //",
                        "But here's what makes Tikoom di\u{FB00}erent. //"
                    ]
                )
            ]
        )

        let staged = try SlideDeckStorage.inspectAndStagePDF(from: pdfURL)
        defer { SlideDeckStorage.removeStagedFile(at: staged.stagedURL) }

        #expect(staged.isSlidesWithNotes)
        #expect(staged.pageCount == 2)
        #expect(staged.extractedNotesSlideCount == 2)
        #expect(staged.suggestedTitle == "TIKOOMDEMO")

        // Cropped slides should be ~16:9 (504 / 284 ≈ 1.7746), not 4:3 (1024 / 768 = 1.333).
        for ratio in staged.pageAspectRatios {
            #expect(abs(ratio - (504.0 / 284.0)) < 0.02)
        }

        let extractedScript = try #require(staged.extractedNotesScript)
        #expect(extractedScript.contains("## Slide 1"))
        #expect(extractedScript.contains("## Slide 2"))
        #expect(extractedScript.contains("[STEP IN — EYE CONTACT, WARM & RELATABLE]"))
        #expect(extractedScript.contains("traffic at once. //"))
        #expect(extractedScript.contains("Completely. Offline. \u{2193} //"))
        #expect(extractedScript.contains("Tikoom different. //"))
        // Text drawn inside the slide artwork must NOT leak into the speaker script.
        #expect(!extractedScript.contains("Demand exceeds capacity"))
        #expect(!extractedScript.contains("Tikoom Overview"))

        let plan = SlidePairingPlan.build(
            scriptText: extractedScript,
            pdfPageCount: staged.pageCount,
            pdfAspectRatios: staged.pageAspectRatios
        )
        #expect(plan.isValidForImport)
        #expect(plan.explicitHeadingCount == 2)
        #expect(plan.pairedCount == 2)

        // Rendered cropped slide must fill its corners with the dark slide background (no white notes page margin).
        let rendered = try #require(
            SlideDeckRenderer.shared.renderPageSync(
                url: staged.stagedURL,
                pageIndex: 0,
                maxPixelDimension: 400
            )
        )
        #expect(rendered.size.width > rendered.size.height)
        let cornerLuma = Self.averageCornerLuminance(of: rendered)
        #expect(cornerLuma < 0.25)

        // End-to-end atomic persistence via PresentationStore.
        let container = try PresentationStore.makeModelContainer(storeURL: workspace.storeURL)
        let store = PresentationStore(modelContext: container.mainContext, storageRootURL: workspace.storageRoot)
        let presentation = try store.importSlidesWithNotesPDF(fromFileURL: pdfURL)

        #expect(presentation.title == "TIKOOMDEMO")
        let revision = try #require(store.currentTalkRevision(for: presentation))
        #expect(revision.slideDeckPageCount == 2)
        let deckPath = try #require(revision.slideDeckRelativePath)
        let storedDeckURL = try #require(store.resolvedDeckURL(for: deckPath))
        let storedPDF = try #require(PDFDocument(url: storedDeckURL))
        #expect(storedPDF.pageCount == 2)
        let firstPageBounds = try #require(storedPDF.page(at: 0)).bounds(for: .cropBox)
        #expect(abs(firstPageBounds.minX) < 0.5)
        #expect(abs(firstPageBounds.minY) < 0.5)
        #expect(abs((firstPageBounds.width / firstPageBounds.height) - (504.0 / 284.0)) < 0.02)

        let sections = store.orderedSections(in: revision)
        #expect(sections.count == 1)
        #expect(sections[0].slideReferences.map(\.pdfPageIndex) == [0, 1])
    }

    @Test("Portrait Notes PDF without explicit notes clip rejoins wrapped directions and strips page numbers")
    func portraitNotesPDFWithoutNotesClip() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "PortraitNotesPDF")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("PortraitTalk.pdf")
        try Self.writeSyntheticPortraitNotesPDF(
            to: pdfURL,
            slides: [
                SyntheticNotesSlide(
                    slideTitle: "Opening Visual",
                    slideFillColor: UIColor(red: 0.10, green: 0.15, blue: 0.25, alpha: 1.0),
                    notesLines: [
                        "[LOOK DIRECTLY AT THE AUDIENCE —",
                        "PAUSE FOR ONE BEAT]",
                        "Welcome everyone. / Let's dive right in. //"
                    ]
                ),
                SyntheticNotesSlide(
                    slideTitle: "Closing Visual",
                    slideFillColor: UIColor(red: 0.15, green: 0.10, blue: 0.20, alpha: 1.0),
                    notesLines: [
                        "Thank you for listening. //"
                    ]
                )
            ]
        )

        let extracted = try #require(SlideNotesPDFParser.extract(from: pdfURL))
        #expect(extracted.pages.count == 2)
        #expect(extracted.pagesWithNotesCount == 2)

        // Wrapped [stage direction] should be rejoined on a single line so AnnotatedScriptParser parses it.
        let parsed = AnnotatedScriptParser.parseDocument(extracted.generatedScript)
        #expect(parsed.explicitSlides.count == 2)
        #expect(parsed.explicitSlides[0].stageDirections == ["[LOOK DIRECTLY AT THE AUDIENCE — PAUSE FOR ONE BEAT]"])
        #expect(parsed.explicitSlides[0].spokenLines == ["Welcome everyone. Let's dive right in."])
        // Bottom margin page numbers ("1", "2") must not appear in spoken lines.
        #expect(parsed.explicitSlides[1].spokenLines == ["Thank you for listening."])
    }

    @Test("Slides-with-Notes PDF with an empty-notes slide still preserves 1-to-1 slide pairing")
    func partialNotesPreservesSlideOrderAndPairing() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "PartialNotesPDF")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("PartialNotes.pdf")
        try Self.writeSyntheticKeynoteNotesPDF(
            to: pdfURL,
            slides: [
                SyntheticNotesSlide(
                    slideTitle: "Slide One",
                    slideFillColor: .black,
                    notesLines: ["Opening hook. //"]
                ),
                SyntheticNotesSlide(
                    slideTitle: "Visual Interlude",
                    slideFillColor: .darkGray,
                    notesLines: []
                ),
                SyntheticNotesSlide(
                    slideTitle: "Slide Three",
                    slideFillColor: .black,
                    notesLines: ["Closing point. //"]
                )
            ]
        )

        let staged = try SlideDeckStorage.inspectAndStagePDF(from: pdfURL)
        defer { SlideDeckStorage.removeStagedFile(at: staged.stagedURL) }

        #expect(staged.isSlidesWithNotes)
        #expect(staged.pageCount == 3)
        #expect(staged.extractedNotesSlideCount == 2)

        let script = try #require(staged.extractedNotesScript)
        let plan = SlidePairingPlan.build(
            scriptText: script,
            pdfPageCount: staged.pageCount,
            pdfAspectRatios: staged.pageAspectRatios
        )
        #expect(plan.isValidForImport)
        #expect(plan.explicitHeadingCount == 3)
        #expect(plan.pairedCount == 3)
    }

    @Test("Regular full-bleed static slide PDFs are never misclassified as Slides-with-Notes PDFs")
    func staticSlidePDFsDoNotFalsePositive() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "StaticDeckNoFalsePositive")
        defer { workspace.cleanup() }

        let staticURL = workspace.storageRoot.appendingPathComponent("StaticDeck.pdf")
        try SyntheticPDFTestHelper.writeMultiPagePDF(
            to: staticURL,
            pageTitles: ["Intro", "Problem", "Solution"]
        )

        #expect(SlideNotesPDFParser.extract(from: staticURL) == nil)

        let staged = try SlideDeckStorage.inspectAndStagePDF(from: staticURL)
        defer { SlideDeckStorage.removeStagedFile(at: staged.stagedURL) }
        #expect(!staged.isSlidesWithNotes)
        #expect(staged.extractedNotesScript == nil)
        #expect(staged.pageCount == 3)

        let container = try PresentationStore.makeModelContainer(storeURL: workspace.storeURL)
        let store = PresentationStore(modelContext: container.mainContext, storageRootURL: workspace.storageRoot)
        #expect(throws: PresentationImportError.noPresenterNotesFound) {
            try store.importSlidesWithNotesPDF(fromFileURL: staticURL)
        }

        // Also ensure a 16:9 white-background slide with an upper graphic box and lower bullet text
        // does NOT false-positive as a Slides-with-Notes PDF.
        let widescreenWhiteURL = workspace.storageRoot.appendingPathComponent("WhiteSlide.pdf")
        try Self.writeWidescreenSlideWithTopBoxAndBottomBullets(to: widescreenWhiteURL)
        #expect(SlideNotesPDFParser.extract(from: widescreenWhiteURL) == nil)
    }
}

// MARK: - Synthetic Notes PDF Builders

private extension SlideNotesPDFImportTests {
    struct SyntheticNotesSlide {
        let slideTitle: String
        let slideFillColor: UIColor
        let notesLines: [String]
    }

    /// Mirrors Keynote's exact 1024x768 "Slides with Notes" PDF geometry:
    /// upper 504x284 slide clip at PDF y=[428..712], lower 1006x357 notes clip at PDF y=[9..366].
    static func writeSyntheticKeynoteNotesPDF(
        to url: URL,
        slides: [SyntheticNotesSlide]
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let pageSize = CGSize(width: 1024, height: 768)
        let pageBounds = CGRect(origin: .zero, size: pageSize)
        // UIKit top-down rect corresponding to PDF (260, 428, 504, 284):
        // topY = 768 - (428 + 284) = 56
        let slideUIKitRect = CGRect(x: 260, y: 56, width: 504, height: 284)
        // UIKit top-down rect corresponding to PDF (9, 9, 1006, 357):
        // topY = 768 - (9 + 357) = 402
        let notesUIKitRect = CGRect(x: 9, y: 402, width: 1006, height: 357)

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        let data = renderer.pdfData { context in
            for slide in slides {
                context.beginPage()
                let cg = context.cgContext

                UIColor.white.setFill()
                cg.fill(pageBounds)

                // Hairline border stroke around slide (matching Keynote).
                cg.saveGState()
                UIColor.black.setStroke()
                cg.setLineWidth(0.25)
                cg.stroke(slideUIKitRect.insetBy(dx: -0.125, dy: -0.125))
                cg.restoreGState()

                // Clipped slide artwork region.
                cg.saveGState()
                cg.clip(to: slideUIKitRect)
                slide.slideFillColor.setFill()
                cg.fill(slideUIKitRect)
                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 24),
                    .foregroundColor: UIColor.white
                ]
                (slide.slideTitle as NSString).draw(
                    in: CGRect(x: slideUIKitRect.minX + 24, y: slideUIKitRect.minY + 32, width: 456, height: 40),
                    withAttributes: titleAttrs
                )
                cg.restoreGState()

                // Clipped presenter notes region.
                cg.saveGState()
                cg.clip(to: notesUIKitRect)
                let notesAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 13),
                    .foregroundColor: UIColor.black
                ]
                var y = notesUIKitRect.minY + 4
                for line in slide.notesLines {
                    (line as NSString).draw(
                        in: CGRect(x: 29, y: y, width: 960, height: 18),
                        withAttributes: notesAttrs
                    )
                    y += 18
                }
                cg.restoreGState()
            }
        }
        try data.write(to: url, options: .atomic)
    }

    /// Mirrors PowerPoint / Google Slides US Letter portrait "Notes Pages" layout (612x792)
    /// with a centered upper slide box, notes text below, and a bottom-margin page number.
    static func writeSyntheticPortraitNotesPDF(
        to url: URL,
        slides: [SyntheticNotesSlide]
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let pageSize = CGSize(width: 612, height: 792)
        let pageBounds = CGRect(origin: .zero, size: pageSize)
        // Centered 480x270 slide near top (UIKit y=54..324 -> PDF y=468..738).
        let slideUIKitRect = CGRect(x: 66, y: 54, width: 480, height: 270)

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        let data = renderer.pdfData { context in
            for (index, slide) in slides.enumerated() {
                context.beginPage()
                let cg = context.cgContext

                UIColor.white.setFill()
                cg.fill(pageBounds)

                cg.saveGState()
                cg.clip(to: slideUIKitRect)
                slide.slideFillColor.setFill()
                cg.fill(slideUIKitRect)
                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 22),
                    .foregroundColor: UIColor.white
                ]
                (slide.slideTitle as NSString).draw(
                    in: CGRect(x: slideUIKitRect.minX + 20, y: slideUIKitRect.minY + 24, width: 440, height: 36),
                    withAttributes: titleAttrs
                )
                cg.restoreGState()

                let notesAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 13),
                    .foregroundColor: UIColor.black
                ]
                var y: CGFloat = 370
                for line in slide.notesLines {
                    (line as NSString).draw(
                        in: CGRect(x: 54, y: y, width: 504, height: 18),
                        withAttributes: notesAttrs
                    )
                    y += 18
                }

                // Standalone page number at bottom margin (UIKit y=760 -> PDF y≈16..32).
                let pageNumAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 11),
                    .foregroundColor: UIColor.darkGray
                ]
                ("\(index + 1)" as NSString).draw(
                    in: CGRect(x: 296, y: 760, width: 40, height: 16),
                    withAttributes: pageNumAttrs
                )
            }
        }
        try data.write(to: url, options: .atomic)
    }

    /// Standard 16:9 white-background slide with an upper centered box and lower text bullets.
    static func writeWidescreenSlideWithTopBoxAndBottomBullets(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let pageSize = CGSize(width: 1280, height: 720)
        let pageBounds = CGRect(origin: .zero, size: pageSize)
        let diagramRect = CGRect(x: 340, y: 60, width: 600, height: 300)

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        let data = renderer.pdfData { context in
            for idx in 1 ... 2 {
                context.beginPage()
                let cg = context.cgContext
                UIColor.white.setFill()
                cg.fill(pageBounds)

                UIColor.systemBlue.setFill()
                cg.fill(diagramRect)

                let bulletAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 24),
                    .foregroundColor: UIColor.black
                ]
                ("• Slide \(idx) bullet point below diagram" as NSString).draw(
                    in: CGRect(x: 120, y: 440, width: 1000, height: 40),
                    withAttributes: bulletAttrs
                )
            }
        }
        try data.write(to: url, options: .atomic)
    }

    static func averageCornerLuminance(of image: UIImage) -> Double {
        guard let cgImage = image.cgImage,
              let data = cgImage.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return 1.0
        }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = cgImage.bytesPerRow
        let bytesPerPixel = max(cgImage.bitsPerPixel / 8, 4)
        let samplePoints = [
            (4, 4),
            (max(width - 5, 0), 4),
            (4, max(height - 5, 0)),
            (max(width - 5, 0), max(height - 5, 0))
        ]
        var total = 0.0
        for (x, y) in samplePoints {
            let offset = y * bytesPerRow + x * bytesPerPixel
            let r = Double(ptr[offset]) / 255.0
            let g = Double(ptr[offset + 1]) / 255.0
            let b = Double(ptr[offset + 2]) / 255.0
            total += (0.299 * r + 0.587 * g + 0.114 * b)
        }
        return total / Double(samplePoints.count)
    }
}
