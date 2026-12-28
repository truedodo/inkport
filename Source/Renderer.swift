import AppKit
import PencilKit
import CoreGraphics
import CoreText

struct TextSpan:Codable {
    let start:Int;let length:Int
    var size:Double?;var bold:Bool?;var italic:Bool?;var underline:Bool?;var strike:Bool?
    var color:[Double]?;var alignment:Int?;var indent:Int?
    var fontName:String?;var baseline:Double?
}
struct DrawingInput: Codable {
    let path: String; let kind: String; let width: Double; let height: Double
    var text:String?=nil;var spans:[TextSpan]?=nil
}
struct ExportOptions: Codable { var paper: String = "continuous"; var background: String = "#1C1C1E"; var ink: String = "dark"; var margin: Double = 32; var header: Bool = true }
struct RenderRequest: Codable { let snapshotRoot: String; let title: String; let drawings: [DrawingInput]; let options: ExportOptions }
struct MergeRequest: Codable { let snapshotRoot:String; let title:String; let pdfs:[String]; let options:ExportOptions }
struct MergeReport: Codable { let pages:Int }
struct ExportReport: Codable {
    let pages:Int;let strokes:Int;let vectorPaths:Int;let warnings:[String]
    var images:Int=0;var textCharacters:Int=0
}
struct ExportFailure: LocalizedError { let message: String; var errorDescription: String? { message } }
struct InkShape {
    var path:CGPath;var mask:CGPath?;let evenOdd:Bool;let color:CGColor;var bounds:CGRect
    var image:CGImage?=nil;var pdf:CGPDFDocument?=nil;var pdfPage:Int=1
    var strokeCount:Int=1;var imageCount:Int=0;var textCharacters:Int=0
    var breakBounds:[CGRect]?=nil
    var paintBounds:CGRect?=nil
}
struct InkDrawing { let shapes: [InkShape]; let bounds: CGRect }
struct InkPage { let drawing: Int; let top: CGFloat; let bottom: CGFloat; let size: CGSize }

func stackDrawings(_ drawings:[InkDrawing]) throws -> InkDrawing {
    var shapes:[InkShape]=[],cursor:CGFloat=0
    for drawing in drawings {
        var offset=CGAffineTransform(translationX:0,y:cursor-drawing.bounds.minY)
        for shape in drawing.shapes {
            guard let path=shape.path.copy(using:&offset) else {throw ExportFailure(message:"Could not position a drawing on its note page.")}
            var moved=shape
            moved.path=path;moved.mask=shape.mask?.copy(using:&offset);moved.bounds=shape.bounds.applying(offset)
            moved.breakBounds=shape.breakBounds?.map{$0.applying(offset)}
            moved.paintBounds=shape.paintBounds?.applying(offset)
            shapes.append(moved)
        }
        cursor += drawing.bounds.height+24
    }
    return InkDrawing(shapes:shapes,bounds:shapes.reduce(CGRect.null){$0.union($1.bounds)})
}

// PDF-to-PDF drawing preserves vector content. Only private intermediate PDFs
// produced by the exporter are accepted, and every source is validated first.
func mergePDFs(_ request:MergeRequest,output:String) throws -> MergeReport {
    let root=URL(fileURLWithPath:request.snapshotRoot).resolvingSymlinksInPath().path
    guard FileManager.default.fileExists(atPath:root+"/.ink-export-snapshot"),!request.pdfs.isEmpty else {
        throw ExportFailure(message:"The combined export requires a private snapshot and at least one note.")
    }
    var documents:[CGPDFDocument]=[]
    for path in request.pdfs {
        let url=URL(fileURLWithPath:path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root+"/"),let document=CGPDFDocument(url as CFURL),document.numberOfPages>0 else {
            throw ExportFailure(message:"An intermediate note PDF is missing or invalid.")
        }
        if request.options.paper=="continuous",document.numberOfPages != 1 {
            throw ExportFailure(message:"Continuous folder export requires exactly one page per note.")
        }
        documents.append(document)
    }
    let count=documents.reduce(0){$0+$1.numberOfPages}
    guard count<=5000 else {throw ExportFailure(message:"This folder would exceed 5,000 PDF pages.")}
    let data=NSMutableData(),background=try hexColor(request.options.background)
    guard let consumer=CGDataConsumer(data:data as CFMutableData),let pdf=CGContext(consumer:consumer,mediaBox:nil,
        [kCGPDFContextTitle:request.title,kCGPDFContextCreator:"Ink Notes Exporter - combined vector ink"] as CFDictionary) else {
        throw ExportFailure(message:"Could not create the combined PDF context.")
    }
    var index=0
    for document in documents {
        for i in 1...document.numberOfPages {
            guard let page=document.page(at:i) else {throw ExportFailure(message:"A note PDF has a missing page.")}
            var box=page.getBoxRect(.mediaBox)
            let boxData=NSData(bytes:&box,length:MemoryLayout<CGRect>.size)
            pdf.beginPDFPage([kCGPDFContextMediaBox:boxData] as CFDictionary)
            pdf.saveGState();pdf.drawPDFPage(page);pdf.restoreGState()
            index += 1
            if request.options.header {
                let margin=CGFloat(request.options.margin)
                pdf.setFillColor(background)
                pdf.fill(CGRect(x:margin-2,y:margin-8,width:120,height:14))
                vectorCaption("\(index) / \(count)",at:CGPoint(x:margin,y:margin-6),width:120,size:8,in:pdf)
            }
            pdf.endPDFPage()
        }
    }
    pdf.closePDF()
    try (data as Data).write(to:URL(fileURLWithPath:output),options:.atomic)
    return MergeReport(pages:count)
}

func vectorCaption(_ text:String,at origin:CGPoint,width:CGFloat,size:CGFloat,in context:CGContext) {
    // Outlining caption glyphs avoids viewer-dependent system-font subsetting
    // across PDF pages. All content remains resolution-independent geometry.
    let font=CTFontCreateWithName("Helvetica" as CFString,size,nil)
    let attributes=[NSAttributedString.Key(kCTFontAttributeName as String):font]
    let line=CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attributes))
    let token=CTLineCreateWithAttributedString(NSAttributedString(string:"…",attributes:attributes))
    let fitted=CTLineCreateTruncatedLine(line,Double(width),.end,token) ?? line
    context.setFillColor(CGColor(srgbRed:0.60,green:0.62,blue:0.65,alpha:1))
    for run in CTLineGetGlyphRuns(fitted) as! [CTRun] {
        let n=CTRunGetGlyphCount(run)
        var glyphs=[CGGlyph](repeating:0,count:n),positions=[CGPoint](repeating:.zero,count:n)
        CTRunGetGlyphs(run,CFRange(location:0,length:n),&glyphs)
        CTRunGetPositions(run,CFRange(location:0,length:n),&positions)
        let runFont=(CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        for i in 0..<n {
            if let glyph=CTFontCreatePathForGlyph(runFont,glyphs[i],nil) {
                var transform=CGAffineTransform(translationX:origin.x+positions[i].x,y:origin.y+positions[i].y)
                if let translated=glyph.copy(using:&transform) {context.addPath(translated)}
            }
        }
    }
    context.fillPath()
}

func hexColor(_ value: String) throws -> CGColor {
    let text = value.hasPrefix("#") ? String(value.dropFirst()) : value
    guard text.count == 6, let n = UInt32(text, radix:16) else { throw ExportFailure(message:"Background must be a six-digit hex color.") }
    return CGColor(srgbRed:CGFloat((n>>16)&255)/255, green:CGFloat((n>>8)&255)/255, blue:CGFloat(n&255)/255, alpha:1)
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
        let rx=max(0.025,p.size.width/2), ry=max(0.025,p.size.height/2)
        let angle=p.azimuth, c=cos(angle), s=sin(angle)
        let u=nx*c+ny*s, v = -nx*s+ny*c
        let d=max(0.0001,sqrt(rx*rx*u*u+ry*ry*v*v))
        let x=rx*rx*u/d, y=ry*ry*v/d
        return CGPoint(x:x*c-y*s,y:x*s+y*c)
    }
    func footprint(_ p: PKStrokePoint) {
        // Four cubic arcs keep round nib caps smooth under deep PDF zoom.
        let rx=max(0.025,p.size.width/2), ry=max(0.025,p.size.height/2)
        let k:CGFloat=0.5522847498307936,c=cos(p.azimuth),s=sin(p.azimuth)
        func q(_ x:CGFloat,_ y:CGFloat)->CGPoint {
            CGPoint(x:p.location.x+x*c-y*s,y:p.location.y+x*s+y*c)
        }
        path.move(to:q(rx,0))
        path.addCurve(to:q(0,ry),control1:q(rx,k*ry),control2:q(k*rx,ry))
        path.addCurve(to:q(-rx,0),control1:q(-k*rx,ry),control2:q(-rx,k*ry))
        path.addCurve(to:q(0,-ry),control1:q(-rx,-k*ry),control2:q(-k*rx,-ry))
        path.addCurve(to:q(rx,0),control1:q(k*rx,-ry),control2:q(rx,-k*ry))
        path.closeSubpath()
    }
    footprint(points[0])
    if points.count > 1 {
        var left:[CGPoint]=[],right:[CGPoint]=[]
        for i in points.indices {
            let a=points[max(0,i-1)].location,b=points[min(points.count-1,i+1)].location
            var dx=b.x-a.x,dy=b.y-a.y
            if hypot(dx,dy)<0.00001 { dx=1;dy=0 }
            let length=hypot(dx,dy),r=radius(points[i],-dy/length,dx/length),p=points[i].location
            left.append(CGPoint(x:p.x+r.x,y:p.y+r.y));right.append(CGPoint(x:p.x-r.x,y:p.y-r.y))
            if i>0 && i<points.count-1 {
                let u=CGPoint(x:p.x-a.x,y:p.y-a.y),v=CGPoint(x:b.x-p.x,y:b.y-p.y)
                if u.x*v.x+u.y*v.y < 0 { footprint(points[i]) }
            }
        }
        path.move(to:left[0])
        for p in simplifiedContour(right, tolerance: tolerance) { path.addLine(to:p) }
        for p in simplifiedContour(left, tolerance: tolerance).reversed() { path.addLine(to:p) }
        path.closeSubpath();footprint(points.last!)
    }
    return path
}

func prepare(_ drawing: PKDrawing, options: ExportOptions, warnings: inout Set<String>) throws -> InkDrawing {
    try prepareStrokes(drawing.strokes,options:options,warnings:&warnings)
}

func prepareStrokes(_ strokes:[PKStroke],options:ExportOptions,warnings:inout Set<String>) throws -> InkDrawing {
    var shapes:[InkShape]=[]
    for stroke in strokes {
        guard stroke.path.count > 0 else { continue }
        if stroke.ink.inkType != .pen {
            warnings.insert("Brush textures and blending are approximated with vector nib outlines; stroke geometry and width are retained.")
        }
        let ranges = stroke.mask == nil ? [CGFloat(0)...CGFloat(stroke.path.count-1)] : stroke.maskedPathRanges
        let compound=CGMutablePath()
        var opacity:CGFloat=0, count=0
        var transform=stroke.transform
        // Bound the contour error after rotation, stretching and skew. Final
        // note scaling can only reduce the error further on the PDF page.
        let stretch = (hypot(transform.a + transform.d, transform.b - transform.c)
            + hypot(transform.a - transform.d, transform.b + transform.c)) / 2
        for range in ranges {
            var samples=Array(stroke.path.interpolatedPoints(in:range,by:.distance(0.75)))
            let last=stroke.path.interpolatedPoint(at:range.upperBound)
            if samples.isEmpty || samples.last!.location != last.location { samples.append(last) }
            var smallestNib = CGFloat.infinity
            for p in samples {
                guard p.location.x.isFinite,p.location.y.isFinite,p.size.width.isFinite,p.size.height.isFinite,
                      p.size.width>=0,p.size.height>=0,p.size.width<10000,p.size.height<10000 else {
                    throw ExportFailure(message:"A stroke has invalid coordinates or nib dimensions.")
                }
                smallestNib = min(smallestNib, max(0.05, min(p.size.width, p.size.height)))
                opacity += p.opacity; count += 1
            }
            let tolerance = min(0.06 / max(1, stretch), 0.025 * smallestNib)
            compound.addPath(outline(samples, tolerance: tolerance))
        }
        guard count>0 else { continue }
        guard let transformed=compound.copy(using:&transform) else { throw ExportFailure(message:"Could not transform an ink stroke.") }
        let mask=stroke.mask?.cgPath.copy(using:&transform)
        // renderBounds includes the mask and is useful for pagination.
        let bounds=stroke.renderBounds
        guard !bounds.isNull,!bounds.isInfinite,bounds.width.isFinite,bounds.height.isFinite else {
            throw ExportFailure(message:"A stroke has invalid rendering bounds.")
        }
        shapes.append(InkShape(path:transformed,mask:mask,evenOdd:stroke.mask?.windingRule == .evenOdd,
                               color:resolvedInk(stroke.ink.color,mode:options.ink,opacity:opacity/CGFloat(count),background:try hexColor(options.background)),bounds:bounds))
    }
    let bounds=shapes.reduce(CGRect.null){$0.union($1.bounds)}
    guard !shapes.isEmpty,!bounds.isNull else { throw ExportFailure(message:"This drawing has no visible ink strokes.") }
    return InkDrawing(shapes:shapes,bounds:bounds)
}

func pageBreak(_ wanted: CGFloat, lower: CGFloat, drawing: InkDrawing) -> CGFloat {
    // Prefer a blank horizontal gap in the last 18% of the page. If there is
    // none, exact clipping splits the drawing without dropping any geometry.
    let start=max(lower,wanted-(wanted-lower)*0.18)
    let intervals=drawing.shapes.flatMap{$0.breakBounds ?? [$0.bounds]}.filter{$0.maxY>start && $0.minY<wanted}.sorted{$0.minY<$1.minY}
    var cursor=start, gaps:[ClosedRange<CGFloat>]=[]
    for r in intervals {
        if r.minY>cursor+3 { gaps.append(cursor...min(wanted,r.minY)) }
        cursor=max(cursor,r.maxY)
    }
    if wanted>cursor+3 { gaps.append(cursor...wanted) }
    if let last=gaps.last { return (last.lowerBound+last.upperBound)/2 }
    return wanted
}

func renderPDF(_ request: RenderRequest, output: String) throws -> ExportReport {
    let options=request.options
    guard ["continuous","a4","letter"].contains(options.paper),["dark","original"].contains(options.ink),
          options.margin.isFinite,options.margin>=12,options.margin<=100 else {
        throw ExportFailure(message:"Invalid export options.")
    }
    let background=try hexColor(options.background)
    var warnings=Set<String>(), drawings:[InkDrawing]=[]
    for input in request.drawings {
        if input.kind=="text" {
            drawings.append(try prepareText(input,options:options));continue
        }
        if input.kind=="image" {
            drawings.append(try prepareImage(input));continue
        }
        if input.kind=="pdf" {
            drawings.append(contentsOf:try preparePDF(input));continue
        }
        let source: [PKDrawing]
        if input.kind == "paper" {
            if #available(macOS 27.0, *),let mixed=try preparePaper(input,root:request.snapshotRoot,options:options,warnings:&warnings) {
                drawings.append(mixed);continue
            }
            let assets=URL(fileURLWithPath:input.path).appendingPathComponent("Assets.bundle").path
            if FileManager.default.fileExists(atPath:assets) {
                throw ExportFailure(message:"This Paper canvas contains images or other objects and needs the included macOS 27 Paper reader.")
            }
            var error:NSError?
            guard let refs=InkReadPaper(input.path,request.snapshotRoot,&error) as? [PKDrawingReference], !refs.isEmpty else {
                throw error ?? ExportFailure(message:"The native Paper reader returned no drawings.") as NSError
            }
            source=refs.map{PKDrawing._unconditionallyBridgeFromObjectiveC($0)}
        } else {
            source=[try PKDrawing(data:Data(contentsOf:URL(fileURLWithPath:input.path)))]
        }
        for d in source { drawings.append(try prepare(d,options:options,warnings:&warnings)) }
    }
    guard !drawings.isEmpty else { throw ExportFailure(message:"The note has no renderable content.") }
    // Lay out the whole note before pagination. Starting a new page for each
    // body block strands a typed title above its handwritten attachment.
    drawings=[try stackDrawings(drawings)]
    let width:CGFloat = options.paper == "letter" ? 612 : 595.276
    let margin=CGFloat(options.margin), topMargin=margin+(options.header ? 18:0), bottomMargin=margin+14
    let global=drawings.reduce(CGRect.null){$0.union($1.bounds)}
    let sourceLeft=global.minX-8, sourceWidth=global.width+16
    // One scale for the whole note; never enlarge a short fragment into a page.
    var scale=min(1,(width-2*margin)/max(1,sourceWidth))
    if options.paper=="continuous" {
        let heightScale=(14400-topMargin-bottomMargin)/max(1,global.height+16)
        if heightScale<scale {
            scale=heightScale
            warnings.insert("This very long note was scaled down uniformly to keep it on one continuous PDF page.")
        }
    }
    var pages:[InkPage]=[]
    for (i,d) in drawings.enumerated() {
        var top=d.bounds.minY-8
        let bottom=d.bounds.maxY+8
        let contentBottom=d.shapes.flatMap{$0.breakBounds ?? [$0.bounds]}.map{$0.maxY}.max() ?? d.bounds.maxY
        if options.paper == "continuous" {
            pages.append(InkPage(drawing:i,top:top,bottom:bottom,size:CGSize(width:width,height:min(14400,max(240,(bottom-top)*scale+topMargin+bottomMargin)))))
        } else {
            let height:CGFloat = options.paper == "letter" ? 792 : 841.89
            let capacity=(height-topMargin-bottomMargin)/scale
            while top < bottom-0.001 {
                let wanted=min(bottom,top+capacity)
                // A canvas has a small padding border. Once all its marks fit,
                // do not give that empty border a page of its own.
                let cut=wanted>=contentBottom ? wanted : pageBreak(wanted,lower:top,drawing:d)
                pages.append(InkPage(drawing:i,top:top,bottom:cut,size:CGSize(width:width,height:height)))
                top=cut>=contentBottom ? bottom : cut
                if pages.count>5000 { throw ExportFailure(message:"This note would exceed 5,000 pages.") }
            }
        }
    }
    let data=NSMutableData()
    guard let consumer=CGDataConsumer(data:data as CFMutableData),let pdf=CGContext(consumer:consumer,mediaBox:nil,
        [kCGPDFContextTitle:request.title,kCGPDFContextCreator:"Ink Notes Exporter - vector ink"] as CFDictionary) else {
        throw ExportFailure(message:"Could not create the PDF context.")
    }
    for (index,page) in pages.enumerated() {
        var box=CGRect(origin:.zero,size:page.size)
        let boxData=NSData(bytes:&box,length:MemoryLayout<CGRect>.size)
        pdf.beginPDFPage([kCGPDFContextMediaBox:boxData] as CFDictionary)
        pdf.setFillColor(background);pdf.fill(box)
        // Captions are outlined glyphs, never raster images.
        if options.header {
            if index==0 { vectorCaption(request.title,at:CGPoint(x:margin,y:page.size.height-margin-6),width:width-2*margin,size:9,in:pdf) }
            vectorCaption("\(index+1) / \(pages.count)",at:CGPoint(x:margin,y:margin-6),width:width-2*margin,size:8,in:pdf)
        }
        pdf.saveGState()
        let contentHeight=(page.bottom-page.top)*scale
        pdf.clip(to:CGRect(x:margin,y:page.size.height-topMargin-contentHeight,width:width-2*margin,height:contentHeight))
        pdf.translateBy(x:margin-sourceLeft*scale,y:page.size.height-topMargin+page.top*scale)
        pdf.scaleBy(x:scale,y:-scale)
        for shape in drawings[page.drawing].shapes {
            let paintBounds=shape.paintBounds ?? shape.bounds
            if paintBounds.maxY>=page.top && paintBounds.minY<=page.bottom {
                paint(shape,in:pdf)
            }
        }
        pdf.restoreGState();pdf.endPDFPage()
    }
    pdf.closePDF()
    try (data as Data).write(to:URL(fileURLWithPath:output),options:.atomic)
    let shapes=drawings.flatMap{$0.shapes},strokes=shapes.reduce(0){$0+$1.strokeCount}
    return ExportReport(pages:pages.count,strokes:strokes,vectorPaths:strokes,warnings:warnings.sorted(),
                        images:shapes.reduce(0){$0+$1.imageCount},textCharacters:shapes.reduce(0){$0+$1.textCharacters})
}

func paint(_ shape:InkShape,in context:CGContext) {
    context.saveGState()
    if let mask=shape.mask {context.addPath(mask);context.clip(using:shape.evenOdd ? .evenOdd:.winding)}
    if let image=shape.image {
        context.translateBy(x:shape.bounds.minX,y:shape.bounds.maxY);context.scaleBy(x:1,y:-1)
        context.draw(image,in:CGRect(origin:.zero,size:shape.bounds.size))
    } else if let document=shape.pdf,let page=document.page(at:shape.pdfPage) {
        let box=page.getBoxRect(.mediaBox)
        context.translateBy(x:shape.bounds.minX,y:shape.bounds.maxY)
        context.scaleBy(x:shape.bounds.width/box.width,y:-shape.bounds.height/box.height)
        context.translateBy(x:-box.minX,y:-box.minY);context.drawPDFPage(page)
    } else {
        context.setFillColor(shape.color);context.addPath(shape.path);context.fillPath()
    }
    context.restoreGState()
}
