import CoreGraphics
import Foundation
import PDFKit
import UIKit

struct SyntheticNotesSlide {
    let slideTitle: String
    let slideFillColor: UIColor
    let notesLines: [String]
}

enum SlideNotesPDFTestHelpers {
    /// Mirrors Keynote's 1024x768 "Slides with Notes" PDF geometry:
    /// upper 504x284 slide clip at PDF y=[428..712], lower 1006x357 notes clip at PDF y=[9..366].
    static func writeSyntheticKeynoteNotesPDF(
        to url: URL,
        slides: [SyntheticNotesSlide]
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let pageBounds = CGRect(origin: .zero, size: CGSize(width: 1024, height: 768))
        let slideUIKitRect = CGRect(x: 260, y: 56, width: 504, height: 284)
        let notesUIKitRect = CGRect(x: 9, y: 402, width: 1006, height: 357)

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        let data = renderer.pdfData { context in
            for slide in slides {
                context.beginPage()
                let cg = context.cgContext
                UIColor.white.setFill()
                cg.fill(pageBounds)

                cg.saveGState()
                UIColor.black.setStroke()
                cg.setLineWidth(0.25)
                cg.stroke(slideUIKitRect.insetBy(dx: -0.125, dy: -0.125))
                cg.restoreGState()

                drawSlideBox(slide, in: slideUIKitRect, context: cg, fontSize: 24)
                drawNotesLines(
                    slide.notesLines,
                    textRect: CGRect(x: 29, y: notesUIKitRect.minY + 4, width: 960, height: 18),
                    clipRect: notesUIKitRect,
                    context: cg
                )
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
        let pageBounds = CGRect(origin: .zero, size: CGSize(width: 612, height: 792))
        let slideUIKitRect = CGRect(x: 66, y: 54, width: 480, height: 270)

        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        let data = renderer.pdfData { context in
            for (index, slide) in slides.enumerated() {
                context.beginPage()
                let cg = context.cgContext
                UIColor.white.setFill()
                cg.fill(pageBounds)

                drawSlideBox(slide, in: slideUIKitRect, context: cg, fontSize: 22)
                drawNotesLines(
                    slide.notesLines,
                    textRect: CGRect(x: 54, y: 370, width: 504, height: 18),
                    clipRect: nil,
                    context: cg
                )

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
        let pageBounds = CGRect(origin: .zero, size: CGSize(width: 1280, height: 720))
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
            let red = Double(ptr[offset]) / 255.0
            let green = Double(ptr[offset + 1]) / 255.0
            let blue = Double(ptr[offset + 2]) / 255.0
            total += (0.299 * red + 0.587 * green + 0.114 * blue)
        }
        return total / Double(samplePoints.count)
    }

    private static func drawSlideBox(
        _ slide: SyntheticNotesSlide,
        in rect: CGRect,
        context: CGContext,
        fontSize: CGFloat
    ) {
        context.saveGState()
        context.clip(to: rect)
        slide.slideFillColor.setFill()
        context.fill(rect)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: fontSize),
            .foregroundColor: UIColor.white
        ]
        (slide.slideTitle as NSString).draw(
            in: CGRect(x: rect.minX + 24, y: rect.minY + 28, width: rect.width - 48, height: 40),
            withAttributes: titleAttrs
        )
        context.restoreGState()
    }

    private static func drawNotesLines(
        _ lines: [String],
        textRect: CGRect,
        clipRect: CGRect?,
        context: CGContext
    ) {
        context.saveGState()
        if let clipRect {
            context.clip(to: clipRect)
        }
        let notesAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13),
            .foregroundColor: UIColor.black
        ]
        var cursorY = textRect.minY
        for line in lines {
            (line as NSString).draw(
                in: CGRect(x: textRect.minX, y: cursorY, width: textRect.width, height: textRect.height),
                withAttributes: notesAttrs
            )
            cursorY += textRect.height
        }
        context.restoreGState()
    }
}
