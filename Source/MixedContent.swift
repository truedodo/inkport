import AppKit
import CoreText
import ImageIO

func fragment(_ data:Data,bounds:CGRect,strokes:Int=0,images:Int=0,text:Int=0,breaks:[CGRect]?=nil) throws -> InkDrawing {
    guard let provider=CGDataProvider(data:data as CFData),let document=CGPDFDocument(provider),document.numberOfPages==1 else {
        throw ExportFailure(message:"A content fragment is not a valid single-page PDF.")
    }
    let shape=InkShape(path:CGMutablePath(),mask:nil,evenOdd:false,color:CGColor(gray:1,alpha:1),bounds:bounds,
        pdf:document,strokeCount:strokes,imageCount:images,textCharacters:text,breakBounds:breaks)
    return InkDrawing(shapes:[shape],bounds:bounds)
}

func prepareText(_ input:DrawingInput,options:ExportOptions) throws -> InkDrawing {
    let text=input.text ?? "",width:CGFloat=768
    guard !text.isEmpty else {throw ExportFailure(message:"A typed text block is empty.")}
    let paragraph=NSMutableParagraphStyle();paragraph.lineSpacing=3;paragraph.paragraphSpacing=7
    let background=try hexColor(options.background)
    let base=NSColor(cgColor:resolvedInk(.black,mode:options.ink,opacity:1,background:background)) ?? .white
    let attributed=NSMutableAttributedString(string:text,attributes:[.font:NSFont.systemFont(ofSize:17),.foregroundColor:base,.paragraphStyle:paragraph])
    for span in input.spans ?? [] {
        let range=NSRange(location:span.start,length:span.length)
        guard range.location>=0,range.length>=0,NSMaxRange(range)<=attributed.length else {throw ExportFailure(message:"A typed text style range is invalid.")}
        let size=CGFloat(min(96,max(6,span.size ?? 17)))
        var font=span.fontName.flatMap{NSFont(name:$0,size:size)} ?? NSFont.systemFont(ofSize:size)
        if span.bold == true {font=NSFontManager.shared.convert(font,toHaveTrait:.boldFontMask)}
        if span.italic == true {font=NSFontManager.shared.convert(font,toHaveTrait:.italicFontMask)}
        attributed.addAttribute(.font,value:font,range:range)
        if let c=span.color,c.count>=3 {
            let color=NSColor(srgbRed:c[0],green:c[1],blue:c[2],alpha:c.count>3 ? c[3]:1)
            attributed.addAttribute(.foregroundColor,value:NSColor(cgColor:resolvedInk(color,mode:options.ink,opacity:1,background:background)) ?? base,range:range)
        }
        if span.underline == true {attributed.addAttribute(.underlineStyle,value:NSUnderlineStyle.single.rawValue,range:range)}
        if span.strike == true {attributed.addAttribute(.strikethroughStyle,value:NSUnderlineStyle.single.rawValue,range:range)}
        if let baseline=span.baseline {attributed.addAttribute(.baselineOffset,value:baseline,range:range)}
        let style=paragraph.mutableCopy() as! NSMutableParagraphStyle
        switch span.alignment ?? 0 {case 1:style.alignment = .center;case 2:style.alignment = .right;case 3:style.alignment = .justified;default:break}
        style.headIndent=CGFloat(max(0,span.indent ?? 0))*20;style.firstLineHeadIndent=style.headIndent
        attributed.addAttribute(.paragraphStyle,value:style,range:range)
    }
    let setter=CTFramesetterCreateWithAttributedString(attributed)
    let suggested=CTFramesetterSuggestFrameSizeWithConstraints(setter,CFRange(location:0,length:0),nil,CGSize(width:width,height:1_000_000),nil)
    let height=max(24,ceil(suggested.height)+8)
    var box=CGRect(x:0,y:0,width:width,height:height)
    let data=NSMutableData()
    guard let consumer=CGDataConsumer(data:data as CFMutableData),let pdf=CGContext(consumer:consumer,mediaBox:&box,nil) else {throw ExportFailure(message:"Could not lay out typed text.")}
    pdf.beginPDFPage(nil)
    let path=CGPath(rect:box,transform:nil)
    let frame=CTFramesetterCreateFrame(setter,CFRange(location:0,length:0),path,nil)
    guard CTFrameGetVisibleStringRange(frame).length==attributed.length else {throw ExportFailure(message:"The typed text exceeds the supported page layout size.")}
    let lines=CTFrameGetLines(frame) as! [CTLine]
    var origins=[CGPoint](repeating:.zero,count:lines.count)
    CTFrameGetLineOrigins(frame,CFRange(location:0,length:0),&origins)
    let breaks=lines.enumerated().map {index,line -> CGRect in
        var ascent:CGFloat=0,descent:CGFloat=0,leading:CGFloat=0
        let length=CTLineGetTypographicBounds(line,&ascent,&descent,&leading)
        return CGRect(x:origins[index].x,y:height-origins[index].y-ascent,width:length,height:ascent+descent+leading)
    }
    CTFrameDraw(frame,pdf);pdf.endPDFPage();pdf.closePDF()
    return try fragment(data as Data,bounds:box,text:text.count,breaks:breaks)
}

func prepareImage(_ input:DrawingInput) throws -> InkDrawing {
    guard let source=CGImageSourceCreateWithURL(URL(fileURLWithPath:input.path) as CFURL,nil) else {throw ExportFailure(message:"Could not read an inserted image.")}
    let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any] ?? [:]
    let pixelsWide=properties[kCGImagePropertyPixelWidth] as? Int ?? 0,pixelsHigh=properties[kCGImagePropertyPixelHeight] as? Int ?? 0
    let maximum=max(pixelsWide,pixelsHigh)
    guard maximum>0,maximum<=40000,pixelsWide*pixelsHigh<=100_000_000,let image=CGImageSourceCreateThumbnailAtIndex(source,0,
        [kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,
         kCGImageSourceThumbnailMaxPixelSize:maximum] as CFDictionary) else {throw ExportFailure(message:"An inserted image has invalid dimensions or could not be decoded.")}
    let width=min(768,CGFloat(image.width)),height=width*CGFloat(image.height)/CGFloat(image.width)
    let bounds=CGRect(x:0,y:0,width:width,height:height)
    return InkDrawing(shapes:[InkShape(path:CGMutablePath(),mask:nil,evenOdd:false,color:CGColor(gray:1,alpha:1),bounds:bounds,
        image:image,strokeCount:0,imageCount:1)],bounds:bounds)
}

func preparePDF(_ input:DrawingInput) throws -> [InkDrawing] {
    guard let document=CGPDFDocument(URL(fileURLWithPath:input.path) as CFURL),document.numberOfPages>0 else {throw ExportFailure(message:"An embedded PDF could not be read.")}
    return try (1...document.numberOfPages).map {index in
        guard let page=document.page(at:index) else {throw ExportFailure(message:"An embedded PDF page is missing.")}
        let original=page.getBoxRect(.mediaBox),width=min(768,original.width)
        let bounds=CGRect(x:0,y:0,width:width,height:width*original.height/original.width)
        return InkDrawing(shapes:[InkShape(path:CGMutablePath(),mask:nil,evenOdd:false,color:CGColor(gray:1,alpha:1),bounds:bounds,
            pdf:document,pdfPage:index,strokeCount:0)],bounds:bounds)
    }
}

struct CanvasRect:Codable {let x:Double;let y:Double;let width:Double;let height:Double;var cg:CGRect {CGRect(x:x,y:y,width:width,height:height)}}
struct CanvasFragment:Codable {
    var strokes=0
    var images=0
    var textCharacters=0
    var breaks:[CanvasRect]=[]
    var coverage:CanvasRect?=nil
}
struct CanvasReport:Codable {
    let bounds:CanvasRect
    let fragments:[CanvasFragment]
    let warnings:[String]
}

@available(macOS 27.0, *)
func preparePaper(_ input:DrawingInput,root:String,options:ExportOptions,warnings:inout Set<String>) throws -> InkDrawing? {
    let executable=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("InkPaperReader")
    guard FileManager.default.isExecutableFile(atPath:executable.path) else {return nil}
    let stem=UUID().uuidString,output=URL(fileURLWithPath:root).appendingPathComponent(stem+".pdf")
    let settings=URL(fileURLWithPath:root).appendingPathComponent(stem+".json")
    try JSONEncoder().encode(options).write(to:settings)
    let process=Process();process.executableURL=executable
    var environment=ProcessInfo.processInfo.environment;environment["TMPDIR"]=root+"/";process.environment=environment
    process.arguments=["--render-bundle",input.path,root,settings.path,output.path]
    let stdout=Pipe(),stderr=Pipe();process.standardOutput=stdout;process.standardError=stderr
    try process.run()
    let deadline=DispatchWorkItem {if process.isRunning {process.terminate()}}
    DispatchQueue.global().asyncAfter(deadline:.now()+90,execute:deadline)
    let data=stdout.fileHandleForReading.readDataToEndOfFile(),error=stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit();deadline.cancel()
    if process.terminationReason == .uncaughtSignal {throw ExportFailure(message:"The full Paper reader timed out or stopped unexpectedly. No incomplete PDF was saved.")}
    guard process.terminationStatus==0 else {throw ExportFailure(message:String(data:error,encoding:.utf8) ?? "The full Paper canvas reader failed.")}
    let report=try JSONDecoder().decode(CanvasReport.self,from:data)
    warnings.formUnion(report.warnings)
    let b=report.bounds.cg
    guard let document=CGPDFDocument(output as CFURL),document.numberOfPages>0,
          document.numberOfPages==report.fragments.count else {
        throw ExportFailure(message:"The Paper canvas PDF did not match its fragment report.")
    }
    let canvasBounds=CGRect(x:b.minX,y:0,width:b.width,height:b.height)
    let shapes=report.fragments.enumerated().map {index,part in
        let breaks=part.breaks.map { $0.cg.offsetBy(dx:0,dy:-b.minY) }
        // Every fragment keeps the same coordinate system as the full canvas.
        // Its marks determine which output pages actually need its PDF stream.
        return InkShape(path:CGMutablePath(),mask:nil,evenOdd:false,color:CGColor(gray:1,alpha:1),
            bounds:canvasBounds,pdf:document,pdfPage:index+1,strokeCount:part.strokes,
            imageCount:part.images,textCharacters:part.textCharacters,breakBounds:breaks,
            paintBounds:part.coverage?.cg.offsetBy(dx:0,dy:-b.minY))
    }
    return InkDrawing(shapes:shapes,bounds:canvasBounds)
}
