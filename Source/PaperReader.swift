// Isolated macOS 27 worker. The unsupported storage bridge is kept out of the
// app executable. All inputs are exporter snapshots; it never opens live Notes.
import AppKit
import PencilKit
import PaperKit
import Darwin

// Coherence.Capsule<Paper> is a 40-byte resilient value on the tested runtime.
// Raw words transfer its returned ownership into PaperMarkup.init(model:).
// Using ARC-managed shim fields would release that ownership twice.
struct CapsuleBits {var a:UInt;var b:UInt;var c:UInt;var d:UInt;var reference:UInt}
struct RuntimeMetadata {var value:UnsafeRawPointer;var state:UInt}
class PaperBundleBridge {
    @_silgen_name("$s9Coherence17CRDataStoreBundleC8PaperKitAD0E0VRszrlE04readE0_3urlAA7CapsuleVyAFGAA9CRContextC_10Foundation3URLVtKFZ")
    static func read(_ context:AnyObject,url:URL) throws -> CapsuleBits
}
@_silgen_name("$s8PaperKit0A0VMa") func paperType(_ request:UInt)->RuntimeMetadata
@_silgen_name("$s9Coherence17CRDataStoreBundleCMa") func bundleType(_ request:UInt,_ paper:UnsafeRawPointer,_ witness:UnsafeRawPointer)->RuntimeMetadata
@_silgen_name("$s8PaperKit0A6MarkupV5modelAC9Coherence7CapsuleVyAA0A0VG_tcfC")
func publicMarkup(_ model:CapsuleBits)->PaperMarkup

func loadPaper(_ path:String,root:String) throws -> PaperMarkup {
    guard MemoryLayout<PaperMarkup>.size==40 else {throw ExportFailure(message:"The installed Paper storage layout has changed.")}
    var error:NSError?
    guard let pointer=InkCreatePaperContext(path,root,&error) else {throw error ?? ExportFailure(message:"Could not open the copied Paper canvas.") as NSError}
    let context=Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue()
    let library=dlopen("/System/Library/Frameworks/PaperKit.framework/PaperKit",RTLD_LAZY)
    guard let conformance=dlsym(library,"$s8PaperKit0A0V9Coherence4CRDTAAMc"),
          let resolver=dlsym(dlopen(nil,RTLD_LAZY),"swift_getWitnessTable") else {throw ExportFailure(message:"The installed Paper storage interfaces have changed.")}
    let witnessTable=unsafeBitCast(resolver,to:(@convention(c)(UnsafeRawPointer,UnsafeRawPointer,UnsafeRawPointer?)->UnsafeRawPointer).self)
    let metadata=paperType(0).value,witness=witnessTable(conformance,metadata,nil)
    let type=unsafeBitCast(bundleType(0,metadata,witness).value,to:PaperBundleBridge.Type.self)
    return publicMarkup(try type.read(context,url:URL(fileURLWithPath:path)))
}

func canvasRect(_ r:CGRect)->CanvasRect {CanvasRect(x:r.minX,y:r.minY,width:r.width,height:r.height)}

func renderCanvas(_ markup:PaperMarkup,options:ExportOptions,output:String) async throws -> CanvasReport {
    let bounds=markup.contentsRenderFrame.insetBy(dx:-8,dy:-8)
    guard !bounds.isNull,!bounds.isInfinite,bounds.width>0,bounds.height>0 else {throw ExportFailure(message:"The Paper canvas has no visible content.")}
    let writer=try PDFWriter(output,title:"Paper canvas",box:CGRect(origin:.zero,size:bounds.size))
    let pdf=writer.context
    var warnings=Set<String>(),pending:[PKStroke]=[]
    var fragments:[CanvasFragment]=[],fragment=CanvasFragment(),coverage=CGRect.null
    let paginate=options.paper != "continuous"
    let pageBackground=try hexColor(options.background)
    let useDarkAppearance=options.ink=="dark" && pageIsDark(pageBackground)

    func beginFragment() {
        pdf.beginPDFPage(nil)
        pdf.translateBy(x:-bounds.minX,y:bounds.maxY)
        pdf.scaleBy(x:1,y:-1)
    }
    func finishFragment() {
        pdf.endPDFPage()
        fragment.coverage=coverage.isNull ? nil : canvasRect(coverage)
        fragments.append(fragment)
        fragment=CanvasFragment()
        coverage = .null
    }
    func recordMark(_ bounds:CGRect,paintBounds:CGRect) {
        // Consecutive marks stay in drawing order. The full paths are kept,
        // including when a single mark spans more than one output page.
        if paginate && !coverage.isNull && coverage.union(paintBounds).height>192 {
            finishFragment()
            beginFragment()
        }
        fragment.breaks.append(canvasRect(bounds))
        coverage=coverage.union(paintBounds)
    }
    func flushInk() throws {
        let visible=pending.filter{$0.path.count>0 && ($0.mask==nil || !$0.maskedPathRanges.isEmpty)}
        pending=[]
        if visible.isEmpty {return}
        let drawing=try prepareStrokes(visible,options:options,warnings:&warnings)
        for shape in drawing.shapes {
            let pathBounds=shape.path.boundingBoxOfPath
            let painted=shape.mask.map{pathBounds.intersection($0.boundingBoxOfPath)} ?? pathBounds
            recordMark(shape.bounds,paintBounds:shape.bounds.union(painted))
            paint(shape,in:pdf)
            fragment.strokes += 1
        }
    }
    beginFragment()
    for element in markup.subelements {
        if let stroke=element as? PKStroke {pending.append(stroke);continue}
        try flushInk()
        let frame=element.renderFrame
        recordMark(frame,paintBounds:frame.insetBy(dx:-8,dy:-8))
        if let image=element as? ImageMarkup {
            guard await image.image != nil else {throw ExportFailure(message:"A Paper image asset is missing. Open the note in Notes to finish downloading it, then retry.")}
            fragment.images += 1
        }
        var rendered: any Markup=element
        if var shape=element as? ShapeMarkup {
            fragment.textCharacters += shape.attributedText.characters.count
            if options.ink=="dark" {
                let textBackground=shape.fillColor.flatMap{$0.alpha>0.8 ? $0:nil} ?? pageBackground
                var attributed=shape.attributedText
                for run in Array(attributed.runs) {
                    if let color=run.appKit.foregroundColor {
                        attributed[run.range].appKit.foregroundColor=NSColor(cgColor:resolvedInk(color,mode:options.ink,opacity:1,background:textBackground))
                    }
                }
                shape.attributedText=attributed
                if let stroke=shape.strokeColor,let color=NSColor(cgColor:stroke) {
                    shape.strokeColor=resolvedInk(color,mode:options.ink,opacity:1,background:pageBackground)
                }
                rendered=shape
            }
        }
        // Draw only this non-ink object through Apple's engine. Ink is always
        // painted above as vector outlines, never via PencilKit raster previews.
        var part=PaperMarkup(bounds:markup.bounds)
        part.subelements.append(rendered)
        await part.draw(in:pdf,frame:markup.bounds,options:RenderingOptions(darkUserInterfaceStyle:useDarkAppearance))
    }
    try flushInk()
    finishFragment()
    guard fragments.contains(where:{!$0.breaks.isEmpty}) else {
        throw ExportFailure(message:"The Paper canvas has no visible marks.")
    }
    try writer.finish(pages:fragments.count)
    return CanvasReport(bounds:canvasRect(bounds),fragments:fragments,warnings:warnings.sorted())
}

func makeFixture(_ root:String) async throws {
    let url=URL(fileURLWithPath:root,isDirectory:true)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
    setenv("TMPDIR",root+"/",1)
    try Data().write(to:url.appendingPathComponent(".ink-export-snapshot"))
    var m=PaperMarkup(bounds:CGRect(x:0,y:0,width:768,height:450))
    m.insertNewTextbox(attributedText:NSAttributedString(string:"Canvas typed label",attributes:[.font:NSFont.systemFont(ofSize:24),.foregroundColor:NSColor(srgbRed:0,green:0,blue:0.35,alpha:1)]),frame:CGRect(x:30,y:70,width:360,height:60))
    let strokes=[30,440].map {y in PKStroke(ink:PKInk(.pen,color:.black),path:PKStrokePath(controlPoints:[
        PKStrokePoint(location:CGPoint(x:30,y:CGFloat(y)),timeOffset:0,size:CGSize(width:5,height:5),opacity:1,force:1,azimuth:0,altitude:1),
        PKStrokePoint(location:CGPoint(x:600,y:CGFloat(y)),timeOffset:1,size:CGSize(width:5,height:5),opacity:1,force:1,azimuth:0,altitude:1)],creationDate:Date()))}
    m.append(contentsOf:PKDrawing(strokes:strokes))
    try await m.dataRepresentation().write(to:url.appendingPathComponent("mixed.paper"))
}

@main struct PaperReader {
    static func main() async {
        do {
            let args=CommandLine.arguments
            if args.count==3,args[1]=="--make-fixture" {try await makeFixture(args[2]);return}
            guard args.count==6,["--render-bundle","--render-markup"].contains(args[1]) else {throw ExportFailure(message:"Invalid Paper reader request.")}
            func canonical(_ path:String) throws -> String {
                guard let pointer=realpath(path,nil) else {throw ExportFailure(message:"A Paper snapshot path is missing.")}
                defer {free(pointer)}
                return String(cString:pointer)
            }
            let root=try canonical(args[3]),input=try canonical(args[2])
            let outputParent=try canonical(URL(fileURLWithPath:args[5]).deletingLastPathComponent().path)
            guard FileManager.default.fileExists(atPath:root+"/.ink-export-snapshot") else {throw ExportFailure(message:"The Paper snapshot marker is missing.")}
            guard input.hasPrefix(root+"/"),outputParent==root || outputParent.hasPrefix(root+"/") else {throw ExportFailure(message:"The full Paper reader accepts only exporter snapshot paths.")}
            setenv("TMPDIR",root+"/",1)
            let options=try JSONDecoder().decode(ExportOptions.self,from:Data(contentsOf:URL(fileURLWithPath:args[4])))
            let markup=args[1]=="--render-bundle" ? try loadPaper(args[2],root:root):try PaperMarkup(dataRepresentation:Data(contentsOf:URL(fileURLWithPath:args[2])))
            let report=try await renderCanvas(markup,options:options,output:args[5])
            print(String(data:try JSONEncoder().encode(report),encoding:.utf8)!)
        } catch {FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8));exit(1)}
    }
}
