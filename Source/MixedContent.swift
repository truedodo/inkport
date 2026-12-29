import AppKit
import CoreText
import ImageIO

func prepareText(_ input: DrawingInput, options: ExportOptions, width: CGFloat = 768) throws -> InkDrawing {
    let text = input.text ?? ""
    guard !text.isEmpty else { throw ExportFailure(message: "A typed text block is empty.") }
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 3
    paragraph.paragraphSpacing = 7
    let background = try hexColor(options.background)
    let base = NSColor(cgColor: resolvedInk(.black, mode: options.ink, opacity: 1, background: background)) ?? .white
    let attributed = NSMutableAttributedString(
        string: text,
        attributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: base, .paragraphStyle: paragraph])
    for span in input.spans ?? [] {
        let range = NSRange(location: span.start, length: span.length)
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= attributed.length else {
            throw ExportFailure(message: "A typed text style range is invalid.")
        }
        let size = CGFloat(min(96, max(6, span.size ?? 17)))
        var font = span.fontName.flatMap { NSFont(name: $0, size: size) } ?? NSFont.systemFont(ofSize: size)
        if span.bold == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if span.italic == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        attributed.addAttribute(.font, value: font, range: range)
        if let c = span.color, c.count >= 3 {
            let color = NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c.count > 3 ? c[3] : 1)
            attributed.addAttribute(
                .foregroundColor,
                value: NSColor(cgColor: resolvedInk(color, mode: options.ink, opacity: 1, background: background))
                    ?? base, range: range)
        }
        if span.underline == true {
            attributed.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        if span.strike == true {
            attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        if let baseline = span.baseline { attributed.addAttribute(.baselineOffset, value: baseline, range: range) }
        let style = paragraph.mutableCopy() as! NSMutableParagraphStyle
        switch span.alignment ?? 0 {
        case 1: style.alignment = .center
        case 2: style.alignment = .right
        case 3: style.alignment = .justified
        default: break
        }
        style.headIndent = CGFloat(max(0, span.indent ?? 0)) * 20
        style.firstLineHeadIndent = style.headIndent
        attributed.addAttribute(.paragraphStyle, value: style, range: range)
    }
    let setter = CTFramesetterCreateWithAttributedString(attributed)
    let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
        setter, CFRange(location: 0, length: 0), nil, CGSize(width: width, height: 1_000_000), nil)
    let height = max(24, ceil(suggested.height) + 8)
    let box = CGRect(x: 0, y: 0, width: width, height: height)
    let path = CGPath(rect: box, transform: nil)
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
    guard CTFrameGetVisibleStringRange(frame).length == attributed.length else {
        throw ExportFailure(message: "The typed text exceeds the supported page layout size.")
    }
    let lines = CTFrameGetLines(frame) as! [CTLine]
    var origins = [CGPoint](repeating: .zero, count: lines.count)
    CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
    // Draw CoreText lines directly into the final PDF. Replaying a full
    // text-block PDF under each page clip duplicated hidden text and fonts.
    let emptyPath = CGMutablePath()
    let characters = text.count
    let shapes = lines.enumerated().map { index, line -> InkShape in
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let length = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let rect = CGRect(
            x: origins[index].x, y: height - origins[index].y - ascent, width: length,
            height: ascent + descent + leading)
        return InkShape(
            path: emptyPath, mask: nil, evenOdd: false, color: base.cgColor, bounds: rect,
            textLine: line, ascent: ascent, strokeCount: 0, textCharacters: index == 0 ? characters : 0)
    }
    return InkDrawing(shapes: shapes, bounds: box)
}

func prepareTable(_ input: DrawingInput, options: ExportOptions) throws -> InkDrawing {
    let rows = input.rows ?? []
    guard let columns = rows.map({ $0.count }).max(), columns > 0 else {
        throw ExportFailure(message: "The table has no cells.")
    }
    let columnWidth = max(80, 768 / CGFloat(columns))
    let width = columnWidth * CGFloat(columns)
    let background = try hexColor(options.background)
    let ink = resolvedInk(.black, mode: options.ink, opacity: 1, background: background)
    let gridColor = ink.copy(alpha: 0.4) ?? ink
    var shapes: [InkShape] = []
    var y: CGFloat = 0
    for row in rows {
        var height: CGFloat = 40
        for (column, text) in row.enumerated() where !text.isEmpty {
            let cell = DrawingInput(path: "", kind: "text", width: 0, height: 0, text: text)
            let content = try prepareText(cell, options: options, width: columnWidth - 16)
            height = max(height, content.bounds.height + 12)
            for var line in content.shapes {
                line.bounds = line.bounds.offsetBy(dx: CGFloat(column) * columnWidth + 8, dy: y + 6)
                shapes.append(line)
            }
        }
        let grid = CGMutablePath()
        for column in 0...columns {
            let x = min(width - 1, CGFloat(column) * columnWidth)
            grid.addRect(CGRect(x: x, y: y, width: 1, height: height))
        }
        // Keep both edges inside the row so a page cut preserves its border.
        for edge in [y, y + height - 1] {
            grid.addRect(CGRect(x: 0, y: edge, width: width, height: 1))
        }
        shapes.append(InkShape(
            path: grid, mask: nil, evenOdd: false, color: gridColor,
            bounds: CGRect(x: 0, y: y, width: width, height: height),
            strokeCount: 0, tableRow: true))
        y += height
    }
    return InkDrawing(shapes: shapes, bounds: CGRect(x: 0, y: 0, width: width, height: y))
}

func prepareImage(_ input: DrawingInput) throws -> InkDrawing {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: input.path) as CFURL, nil) else {
        throw ExportFailure(message: "Could not read an inserted image.")
    }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let pixelsWide = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
    let pixelsHigh = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
    let maximum = max(pixelsWide, pixelsHigh)
    let failure = ExportFailure(message: "An inserted image has invalid dimensions or could not be decoded.")
    guard pixelsWide > 0, pixelsHigh > 0, maximum <= 40000, pixelsWide * pixelsHigh <= 100_000_000 else {
        throw failure
    }
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    let image: CGImage
    if orientation == 1, CGImageSourceGetType(source) as String? == "public.jpeg",
        let jpeg = CGImageSourceCreateImageAtIndex(source, 0, nil)
    {
        // Keep ImageIO's original JPEG and color profile so Quartz can embed
        // the compressed stream directly in the PDF.
        image = jpeg
    } else {
        guard
            let transformed = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximum,
                ] as CFDictionary)
        else { throw failure }
        image = transformed
    }
    let width = min(768, CGFloat(image.width))
    let height = width * CGFloat(image.height) / CGFloat(image.width)
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    return InkDrawing(
        shapes: [
            InkShape(
                path: CGMutablePath(), mask: nil, evenOdd: false, color: CGColor(gray: 1, alpha: 1), bounds: bounds,
                image: image, strokeCount: 0, imageCount: 1)
        ], bounds: bounds)
}

func preparePDF(_ input: DrawingInput) throws -> [InkDrawing] {
    guard let document = CGPDFDocument(URL(fileURLWithPath: input.path) as CFURL), document.numberOfPages > 0,
        document.isUnlocked
    else { throw ExportFailure(message: "An embedded PDF is locked or could not be read.") }
    return try (1...document.numberOfPages).map { index in
        guard let page = document.page(at: index) else {
            throw ExportFailure(message: "An embedded PDF page is missing.")
        }
        let original = page.getBoxRect(.mediaBox)
        guard !original.isEmpty, original.width.isFinite, original.height.isFinite else {
            throw ExportFailure(message: "An embedded PDF page has invalid dimensions.")
        }
        let rotated = page.rotationAngle % 180 != 0
        let size = rotated ? CGSize(width: original.height, height: original.width) : original.size
        let width = min(768, size.width)
        let bounds = CGRect(x: 0, y: 0, width: width, height: width * size.height / size.width)
        return InkDrawing(
            shapes: [
                InkShape(
                    path: CGMutablePath(), mask: nil, evenOdd: false, color: CGColor(gray: 1, alpha: 1), bounds: bounds,
                    pdf: document, pdfPage: index, strokeCount: 0)
            ], bounds: bounds)
    }
}

struct CanvasRect: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}
struct CanvasFragment: Codable {
    var strokes = 0
    var images = 0
    var textCharacters = 0
    var breaks: [CanvasRect] = []
    var coverage: CanvasRect? = nil
}
struct CanvasReport: Codable {
    let bounds: CanvasRect
    let fragments: [CanvasFragment]
    let warnings: [String]
}

@available(macOS 27.0, *)
func preparePaper(_ input: DrawingInput, root: String, options: ExportOptions, warnings: inout Set<String>) throws
    -> InkDrawing?
{
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(
        "InkPaperReader")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
    let stem = UUID().uuidString
    let output = URL(fileURLWithPath: root).appendingPathComponent(stem + ".pdf")
    let settings = URL(fileURLWithPath: root).appendingPathComponent(stem + ".json")
    try JSONEncoder().encode(options).write(to: settings)
    let process = Process()
    process.executableURL = executable
    var environment = ProcessInfo.processInfo.environment
    environment["TMPDIR"] = root + "/"
    process.environment = environment
    process.arguments = ["--render-bundle", input.path, root, settings.path, output.path]
    let (data, error) = try runWorker(process, timeout: 90)
    if process.terminationReason == .uncaughtSignal {
        throw ExportFailure(
            message: "The full Paper reader timed out or stopped unexpectedly. No incomplete PDF was saved.")
    }
    guard process.terminationStatus == 0 else {
        throw ExportFailure(message: String(data: error, encoding: .utf8) ?? "The full Paper canvas reader failed.")
    }
    let report = try JSONDecoder().decode(CanvasReport.self, from: data)
    warnings.formUnion(report.warnings)
    let b = report.bounds.cg
    guard let document = CGPDFDocument(output as CFURL), document.numberOfPages > 0,
        document.numberOfPages == report.fragments.count
    else {
        throw ExportFailure(message: "The Paper canvas PDF did not match its fragment report.")
    }
    let canvasBounds = CGRect(x: b.minX, y: 0, width: b.width, height: b.height)
    let shapes = report.fragments.enumerated().map { index, part in
        let breaks = part.breaks.map { $0.cg.offsetBy(dx: 0, dy: -b.minY) }
        // Every fragment keeps the same coordinate system as the full canvas.
        // Its marks determine which output pages actually need its PDF stream.
        return InkShape(
            path: CGMutablePath(), mask: nil, evenOdd: false, color: CGColor(gray: 1, alpha: 1),
            bounds: canvasBounds, pdf: document, pdfPage: index + 1, strokeCount: part.strokes,
            imageCount: part.images, textCharacters: part.textCharacters, breakBounds: breaks,
            paintBounds: part.coverage?.cg.offsetBy(dx: 0, dy: -b.minY))
    }
    return InkDrawing(shapes: shapes, bounds: canvasBounds)
}
