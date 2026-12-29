import AppKit
import PencilKit
import ImageIO
import PDFKit

func verifyFolderPages(_ root: URL) throws {
    var options = ExportOptions()
    options.background = "#FFFFFF"
    let background = try hexColor(options.background)
    precondition(!pageIsDark(background))
    for color in [NSColor.white, .labelColor, .black] {
        let adapted = resolvedInk(color, mode: "dark", opacity: 1, background: background)
        let c = NSColor(cgColor: adapted)!.usingColorSpace(.sRGB)!
        let rgb = InkRGB(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
        precondition(rgb.contrast(on: InkRGB(r: 1, g: 1, b: 1)) >= 4.499)
    }

    let white = InkRGB(r: 1, g: 1, b: 1)
    for hex in ["#00A9CE", "#34C759", "#FF9500", "#FF3B30", "#AF52DE", "#007AFF"] {
        let original = try hexColor(hex)
        let color = NSColor(cgColor: original)!
        for opacity in [1.0, 0.35] {
            let mapped = resolvedInk(color, mode: "dark", opacity: opacity, background: background)
            let channels = mapped.components!
            for i in 0..<3 { precondition(abs(channels[i] - original.components![i]) < 0.00001, hex) }
            precondition(abs(mapped.alpha - opacity) < 0.00001)
        }
    }
    let gold = readableInk(InkRGB(r: 1, g: 0.8, b: 0), on: white, alpha: 1)
    precondition(gold.r > 0.9 && gold.g > 0.7 && gold.contrast(on: white) >= 1.649)
    let marker = readableInk(InkRGB(r: 1, g: 0.8, b: 0), on: white, alpha: 0.3)
    precondition(marker.r == gold.r && marker.g == gold.g && marker.b == gold.b)

    func note(_ index: Int) -> RenderRequest {
        var input = DrawingInput(path: "", kind: "text", width: 768, height: 0)
        input.text = "Body \(index)"
        return RenderRequest(snapshotRoot: root.path, title: "Title \(index)", drawings: [input], options: options)
    }
    func check(_ url: URL) {
        let document = PDFDocument(url: url)!
        precondition(document.pageCount == 3)
        for i in 1...3 {
            let words = document.page(at: i - 1)!.string!.filter { !$0.isWhitespace }
            precondition(words.contains("Title\(i)") && words.contains("Body\(i)") && words.contains("\(i)/3"),
                         "Wrong page text: \(words)")
        }
    }

    let direct = root.appendingPathComponent("direct-folder.pdf")
    let request = BatchRequest(title: "Test", notes: (1...3).map(note), direct: true)
    let report = try renderBatch(request, output: direct.path)
    precondition(report.notes.map(\.pages) == [1, 1, 1])
    check(direct)
    var parts = [String]()
    for group in [[1, 2], [3]] {
        let output = root.appendingPathComponent("part-\(parts.count).pdf")
        let batch = BatchRequest(title: "Test", notes: group.map(note), direct: false)
        _ = try renderBatch(batch, output: output.path)
        parts.append(output.path)
    }
    let combined = root.appendingPathComponent("merged-folder.pdf")
    let merge = MergeRequest(snapshotRoot: root.path, title: "Test", pdfs: parts, options: options,
                             pages: 3, partPages: [2, 1])
    _ = try mergePDFs(merge, output: combined.path)
    check(combined)
    print("Folder fixtures passed: white page contrast, shared text, sorted pages and global footers.")
}

func verifySelectableText(_ root: URL) throws {
    let lines = (1...125).map { "Lecture \($0)" }
    var input = DrawingInput(path: "", kind: "text", width: 768, height: 0)
    input.text = lines.joined(separator: "\n")
    var options = ExportOptions()
    options.paper = "letter"
    options.header = false
    let request = RenderRequest(snapshotRoot: root.path, title: "Typed notes", drawings: [input], options: options)
    let output = root.appendingPathComponent("selectable-text.pdf")
    let report = try renderPDF(request, output: output.path)
    let document = PDFDocument(url: output)!
    precondition(report.pages > 1 && document.pageCount == report.pages)
    precondition(report.textCharacters == input.text!.count)
    let words = (0..<document.pageCount).flatMap { index in
        let text = document.page(at: index)!.string!
        return text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
    precondition(words == lines.flatMap { $0.components(separatedBy: " ") },
                 "Each typed line must be selectable exactly once and in order across pages")
}

func verifyPortraitColors(_ output: URL) {
    let page = CGPDFDocument(output as CFURL)!.page(at: 1)!
    let size = page.getBoxRect(.mediaBox).size
    let width = Int(size.width), height = Int(size.height)
    precondition(height > width)
    let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                           space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
    bitmap.drawPDFPage(page)
    let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
    let top = ((height / 4) * width + width / 2) * 4
    let bottom = ((height * 3 / 4) * width + width / 2) * 4
    precondition(pixels[top] > 200 && pixels[bottom + 2] > 200, "Clockwise rotation should put red above blue")
}

func verifyEmbeddedMedia(_ root: URL) throws {
    let bitmap = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    bitmap.setFillColor(NSColor.red.cgColor)
    bitmap.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
    bitmap.setFillColor(NSColor.blue.cgColor)
    bitmap.fill(CGRect(x: 320, y: 0, width: 320, height: 320))
    var options = ExportOptions()
    options.header = false
    for orientation in [1, 6] {
        let file = root.appendingPathComponent("photo-\(orientation).jpg")
        let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, bitmap.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        let image = DrawingInput(path: file.path, kind: "image", width: 768, height: 0)
        let request = RenderRequest(snapshotRoot: root.path, title: "Photo", drawings: [image], options: options)
        let output = root.appendingPathComponent("photo-\(orientation).pdf")
        let report = try renderPDF(request, output: output.path)
        precondition(report.pages == 1 && report.images == 1)
        let document = PDFDocument(url: output)!
        let page = document.page(at: 0)!
        let size = page.bounds(for: .mediaBox).size
        if orientation == 1 {
            let jpeg = try Data(contentsOf: file)
            let pdf = try Data(contentsOf: output)
            precondition(pdf.range(of: jpeg) != nil, "The PDF should contain the original JPEG stream")
            page.rotation = 90
            let rotated = root.appendingPathComponent("rotated.pdf")
            precondition(document.write(to: rotated))
            let input = DrawingInput(path: rotated.path, kind: "pdf", width: 768, height: 0)
            let bounds = try preparePDF(input)[0].bounds
            precondition(abs(bounds.width / bounds.height - size.height / size.width) < 0.001)
            let portrait = root.appendingPathComponent("portrait.pdf")
            let embedded = RenderRequest(snapshotRoot: root.path, title: "Rotated PDF", drawings: [input], options: options)
            _ = try renderPDF(embedded, output: portrait.path)
            verifyPortraitColors(portrait)
        } else {
            verifyPortraitColors(output)
        }
    }
}

func point(_ x:CGFloat,_ y:CGFloat,_ width:CGFloat,_ time:Double=0)->PKStrokePoint {
    PKStrokePoint(location:CGPoint(x:x,y:y),timeOffset:time,size:CGSize(width:width,height:width),opacity:1,force:1,azimuth:0,altitude:CGFloat.pi/2)
}

func verifyDarkColors(_ root:URL) throws {
    // Includes the navy and purple values found in Assignment-1/Lecture-20.
    let palette:[(String,InkRGB)]=[
        ("Navy",InkRGB(r:0,g:0,b:0.463)),("Purple",InkRGB(r:0.255,g:0,b:0.293)),
        ("Dark red",InkRGB(r:0.4,g:0,b:0)),("Dark green",InkRGB(r:0,g:0.25,b:0)),
        ("Blue",InkRGB(r:0,g:0.09,b:0.516)),("Yellow",InkRGB(r:1,g:1,b:0))]
    for background in ["#1C1C1E","#000000","#171F2A"] {
        let bgColor=try hexColor(background),c=NSColor(cgColor:bgColor)!.usingColorSpace(.sRGB)!
        let bg=InkRGB(r:c.redComponent,g:c.greenComponent,b:c.blueComponent)
        for (name,source) in palette {
            let color=NSColor(srgbRed:source.r,green:source.g,blue:source.b,alpha:1)
            let mapped=NSColor(cgColor:resolvedInk(color,mode:"dark",opacity:1,background:bgColor))!.usingColorSpace(.sRGB)!
            let result=InkRGB(r:mapped.redComponent,g:mapped.greenComponent,b:mapped.blueComponent)
            precondition(result.contrast(on:bg)>=4.499,"\(name) must remain readable against \(background)")
            if name=="Navy" || name=="Blue" {precondition(result.b>result.r && result.b>result.g)}
            if name=="Purple" {precondition(result.r>result.g && result.b>result.g)}
            if name=="Dark red" {precondition(result.r>result.g && result.r>result.b)}
            if source.contrast(on:bg)>=4.5 {precondition(abs(result.r-source.r)<0.000001 && abs(result.g-source.g)<0.000001 && abs(result.b-source.b)<0.000001)}
            if #available(macOS 26.0, *),name=="Navy" || name=="Purple" {
                let native=NSColor(cgColor:PKInkingToolReference.invertColor(color.cgColor).takeUnretainedValue())!.usingColorSpace(.sRGB)!
                precondition(abs(result.r-native.redComponent)<0.000001 && abs(result.g-native.greenComponent)<0.000001 && abs(result.b-native.blueComponent)<0.000001,"Use Apple's native appearance conversion when it is already readable")
            }
            let original=NSColor(cgColor:resolvedInk(color,mode:"original",opacity:0.6,background:bgColor))!.usingColorSpace(.sRGB)!
            precondition(abs(original.redComponent-source.r)<0.000001 && abs(original.blueComponent-source.b)<0.000001 && abs(original.alphaComponent-0.6)<0.000001)
        }
    }
    let alphaSource=NSColor(srgbRed:0,green:0,blue:0.463,alpha:0.8)
    precondition(abs(resolvedInk(alphaSource,mode:"dark",opacity:0.7).alpha-0.56)<0.000001)
    var blocks:[DrawingInput]=[]
    let text=palette.map{$0.0+" text and ink"}.joined(separator:"\n")
    var input=DrawingInput(path:"",kind:"text",width:768,height:0);input.text=text
    var spans:[TextSpan]=[],start=0
    for (index,item) in palette.enumerated() {
        let length=(item.0+" text and ink").utf16.count+(index<palette.count-1 ? 1:0)
        var span=TextSpan(start:start,length:length);span.size=26;span.color=[item.1.r,item.1.g,item.1.b,1]
        spans.append(span);start += length
    }
    input.spans=spans;blocks.append(input)
    let strokes=palette.enumerated().map {index,item in
        PKStroke(ink:PKInk(.pen,color:NSColor(srgbRed:item.1.r,green:item.1.g,blue:item.1.b,alpha:1)),
            path:PKStrokePath(controlPoints:[point(30,CGFloat(index)*50+30,5),point(600,CGFloat(index)*50+30,5,1)],creationDate:Date()))
    }
    let ink=root.appendingPathComponent("dark-color-ink.pkdrawing")
    try PKDrawing(strokes:strokes).dataRepresentation().write(to:ink)
    blocks.append(DrawingInput(path:ink.path,kind:"classic",width:768,height:400))
    for mode in ["original","dark"] {
        var options=ExportOptions();options.ink=mode;options.header=false
        let request=RenderRequest(snapshotRoot:root.path,title:"Color readability",drawings:blocks,options:options)
        let report=try renderPDF(request,output:root.appendingPathComponent("colors-\(mode).pdf").path)
        precondition(report.pages==1 && report.strokes==palette.count && report.textCharacters>0)
    }
    print("Dark color fixtures passed: contrast, hue families, readable-color preservation, original mode, opacity, typed text and vector ink.")
}

func verifyFlowPagination(_ root:URL,shortInk:DrawingInput) throws {
    var title=DrawingInput(path:"",kind:"text",width:768,height:0)
    title.text="Lecture pagination regression"
    var style=TextSpan(start:0,length:title.text!.utf16.count);style.bold=true;style.size=28
    title.spans=[style]
    let strokes=(0..<18).map {index in
        PKStroke(ink:PKInk(.pen,color:.systemGreen),path:PKStrokePath(controlPoints:[
            point(50,CGFloat(index)*120+40,8),point(700,CGFloat(index)*120+40,8,1)],creationDate:Date()))
    }
    let longFile=root.appendingPathComponent("pagination-long.pkdrawing")
    try PKDrawing(strokes:strokes).dataRepresentation().write(to:longFile)
    let longInk=DrawingInput(path:longFile.path,kind:"classic",width:768,height:2200)
    for paper in ["a4","letter"] {
        for header in [true,false] {
            var options=ExportOptions();options.paper=paper;options.header=header
            let short=RenderRequest(snapshotRoot:root.path,title:"Short note",drawings:[title,shortInk,shortInk],options:options)
            let report=try renderPDF(short,output:root.appendingPathComponent("\(paper)-short-\(header).pdf").path)
            precondition(report.pages==1 && report.strokes==10,"A title and two short drawings should share the same page")
            let long=RenderRequest(snapshotRoot:root.path,title:"Long note",drawings:[title,longInk],options:options)
            let output=root.appendingPathComponent("\(paper)-title-handwriting-\(header).pdf")
            let longReport=try renderPDF(long,output:output.path)
            precondition(longReport.pages>1 && longReport.strokes==18)
            let page=CGPDFDocument(output as CFURL)!.page(at:1)!
            let size=page.getBoxRect(.mediaBox).size,w=Int(size.width),h=Int(size.height)
            let bitmap=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            bitmap.drawPDFPage(page)
            let pixels=bitmap.data!.assumingMemoryBound(to:UInt8.self)
            var greenPixels=0
            // Ignore the title, headers and footers: handwriting must already
            // be visible in the middle of page one, even for a long attachment.
            for y in 120..<(h-120) {for x in 32..<(w-32) {
                let i=(y*w+x)*4
                if pixels[i+1]>120 && Int(pixels[i+1])>Int(pixels[i])+30 {greenPixels += 1}
            }}
            precondition(greenPixels>500,"The first page must contain handwriting below the title")
            // Leave only four points of ink clearance at the page boundary:
            // the extra eight-point border must not create an empty page.
            let initial=PKDrawing(strokes:[strokes[0],strokes[1]])
            var warnings=Set<String>()
            let measured=try prepare(initial,options:options,warnings:&warnings)
            let pageWidth:CGFloat=paper=="letter" ? 612:595.276
            let pageHeight:CGFloat=paper=="letter" ? 792:841.89
            let scale=min(1,(pageWidth-64)/(measured.bounds.width+16))
            let capacity=(pageHeight-32-(header ? 18:0)-46)/scale
            let lastY=measured.bounds.minY-8+capacity-4-4
            let edge=PKDrawing(strokes:[strokes[0],PKStroke(ink:PKInk(.pen,color:.systemGreen),path:PKStrokePath(controlPoints:[
                point(50,lastY,8),point(700,lastY,8,1)],creationDate:Date()))])
            let edgeFile=root.appendingPathComponent("edge.pkdrawing");try edge.dataRepresentation().write(to:edgeFile)
            let edgeRequest=RenderRequest(snapshotRoot:root.path,title:"Padding boundary",drawings:[DrawingInput(path:edgeFile.path,kind:"classic",width:768,height:0)],options:options)
            let edgeReport=try renderPDF(edgeRequest,output:root.appendingPathComponent("\(paper)-padding-\(header).pdf").path)
            precondition(edgeReport.pages==1,"Trailing padding must not create a blank page")
        }
    }
    print("Flow pagination fixtures passed: A4/Letter, headers on/off, titles sharing a page with short drawings, and long ink starting on page one.")
}

@main struct Fixtures {
    static func main() throws {
        let nearStraight = (0...20).map { index in
            CGPoint(x: CGFloat(index), y: index == 0 || index == 20 ? 0 : 0.04)
        }
        precondition(simplifiedContour(nearStraight, tolerance: 0.06) == [nearStraight[0], nearStraight[20]])
        let kink = [CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0.1), CGPoint(x: 10, y: 0)]
        precondition(simplifiedContour(kink, tolerance: 0.06) == kink)
        let retrace = [0, 10, 8, 20].map { CGPoint(x: $0, y: 0) }
        precondition(simplifiedContour(retrace, tolerance: 0.06) == retrace)
        let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data().write(to:root.appendingPathComponent(".ink-export-snapshot"))
        try verifyDarkColors(root)
        try verifySelectableText(root)
        try verifyFolderPages(root)
        try verifyEmbeddedMedia(root)
        // A red taper, neutral line, blue masked line with an erased center,
        // transformed yellow stroke, and a single-point white dot.
        let mask=NSBezierPath(rect:CGRect(x:50,y:180,width:95,height:60))
        mask.appendRect(CGRect(x:225,y:180,width:95,height:60))
        let strokes=[
            PKStroke(ink:PKInk(.pen,color:.systemRed),path:PKStrokePath(controlPoints:[point(50,70,2),point(300,70,16,1)],creationDate:Date())),
            PKStroke(ink:PKInk(.pen,color:.black),path:PKStrokePath(controlPoints:[point(50,140,5),point(300,140,5,1)],creationDate:Date())),
            PKStroke(ink:PKInk(.pen,color:.systemBlue),path:PKStrokePath(controlPoints:[point(50,210,12),point(300,210,12,1)],creationDate:Date()),mask:mask),
            PKStroke(ink:PKInk(.pen,color:.systemYellow),path:PKStrokePath(controlPoints:[point(0,0,6),point(120,0,6,1)],creationDate:Date()),transform:CGAffineTransform(a:0.9,b:0.25,c:0,d:1,tx:70,ty:280)),
            PKStroke(ink:PKInk(.pen,color:.white),path:PKStrokePath(controlPoints:[point(300,320,9)],creationDate:Date()))
        ]
        let drawing=PKDrawing(strokes:strokes)
        let input=root.appendingPathComponent("fixture.pkdrawing")
        try drawing.dataRepresentation().write(to:input)
        var options=ExportOptions();options.paper="continuous";options.header=false
        let request=RenderRequest(snapshotRoot:root.path,title:"Ink geometry fixture",drawings:[DrawingInput(path:input.path,kind:"classic",width:400,height:400)],options:options)
        try verifyFlowPagination(root,shortInk:request.drawings[0])
        let report=try renderPDF(request,output:root.appendingPathComponent("geometry.pdf").path)
        precondition(report.strokes==5 && report.pages==1)
        let imageContext=CGContext(data:nil,width:1200,height:600,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        imageContext.setFillColor(CGColor(srgbRed:0.1,green:0.5,blue:0.9,alpha:1));imageContext.fill(CGRect(x:0,y:0,width:1200,height:600))
        let imageFile=root.appendingPathComponent("original-image.png")
        let destination=CGImageDestinationCreateWithURL(imageFile as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(destination,imageContext.makeImage()!,nil);precondition(CGImageDestinationFinalize(destination))
        var before=DrawingInput(path:"",kind:"text",width:768,height:0);before.text="Typed text before handwriting"
        var after=DrawingInput(path:"",kind:"text",width:768,height:0);after.text="Typed text after the original image"
        let mixedRequest=RenderRequest(snapshotRoot:root.path,title:"Mixed note",drawings:[before]+request.drawings+[DrawingInput(path:imageFile.path,kind:"image",width:768,height:0),after]+request.drawings,options:options)
        let mixed=try renderPDF(mixedRequest,output:root.appendingPathComponent("mixed.pdf").path)
        precondition(mixed.pages==1 && mixed.strokes==10 && mixed.images==1 && mixed.textCharacters>0)
        let multiple=RenderRequest(snapshotRoot:root.path,title:"Two drawings in one note",drawings:request.drawings+request.drawings,options:options)
        let multiplePDF=root.appendingPathComponent("multiple-drawings.pdf")
        let multipleReport=try renderPDF(multiple,output:multiplePDF.path)
        precondition(multipleReport.pages==1 && multipleReport.strokes==10,"Multiple drawings must share one Continuous note page")
        let tall=PKDrawing(strokes:[0,20000].map { y in
            PKStroke(ink:PKInk(.pen,color:.black),path:PKStrokePath(controlPoints:[point(80,CGFloat(y),6)],creationDate:Date()))
        })
        let tallInput=root.appendingPathComponent("tall.pkdrawing")
        try tall.dataRepresentation().write(to:tallInput)
        let tallRequest=RenderRequest(snapshotRoot:root.path,title:"Very long note",drawings:[DrawingInput(path:tallInput.path,kind:"classic",width:400,height:20000)],options:options)
        let tallPDF=root.appendingPathComponent("tall.pdf")
        let tallReport=try renderPDF(tallRequest,output:tallPDF.path)
        precondition(tallReport.pages==1 && !tallReport.warnings.isEmpty)
        precondition(CGPDFDocument(tallPDF as CFURL)!.page(at:1)!.getBoxRect(.mediaBox).height<=14400.01)
        let mergeRequest=MergeRequest(snapshotRoot:root.path,title:"Combined notes",pdfs:[root.appendingPathComponent("geometry.pdf").path,multiplePDF.path],options:options)
        let mergedPDF=root.appendingPathComponent("combined.pdf")
        let merged=try mergePDFs(mergeRequest,output:mergedPDF.path)
        let mergedDocument=CGPDFDocument(mergedPDF as CFURL)!
        precondition(merged.pages==2 && mergedDocument.numberOfPages==2)
        precondition(mergedDocument.page(at:2)!.getBoxRect(.mediaBox).height>mergedDocument.page(at:1)!.getBoxRect(.mediaBox).height)
        var warnings=Set<String>()
        let prepared=try prepare(drawing,options:options,warnings:&warnings)
        precondition(prepared.shapes.count==5)
        let blue=prepared.shapes[2]
        precondition(blue.mask != nil)
        let visible=strokeVisibleRanges(strokes[2])
        precondition(visible==2,"An erased center must remain split into two visible ranges")
        let d=InkDrawing(shapes:prepared.shapes,bounds:prepared.bounds)
        let split=PageBreaks(d).cut(175,lower:0)
        precondition(split>145 && split<180,"Page break should choose a gap between lines")
        var error:NSError?
        precondition(InkReadPaper("/not-a-snapshot","/tmp",&error)==nil && error != nil)
        error = nil
        precondition(InkCreatePaperContext("/not-a-snapshot","/tmp",&error)==nil && error != nil)
        print("Native fixtures passed: ink geometry, eraser mask, transforms, whitespace pagination, multiple drawings on one note page, very long Continuous notes, vector PDF merging, and copy-only guard.")
    }
    static func strokeVisibleRanges(_ s:PKStroke)->Int {s.maskedPathRanges.count}
}
