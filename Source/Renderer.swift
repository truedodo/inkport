import AppKit
import CoreGraphics
import CoreText
import PencilKit

struct TextSpan: Codable {
    let start: Int
    let length: Int
    var size: Double?
    var bold: Bool?
    var italic: Bool?
    var underline: Bool?
    var strike: Bool?
    var color: [Double]?
    var alignment: Int?
    var indent: Int?
    var fontName: String?
    var baseline: Double?
}
struct DrawingInput: Codable {
    let path: String
    let kind: String
    let width: Double
    let height: Double
    var text: String? = nil
    var spans: [TextSpan]? = nil
    var rows: [[String]]? = nil
}
struct ExportOptions: Codable {
    var paper: String = "continuous"
    var background: String = "#1C1C1E"
    var ink: String = "dark"
    var margin: Double = 32
    var header: Bool = true
}
struct RenderRequest: Codable {
    let snapshotRoot: String
    let title: String
    let drawings: [DrawingInput]
    let options: ExportOptions
}
struct BatchRequest: Codable {
    let title: String
    let notes: [RenderRequest]
    let direct: Bool
}
struct BatchReport: Codable {
    let pages: Int
    let notes: [ExportReport]
}
struct MergeRequest: Codable {
    let snapshotRoot: String
    let title: String
    let pdfs: [String]
    let options: ExportOptions
    var pages: Int? = nil
    var partPages: [Int]? = nil
}
struct MergeReport: Codable { let pages: Int }
struct ExportReport: Codable {
    let pages: Int
    let strokes: Int
    let vectorPaths: Int
    let warnings: [String]
    var images: Int = 0
    var textCharacters: Int = 0
}
struct ExportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct InkShape {
    var path: CGPath
    var mask: CGPath?
    let evenOdd: Bool
    let color: CGColor
    var bounds: CGRect
    var textLine: CTLine? = nil
    var ascent: CGFloat = 0
    var image: CGImage? = nil
    var pdf: CGPDFDocument? = nil
    var pdfPage: Int = 1
    var strokeCount: Int = 1
    var imageCount: Int = 0
    var textCharacters: Int = 0
    var breakBounds: [CGRect]? = nil
    var paintBounds: CGRect? = nil
    var contourRounding: CGFloat = 0
    var tableRow = false
}
struct InkDrawing {
    let shapes: [InkShape]
    let bounds: CGRect
}
struct InkPage {
    let top: CGFloat
    let bottom: CGFloat
    let size: CGSize
}

func stackDrawings(_ drawings: [InkDrawing]) throws -> InkDrawing {
    var shapes: [InkShape] = []
    var cursor: CGFloat = 0
    var bounds = CGRect.null
    shapes.reserveCapacity(drawings.reduce(0) { $0 + $1.shapes.count })
    for drawing in drawings {
        var offset = CGAffineTransform(translationX: 0, y: cursor - drawing.bounds.minY)
        bounds = bounds.union(drawing.bounds.applying(offset))
        for shape in drawing.shapes {
            if offset.isIdentity {
                shapes.append(shape)
                continue
            }
            var moved = shape
            if !shape.path.isEmpty {
                guard let path = shape.path.copy(using: &offset) else {
                    throw ExportFailure(message: "Could not position a drawing on its note page.")
                }
                moved.path = path
            }
            moved.mask = shape.mask?.copy(using: &offset)
            moved.bounds = shape.bounds.applying(offset)
            moved.breakBounds = shape.breakBounds?.map { $0.applying(offset) }
            moved.paintBounds = shape.paintBounds?.applying(offset)
            shapes.append(moved)
        }
        cursor += drawing.bounds.height + 24
    }
    return InkDrawing(shapes: shapes, bounds: bounds)
}

// Stream Quartz output to a private file. A failed write must never replace a
// complete PDF, even when Quartz reports errors only while closing the file.
final class PDFWriter {
    let context: CGContext
    private let temporary: URL
    private let destination: URL

    init(_ output: String, title: String, box: CGRect = CGRect(x: 0, y: 0, width: 612, height: 792)) throws {
        destination = URL(fileURLWithPath: output)
        temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        var mediaBox = box
        let metadata = [kCGPDFContextTitle: title, kCGPDFContextCreator: "InkPort"]
        guard let pdf = CGContext(temporary as CFURL, mediaBox: &mediaBox, metadata as CFDictionary) else {
            throw ExportFailure(message: "Could not create a temporary PDF.")
        }
        context = pdf
    }

    func finish(pages: Int) throws {
        context.closePDF()
        guard pages > 0, let check = CGPDFDocument(temporary as CFURL),
            check.numberOfPages == pages, check.page(at: pages) != nil
        else {
            throw ExportFailure(message: "The PDF could not be written completely. Check available disk space.")
        }
        if rename(temporary.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    deinit { try? FileManager.default.removeItem(at: temporary) }
}

// Keep only the current source document open, even for very large folders.
func mergePDFs(_ request: MergeRequest, output: String) throws -> MergeReport {
    let root = URL(fileURLWithPath: request.snapshotRoot).resolvingSymlinksInPath().path
    guard FileManager.default.fileExists(atPath: root + "/.ink-export-snapshot"), !request.pdfs.isEmpty else {
        throw ExportFailure(message: "The combined export requires a private snapshot and at least one note.")
    }
    func open(_ path: String) throws -> CGPDFDocument {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root + "/"), let document = CGPDFDocument(url as CFURL), document.numberOfPages > 0
        else {
            throw ExportFailure(message: "An intermediate note PDF is missing or invalid.")
        }
        if request.partPages == nil, request.options.paper == "continuous", document.numberOfPages != 1 {
            throw ExportFailure(message: "Continuous folder export requires exactly one page per note.")
        }
        return document
    }
    // Old manifests did not include a total and had per-note footers.
    let count = try request.pages ?? request.pdfs.reduce(0) { try $0 + open($1).numberOfPages }
    guard (1...5000).contains(count) else {
        throw ExportFailure(message: "A folder must contain 1 to 5,000 PDF pages.")
    }
    let background = try hexColor(request.options.background)
    let writer = try PDFWriter(output, title: request.title)
    let pdf = writer.context
    var index = 0
    if let counts = request.partPages, counts.count != request.pdfs.count {
        throw ExportFailure(message: "Unexpected number of folder parts.")
    }
    for (part, path) in request.pdfs.enumerated() {
        try autoreleasepool {
            let document = try open(path)
            if let counts = request.partPages, counts[part] != document.numberOfPages {
                throw ExportFailure(message: "Unexpected folder part page count.")
            }
            for i in 1...document.numberOfPages {
                guard index < count, let page = document.page(at: i) else {
                    throw ExportFailure(message: "Unexpected note PDF page count.")
                }
                var box = page.getBoxRect(.mediaBox)
                let boxData = NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
                pdf.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                pdf.saveGState()
                pdf.drawPDFPage(page)
                pdf.restoreGState()
                index += 1
                if request.options.header {
                    let margin = CGFloat(request.options.margin)
                    if request.pages == nil {
                        pdf.setFillColor(background)
                        pdf.fill(CGRect(x: margin - 2, y: margin - 8, width: 120, height: 14))
                    }
                    vectorCaption(
                        "\(index) / \(count)", at: CGPoint(x: margin, y: margin - 6), width: 120, size: 8, background: background, in: pdf)
                }
                pdf.endPDFPage()
            }
        }
    }
    guard index == count else { throw ExportFailure(message: "Unexpected combined PDF page count.") }
    try writer.finish(pages: count)
    return MergeReport(pages: count)
}

// Let Quartz share one font subset across a whole folder instead of
// embedding the same outlined glyphs in every page's content stream.
func vectorCaption(_ text: String, at origin: CGPoint, width: CGFloat, size: CGFloat,
                   background: CGColor, in context: CGContext) {
    let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
    let color = pageIsDark(background)
        ? CGColor(srgbRed: 0.60, green: 0.62, blue: 0.65, alpha: 1)
        : CGColor(srgbRed: 0.33, green: 0.35, blue: 0.38, alpha: 1)
    let attributes: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor(cgColor: color) ?? .gray
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
    let fitted = CTLineCreateTruncatedLine(line, Double(width), .end, token) ?? line
    context.saveGState()
    context.textMatrix = .identity
    context.textPosition = origin
    CTLineDraw(fitted, context)
    context.restoreGState()
}

func hexColor(_ value: String) throws -> CGColor {
    let text = value.hasPrefix("#") ? String(value.dropFirst()) : value
    guard text.count == 6, let n = UInt32(text, radix: 16) else {
        throw ExportFailure(message: "Background must be a six-digit hex color.")
    }
    return CGColor(
        srgbRed: CGFloat((n >> 16) & 255) / 255, green: CGFloat((n >> 8) & 255) / 255, blue: CGFloat(n & 255) / 255,
        alpha: 1)
}

// Remove samples along a contour only when every intervening point stays
// within tolerance of the replacement segment. Keep bends that reverse along
// the segment, since those can change how a filled outline overlaps itself.
func simplifiedContour(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
    guard points.count > 2, tolerance > 0 else { return points }
    let limit = tolerance * tolerance
    var retained = [points[0]]
    var ranges = [(0, points.count - 1)]
    while let (first, last) = ranges.popLast() {
        let origin = points[first]
        let dx = points[last].x - origin.x
        let dy = points[last].y - origin.y
        let lengthSquared = dx * dx + dy * dy
        var previousProjection: CGFloat = 0
        var largestError = limit
        var split: Int?
        for index in (first + 1)..<last {
            let x = points[index].x - origin.x
            let y = points[index].y - origin.y
            let projection = lengthSquared > 0 ? max(0, min(1, (x * dx + y * dy) / lengthSquared)) : 0
            if projection < previousProjection {
                split = index
                break
            }
            previousProjection = projection
            let ex = x - projection * dx
            let ey = y - projection * dy
            let error = ex * ex + ey * ey
            if error > largestError {
                largestError = error
                split = index
            }
        }
        if let split {
            ranges.append((split, last))
            ranges.append((first, split))
        } else {
            retained.append(points[last])
        }
    }
    return retained
}

// A variable-width swept nib, sampled along PencilKit's interpolated curve.
// The contour and round caps have the same winding and are filled ONCE, so
// translucent ink does not acquire dark seams where the primitives overlap.
func outline(_ points: [PKStrokePoint], tolerance: CGFloat) -> CGPath {
    let path = CGMutablePath()
    guard !points.isEmpty else { return path }
    func radius(_ p: PKStrokePoint, _ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        let rx = max(0.025, p.size.width / 2)
        let ry = max(0.025, p.size.height / 2)
        let angle = p.azimuth
        let c = cos(angle)
        let s = sin(angle)
        let u = nx * c + ny * s
        let v = -nx * s + ny * c
        let d = max(0.0001, sqrt(rx * rx * u * u + ry * ry * v * v))
        let x = rx * rx * u / d
        let y = ry * ry * v / d
        return CGPoint(x: x * c - y * s, y: x * s + y * c)
    }
    func footprint(_ p: PKStrokePoint) {
        // Four cubic arcs keep round nib caps smooth under deep PDF zoom.
        let rx = max(0.025, p.size.width / 2)
        let ry = max(0.025, p.size.height / 2)
        let k: CGFloat = 0.5522847498307936
        let c = cos(p.azimuth)
        let s = sin(p.azimuth)
        func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: p.location.x + x * c - y * s, y: p.location.y + x * s + y * c)
        }
        path.move(to: q(rx, 0))
        path.addCurve(to: q(0, ry), control1: q(rx, k * ry), control2: q(k * rx, ry))
        path.addCurve(to: q(-rx, 0), control1: q(-k * rx, ry), control2: q(-rx, k * ry))
        path.addCurve(to: q(0, -ry), control1: q(-rx, -k * ry), control2: q(-k * rx, -ry))
        path.addCurve(to: q(rx, 0), control1: q(k * rx, -ry), control2: q(rx, -k * ry))
        path.closeSubpath()
    }
    footprint(points[0])
    if points.count > 1 {
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(points.count)
        right.reserveCapacity(points.count)
        for i in points.indices {
            let a = points[max(0, i - 1)].location
            let b = points[min(points.count - 1, i + 1)].location
            var dx = b.x - a.x
            var dy = b.y - a.y
            var length = hypot(dx, dy)
            if length < 0.00001 {
                dx = 1
                dy = 0
                length = 1
            }
            let r = radius(points[i], -dy / length, dx / length)
            let p = points[i].location
            left.append(CGPoint(x: p.x + r.x, y: p.y + r.y))
            right.append(CGPoint(x: p.x - r.x, y: p.y - r.y))
            if i > 0 && i < points.count - 1 {
                let u = CGPoint(x: p.x - a.x, y: p.y - a.y)
                let v = CGPoint(x: b.x - p.x, y: b.y - p.y)
                if u.x * v.x + u.y * v.y < 0 { footprint(points[i]) }
            }
        }
        path.move(to: left[0])
        for p in simplifiedContour(right, tolerance: tolerance) { path.addLine(to: p) }
        for p in simplifiedContour(left, tolerance: tolerance).dropFirst().reversed() { path.addLine(to: p) }
        path.closeSubpath()
        footprint(points.last!)
    }
    return path
}

func prepare(_ drawing: PKDrawing, options: ExportOptions, warnings: inout Set<String>) throws -> InkDrawing {
    try prepareStrokes(drawing.strokes, options: options, warnings: &warnings)
}

func prepareStrokes(_ strokes: [PKStroke], options: ExportOptions, warnings: inout Set<String>) throws -> InkDrawing {
    let background = try hexColor(options.background)
    var shapes: [InkShape] = []
    shapes.reserveCapacity(strokes.count)
    var previous: (color: NSColor, opacity: CGFloat, ink: CGColor)?
    for stroke in strokes {
        guard stroke.path.count > 0 else { continue }
        if stroke.ink.inkType != .pen {
            warnings.insert(
                "Brush textures and blending are approximated with vector nib outlines; stroke geometry and width are retained."
            )
        }
        let ranges = stroke.mask == nil ? [CGFloat(0)...CGFloat(stroke.path.count - 1)] : stroke.maskedPathRanges
        let compound = CGMutablePath()
        var opacity: CGFloat = 0
        var count = 0
        var transform = stroke.transform
        // Bound the contour error after rotation, stretching and skew. Final
        // note scaling can only reduce the error further on the PDF page.
        let stretch =
            (hypot(transform.a + transform.d, transform.b - transform.c)
                + hypot(transform.a - transform.d, transform.b + transform.c)) / 2
        var contourRounding: CGFloat = 0
        for range in ranges {
            var samples = Array(stroke.path.interpolatedPoints(in: range, by: .distance(0.75)))
            let last = stroke.path.interpolatedPoint(at: range.upperBound)
            if samples.isEmpty || samples.last!.location != last.location { samples.append(last) }
            var smallestNib = CGFloat.infinity
            for p in samples {
                guard p.location.x.isFinite, p.location.y.isFinite, p.size.width.isFinite, p.size.height.isFinite,
                    p.opacity.isFinite, p.azimuth.isFinite, p.size.width >= 0, p.size.height >= 0, p.size.width < 10000,
                    p.size.height < 10000
                else {
                    throw ExportFailure(message: "A stroke has invalid coordinates or nib dimensions.")
                }
                smallestNib = min(smallestNib, max(0.05, min(p.size.width, p.size.height)))
                opacity += p.opacity
                count += 1
            }
            let tolerance = min(0.06 / max(1, stretch), 0.025 * smallestNib)
            // Reserve part of the error budget for rounding on the PDF page.
            // Only unmasked strokes have a single range and a uniform budget.
            if stroke.mask == nil && tolerance * stretch >= 0.013 {
                contourRounding = 0.28 * tolerance * stretch
            }
            let contourTolerance = contourRounding > 0 ? tolerance - contourRounding / stretch : tolerance
            compound.addPath(outline(samples, tolerance: contourTolerance))
        }
        guard count > 0 else { continue }
        guard let transformed = compound.copy(using: &transform) else {
            throw ExportFailure(message: "Could not transform an ink stroke.")
        }
        let mask = stroke.mask?.cgPath.copy(using: &transform)
        // renderBounds includes the mask and is useful for pagination.
        let bounds = stroke.renderBounds
        guard !bounds.isNull, !bounds.isInfinite, bounds.width.isFinite, bounds.height.isFinite else {
            throw ExportFailure(message: "A stroke has invalid rendering bounds.")
        }
        let color = stroke.ink.color
        let alpha = opacity / CGFloat(count)
        let ink: CGColor
        if let cached = previous, cached.opacity == alpha, cached.color == color {
            ink = cached.ink
        } else {
            ink = resolvedInk(color, mode: options.ink, opacity: alpha, background: background)
            previous = (color, alpha, ink)
        }
        shapes.append(
            InkShape(
                path: transformed, mask: mask, evenOdd: stroke.mask?.windingRule == .evenOdd,
                color: ink, bounds: bounds, contourRounding: contourRounding))
    }
    let bounds = shapes.reduce(CGRect.null) { $0.union($1.bounds) }
    guard !shapes.isEmpty, !bounds.isNull else {
        throw ExportFailure(message: "This drawing has no visible ink strokes.")
    }
    return InkDrawing(shapes: shapes, bounds: bounds)
}

// Merge overlapping marks once. Each page can then binary-search its
// last 18% for a blank horizontal gap, even on very long handwritten notes.
struct PageBreaks {
    private var occupied: [ClosedRange<CGFloat>] = []
    var bottom: CGFloat? { occupied.last?.upperBound }

    let rows: [CGRect]

    init(_ drawing: InkDrawing) {
        rows = drawing.shapes.filter { $0.tableRow }.map { $0.bounds }
        let marks = drawing.shapes.flatMap { $0.breakBounds ?? [$0.bounds] }.sorted { $0.minY < $1.minY }
        for mark in marks {
            if let last = occupied.last, mark.minY <= last.upperBound {
                occupied[occupied.count - 1] = last.lowerBound...max(last.upperBound, mark.maxY)
            } else {
                occupied.append(mark.minY...mark.maxY)
            }
        }
    }

    func cut(_ wanted: CGFloat, lower: CGFloat) -> CGFloat {
        if let row = rows.first(where: { $0.minY < wanted && wanted <= $0.maxY }) {
            if row.maxY == wanted { return wanted }
            if row.minY > lower { return row.minY }
        }
        let start = max(lower, wanted - (wanted - lower) * 0.18)
        var low = 0
        var high = occupied.count
        while low < high {
            let mid = (low + high) / 2
            if occupied[mid].lowerBound < wanted { low = mid + 1 } else { high = mid }
        }
        var end = wanted
        for mark in occupied[..<low].reversed() {
            if mark.upperBound <= start { break }
            if end > mark.upperBound + 3 { return (end + mark.upperBound) / 2 }
            end = mark.lowerBound
            if end <= start { return wanted }
        }
        return end > start + 3 ? (end + start) / 2 : wanted
    }
}

func renderPDF(_ request: RenderRequest, output: String) throws -> ExportReport {
    let writer = try PDFWriter(output, title: request.title)
    let report = try drawNote(request, in: writer.context)
    try writer.finish(pages: report.pages)
    return report
}

// Only one note's decoded shapes live at a time. Continuous exports know
// the final page count upfront. Paginated exports add footers during merge.
func renderBatch(_ batch: BatchRequest, output: String) throws -> BatchReport {
    guard !batch.notes.isEmpty, batch.notes.count <= 5000,
          !batch.direct || batch.notes.allSatisfy({ !$0.options.header || $0.options.paper == "continuous" }) else {
        throw ExportFailure(message: "Invalid folder batch size.")
    }
    let writer = try PDFWriter(output, title: batch.title)
    var reports = [ExportReport]()
    var pages = 0
    for request in batch.notes {
        do {
            let report = try autoreleasepool {
                try drawNote(request, in: writer.context, pageOffset: pages,
                             folderTotal: batch.direct ? batch.notes.count : 0)
            }
            guard request.options.paper != "continuous" || report.pages == 1 else {
                throw ExportFailure(message: "Continuous export requires exactly one page per note.")
            }
            pages += report.pages
            guard pages <= 5000 else { throw ExportFailure(message: "This folder exceeds 5,000 pages.") }
            reports.append(report)
        } catch {
            throw ExportFailure(message: "Could not export note ‘\(request.title)’: \(error.localizedDescription)")
        }
    }
    try writer.finish(pages: pages)
    return BatchReport(pages: pages, notes: reports)
}

private func drawNote(_ request: RenderRequest, in pdf: CGContext, pageOffset: Int = 0,
                      folderTotal: Int? = nil) throws -> ExportReport {
    let options = request.options
    guard ["continuous", "a4", "letter"].contains(options.paper), ["dark", "original"].contains(options.ink),
        options.margin.isFinite, options.margin >= 12, options.margin <= 100
    else {
        throw ExportFailure(message: "Invalid export options.")
    }
    let background = try hexColor(options.background)
    var warnings = Set<String>()
    var drawings: [InkDrawing] = []
    for input in request.drawings {
        if input.kind == "table" {
            drawings.append(try prepareTable(input, options: options))
            continue
        }
        if input.kind == "text" {
            drawings.append(try prepareText(input, options: options))
            continue
        }
        if input.kind == "image" {
            drawings.append(try prepareImage(input))
            continue
        }
        if input.kind == "pdf" {
            drawings.append(contentsOf: try preparePDF(input))
            continue
        }
        let source: [PKDrawing]
        if input.kind == "paper" {
            if #available(macOS 27.0, *),
                let mixed = try preparePaper(input, root: request.snapshotRoot, options: options, warnings: &warnings)
            {
                drawings.append(mixed)
                continue
            }
            let assets = URL(fileURLWithPath: input.path).appendingPathComponent("Assets.bundle").path
            if FileManager.default.fileExists(atPath: assets) {
                throw ExportFailure(
                    message:
                        "This Paper canvas contains images or other objects and needs the included macOS 27 Paper reader."
                )
            }
            var error: NSError?
            guard let refs = InkReadPaper(input.path, request.snapshotRoot, &error) as? [PKDrawingReference],
                !refs.isEmpty
            else {
                throw error ?? ExportFailure(message: "The native Paper reader returned no drawings.") as NSError
            }
            source = refs.map { PKDrawing._unconditionallyBridgeFromObjectiveC($0) }
        } else {
            source = [try PKDrawing(data: Data(contentsOf: URL(fileURLWithPath: input.path)))]
        }
        for d in source { drawings.append(try prepare(d, options: options, warnings: &warnings)) }
    }
    guard !drawings.isEmpty else { throw ExportFailure(message: "The note has no renderable content.") }
    // Lay out the whole note before pagination. Starting a new page for each
    // body block strands a typed title above its handwritten attachment.
    let drawing = try stackDrawings(drawings)
    drawings.removeAll()
    let width: CGFloat = options.paper == "letter" ? 612 : 595.276
    let margin = CGFloat(options.margin)
    let topMargin = margin + (options.header ? 18 : 0)
    let bottomMargin = margin + 14
    let global = drawing.bounds
    guard !global.isNull, !global.isInfinite, global.width.isFinite, global.height.isFinite, global.height > 0 else {
        throw ExportFailure(message: "The note has invalid layout bounds.")
    }
    let sourceLeft = global.minX - 8
    let sourceWidth = global.width + 16
    // One scale for the whole note; never enlarge a short fragment into a page.
    var scale = min(1, (width - 2 * margin) / max(1, sourceWidth))
    if options.paper == "continuous" {
        let heightScale = (14400 - topMargin - bottomMargin) / max(1, global.height + 16)
        if heightScale < scale {
            scale = heightScale
            warnings.insert("This very long note was scaled down uniformly to keep it on one continuous PDF page.")
        }
    }
    var pages: [InkPage] = []
    var top = global.minY - 8
    let bottom = global.maxY + 8
    if options.paper == "continuous" {
        pages.append(
            InkPage(
                top: top, bottom: bottom,
                size: CGSize(
                    width: width, height: min(14400, max(240, (bottom - top) * scale + topMargin + bottomMargin)))))
    } else {
        let height: CGFloat = options.paper == "letter" ? 792 : 841.89
        let capacity = (height - topMargin - bottomMargin) / scale
        let breaks = PageBreaks(drawing)
        let contentBottom = breaks.bottom ?? global.maxY
        while top < bottom - 0.001 {
            let wanted = min(bottom, top + capacity)
            // A canvas has a small padding border. Once all its marks fit,
            // do not give that empty border a page of its own.
            let cut = wanted >= contentBottom ? wanted : breaks.cut(wanted, lower: top)
            pages.append(InkPage(top: top, bottom: cut, size: CGSize(width: width, height: height)))
            top = cut >= contentBottom ? bottom : cut
            if pages.count > 5000 { throw ExportFailure(message: "This note would exceed 5,000 pages.") }
        }
    }
    // Keep drawing order within each page. A stroke crossing a cut belongs
    // to both pages and is clipped precisely by the page's content rectangle.
    var visible = [[Int]](repeating: [], count: pages.count)
    for (i, shape) in drawing.shapes.enumerated() {
        let bounds = shape.paintBounds ?? shape.bounds
        var low = 0
        var high = pages.count
        while low < high {
            let mid = (low + high) / 2
            if pages[mid].bottom < bounds.minY { low = mid + 1 } else { high = mid }
        }
        while low < pages.count && pages[low].top <= bounds.maxY {
            visible[low].append(i)
            low += 1
        }
    }
    for (index, page) in pages.enumerated() {
        var box = CGRect(origin: .zero, size: page.size)
        let boxData = NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
        pdf.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        pdf.setFillColor(background)
        pdf.fill(box)
        if options.header {
            if index == 0 {
                vectorCaption(
                    request.title, at: CGPoint(x: margin, y: page.size.height - margin - 6), width: width - 2 * margin,
                    size: 9, background: background, in: pdf)
            }
            let total = folderTotal ?? pages.count
            if total > 0 {
                vectorCaption(
                    "\(pageOffset + index + 1) / \(total)", at: CGPoint(x: margin, y: margin - 6), width: width - 2 * margin,
                    size: 8, background: background, in: pdf)
            }
        }
        pdf.saveGState()
        let contentHeight = (page.bottom - page.top) * scale
        pdf.clip(
            to: CGRect(
                x: margin, y: page.size.height - topMargin - contentHeight, width: width - 2 * margin,
                height: contentHeight))
        pdf.translateBy(x: margin - sourceLeft * scale, y: page.size.height - topMargin + page.top * scale)
        pdf.scaleBy(x: scale, y: -scale)
        for i in visible[index] { paint(drawing.shapes[i], in: pdf) }
        pdf.restoreGState()
        pdf.endPDFPage()
    }
    let shapes = drawing.shapes
    let strokes = shapes.reduce(0) { $0 + $1.strokeCount }
    return ExportReport(
        pages: pages.count, strokes: strokes, vectorPaths: strokes, warnings: warnings.sorted(),
        images: shapes.reduce(0) { $0 + $1.imageCount }, textCharacters: shapes.reduce(0) { $0 + $1.textCharacters })
}

// Quartz writes fewer digits when vertices land on a coarser grid
// in PDF coordinates. A canvas-space grid would be lost during page scaling.
func addInkPath(_ shape: InkShape, in context: CGContext) {
    guard shape.contourRounding > 0 else {
        context.addPath(shape.path)
        return
    }
    let transform = context.ctm
    // Both renderers use a uniform scale with a flipped vertical axis.
    // Nearest-grid rounding moves a point by at most half a cell diagonal.
    let budget = abs(transform.a) * shape.contourRounding
    guard budget >= 0.00354 else {
        context.addPath(shape.path)
        return
    }
    let grid: CGFloat = budget >= 0.0071 ? 100 : 200
    let inverse = transform.inverted()
    // Keep each contour’s first and last line vertices exact alongside
    // the cubic cap arcs. A pending line lets us detect the closing edge.
    var previousLine: CGPoint?
    var firstLine = true
    shape.path.applyWithBlock { element in
        let points = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint:
            context.move(to: points[0])
            firstLine = true
        case .addLineToPoint:
            if firstLine {
                context.addLine(to: points[0])
                firstLine = false
                return
            }
            if let previousLine {
                let p = previousLine.applying(transform)
                let q = CGPoint(x: (p.x * grid).rounded() / grid, y: (p.y * grid).rounded() / grid)
                context.addLine(to: q.applying(inverse))
            }
            previousLine = points[0]
        case .addCurveToPoint:
            context.addCurve(to: points[2], control1: points[0], control2: points[1])
        case .addQuadCurveToPoint:
            context.addQuadCurve(to: points[1], control: points[0])
        case .closeSubpath:
            if let p = previousLine {
                context.addLine(to: p)
                previousLine = nil
            }
            context.closePath()
        @unknown default: break
        }
    }
}

func paint(_ shape: InkShape, in context: CGContext) {
    context.saveGState()
    if let mask = shape.mask {
        context.addPath(mask)
        context.clip(using: shape.evenOdd ? .evenOdd : .winding)
    }
    if let line = shape.textLine {
        context.translateBy(x: shape.bounds.minX, y: shape.bounds.minY + shape.ascent)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
    } else if let image = shape.image {
        context.translateBy(x: shape.bounds.minX, y: shape.bounds.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: shape.bounds.size))
    } else if let document = shape.pdf, let page = document.page(at: shape.pdfPage) {
        context.translateBy(x: shape.bounds.minX, y: shape.bounds.maxY)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(
            page.getDrawingTransform(
                .mediaBox, rect: CGRect(origin: .zero, size: shape.bounds.size), rotate: 0, preserveAspectRatio: false))
        context.drawPDFPage(page)
    } else {
        context.setFillColor(shape.color)
        addInkPath(shape, in: context)
        context.fillPath()
    }
    context.restoreGState()
}

// Drain diagnostics while reading JSON. If stderr fills first, waiting for
// stdout to close before reading stderr would deadlock both processes.
func runWorker(_ process: Process, timeout: TimeInterval? = nil) throws -> (Data, Data) {
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
    if let timeout {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
    }
    defer { deadline.cancel() }
    let diagnostics = DispatchQueue(label: "local.inkport.diagnostics")
    // The queue serializes all accesses to this buffer.
    final class Diagnostics: @unchecked Sendable { var data = Data() }
    let buffer = Diagnostics()
    diagnostics.async {
        buffer.data = stderr.fileHandleForReading.readDataToEndOfFile()
    }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (data, diagnostics.sync { buffer.data })
}
