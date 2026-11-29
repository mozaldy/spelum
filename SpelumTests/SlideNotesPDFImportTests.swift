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
    static let sampleKeynoteSlides: [SyntheticNotesSlide] = [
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

    @Test("Keynote Slides-with-Notes PDF extracts script, normalizes ligatures, and crops slides cleanly")
    func keynoteSlidesWithNotesExtractionAndCropping() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "KeynoteNotesExtract")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("TIKOOMDEMO.pdf")
        try SlideNotesPDFTestHelpers.writeSyntheticKeynoteNotesPDF(
            to: pdfURL,
            slides: Self.sampleKeynoteSlides
        )

        let staged = try SlideDeckStorage.inspectAndStagePDF(from: pdfURL)
        defer { SlideDeckStorage.removeStagedFile(at: staged.stagedURL) }

        #expect(staged.isSlidesWithNotes)
        #expect(staged.pageCount == 2)
        #expect(staged.extractedNotesSlideCount == 2)
        #expect(staged.suggestedTitle == "TIKOOMDEMO")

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
        #expect(!extractedScript.contains("Demand exceeds capacity"))
        #expect(!extractedScript.contains("Tikoom Overview"))

        let rendered = try #require(
            SlideDeckRenderer.shared.renderPageSync(
                url: staged.stagedURL,
                pageIndex: 0,
                maxPixelDimension: 400
            )
        )
        #expect(rendered.size.width > rendered.size.height)
        #expect(SlideNotesPDFTestHelpers.averageCornerLuminance(of: rendered) < 0.25)
    }

    @Test("PresentationStore imports Slides-with-Notes PDF atomically with cropped 16:9 deck")
    func keynoteSlidesWithNotesStorePersistence() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "KeynoteNotesPersist")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("TIKOOMDEMO.pdf")
        try SlideNotesPDFTestHelpers.writeSyntheticKeynoteNotesPDF(
            to: pdfURL,
            slides: Self.sampleKeynoteSlides
        )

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
        try SlideNotesPDFTestHelpers.writeSyntheticPortraitNotesPDF(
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
                    notesLines: ["Thank you for listening. //"]
                )
            ]
        )

        let extracted = try #require(SlideNotesPDFParser.extract(from: pdfURL))
        #expect(extracted.pages.count == 2)
        #expect(extracted.pagesWithNotesCount == 2)

        let parsed = AnnotatedScriptParser.parseDocument(extracted.generatedScript)
        #expect(parsed.explicitSlides.count == 2)
        #expect(parsed.explicitSlides[0].stageDirections == ["[LOOK DIRECTLY AT THE AUDIENCE — PAUSE FOR ONE BEAT]"])
        #expect(parsed.explicitSlides[0].spokenLines == ["Welcome everyone. Let's dive right in."])
        #expect(parsed.explicitSlides[1].spokenLines == ["Thank you for listening."])
    }

    @Test("Slides-with-Notes PDF with an empty-notes slide still preserves 1-to-1 slide pairing")
    func partialNotesPreservesSlideOrderAndPairing() throws {
        let workspace = try PracticeTestWorkspace.create(prefix: "PartialNotesPDF")
        defer { workspace.cleanup() }

        let pdfURL = workspace.storageRoot.appendingPathComponent("PartialNotes.pdf")
        try SlideNotesPDFTestHelpers.writeSyntheticKeynoteNotesPDF(
            to: pdfURL,
            slides: [
                SyntheticNotesSlide(slideTitle: "Slide One", slideFillColor: .black, notesLines: ["Opening hook. //"]),
                SyntheticNotesSlide(slideTitle: "Visual Interlude", slideFillColor: .darkGray, notesLines: []),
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

        let widescreenWhiteURL = workspace.storageRoot.appendingPathComponent("WhiteSlide.pdf")
        try SlideNotesPDFTestHelpers.writeWidescreenSlideWithTopBoxAndBottomBullets(to: widescreenWhiteURL)
        #expect(SlideNotesPDFParser.extract(from: widescreenWhiteURL) == nil)
    }
}
