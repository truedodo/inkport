import SwiftUI
import AppKit
import PDFKit

struct NoteItem: Decodable, Identifiable {
    let id:Int; let identifier:String; let title:String; let folder:String; let drawings:Int; let otherAttachments:Int
    let folderId:Int; let folderPath:String; let created:Double?
    let images:Int;let textCharacters:Int
    var contentSummary:String {
        var parts:[String]=[]
        if drawings>0 {parts.append("\(drawings) canvas\(drawings==1 ? "":"es")")}
        if images>0 {parts.append("\(images) image\(images==1 ? "":"s")")}
        if textCharacters>0 {parts.append("typed text")}
        return parts.isEmpty ? "Attachments":parts.joined(separator:" · ")
    }
}
struct FolderItem:Identifiable { let id:Int; let name:String; let path:String; let count:Int }

@MainActor final class ExportModel: ObservableObject {
    @Published var notes:[NoteItem]=[]
    @Published var selected:Int?
    @Published var folderId:Int?
    @Published var sort="alphabetical"
    @Published var search=""
    @Published var busy=false
    @Published var status="Reading locally synced notes…"
    @Published var failure:String?
    @Published var preview:URL?
    @Published var previewVersion=UUID()
    @Published var report:String?
    @Published var reveal:URL?
    @Published var paper="continuous"
    @Published var neutralInk=true
    @Published var header=true
    @Published var background="#1C1C1E"
    var chosen:NoteItem? { notes.first{$0.id==selected} }
    var folders:[FolderItem] {
        Dictionary(grouping:notes,by:{$0.folderId}).map { id,group in
            FolderItem(id:id,name:group[0].folder,path:group[0].folderPath,count:group.count)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
    var chosenFolder:FolderItem? { folders.first{$0.id==folderId} }
    var filtered:[NoteItem] {
        notes.filter { (folderId==nil || $0.folderId==folderId) &&
            (search.isEmpty || ($0.title+" "+$0.folderPath).localizedCaseInsensitiveContains(search))
        }.sorted {
            if sort=="date-added",($0.created ?? .greatestFiniteMagnitude) != ($1.created ?? .greatestFiniteMagnitude) {
                return ($0.created ?? .greatestFiniteMagnitude) < ($1.created ?? .greatestFiniteMagnitude)
            }
            let comparison=$0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id<$1.id:comparison == .orderedAscending
        }
    }
    var exportOptions:[String] {
        ["--paper",paper,"--background",background,"--ink",neutralInk ? "dark":"original"]+(header ? []:["--no-header"])
    }
    func selectVisibleNote() { if !filtered.contains(where:{$0.id==selected}) {selected=filtered.first?.id} }

    nonisolated static func run(_ arguments:[String]) throws -> Data {
        guard let script=Bundle.main.url(forResource:"exporter",withExtension:"py"),let executable=Bundle.main.executableURL else {
            throw ExportFailure(message:"The exporter app is incomplete. Rebuild it with build.sh.")
        }
        let process=Process();process.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        process.arguments=[script.path,"--native",executable.path]+arguments
        let stdout=Pipe(),stderr=Pipe();process.standardOutput=stdout;process.standardError=stderr
        try process.run()
        let data=stdout.fileHandleForReading.readDataToEndOfFile()
        let error=stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus==0 else { throw ExportFailure(message:String(data:error,encoding:.utf8) ?? "Export failed.") }
        return data
    }

    func refresh() {
        busy=true;failure=nil;status="Reading locally synced notes…"
        Task {
            do {
                let data=try await Task.detached { try Self.run(["list"]) }.value
                notes=try JSONDecoder().decode([NoteItem].self,from:data)
                status="\(notes.count) notes · read-only access"
                if let id=folderId,!folders.contains(where:{$0.id==id}) {folderId=nil}
                selectVisibleNote()
            } catch { failure=error.localizedDescription;status="Notes access needs attention" }
            busy=false
        }
    }

    func export() {
        guard let note=chosen else { return }
        let panel=NSSavePanel();panel.allowedContentTypes=[.pdf]
        let invalid=CharacterSet(charactersIn:"/:\n\r")
        panel.nameFieldStringValue=note.title.components(separatedBy:invalid).joined(separator:"-")+".pdf"
        panel.title="Export vector handwriting"
        guard panel.runModal() == .OK,let url=panel.url else { return }
        let arguments=["export","--note",String(note.id),"--output",url.path,"--overwrite"]+exportOptions
        busy=true;failure=nil;report=nil;status="Decoding strokes and writing vector PDF…"
        Task {
            do {
                let data=try await Task.detached { try Self.run(arguments) }.value
                let json=try JSONSerialization.jsonObject(with:data) as! [String:Any]
                preview=url;reveal=url;previewVersion=UUID()
                let pages=json["pages"] as? Int ?? 0,strokes=json["strokes"] as? Int ?? 0
                report="Saved \(pages) page\(pages==1 ? "":"s") · \(strokes.formatted()) vector strokes"
                if let images=json["images"] as? Int,images>0 {report! += " · \(images) image\(images==1 ? "":"s")"}
                if let text=json["textCharacters"] as? Int,text>0 {report! += " · typed text included"}
                if let warnings=json["warnings"] as? [String],!warnings.isEmpty { report! += "\n"+warnings.joined(separator:"\n") }
                status="Export complete"
            } catch { failure=error.localizedDescription;status="Export did not complete" }
            busy=false
        }
    }

    func exportFolder() {
        guard let folder=chosenFolder else {return}
        let panel=NSSavePanel();panel.allowedContentTypes=[.pdf]
        panel.title="Export folder as one PDF"
        panel.message="Combine all \(folder.count) notes in \(folder.path), including handwriting, typed text and images. Continuous pages uses exactly one page per note."
        panel.prompt="Export PDF"
        let invalid=CharacterSet(charactersIn:"/:\\\n\r")
        let leaf=String(folder.name.components(separatedBy:invalid).joined(separator:"-").prefix(80))
        panel.nameFieldStringValue=(leaf.isEmpty ? "Notes":leaf)+" - Handwriting.pdf"
        guard panel.runModal() == .OK,let destination=panel.url else {return}
        let arguments=["export-folder","--folder",String(folder.id),"--output",destination.path,"--sort",sort,"--overwrite"]+exportOptions
        busy=true;failure=nil;report=nil
        status="Exporting \(folder.count) notes · \(sort=="alphabetical" ? "alphabetical":"date added, oldest first")…"
        Task {
            do {
                let data=try await Task.detached {try Self.run(arguments)}.value
                let json=try JSONSerialization.jsonObject(with:data) as! [String:Any]
                let total=json["total"] as? Int ?? 0,pages=json["pages"] as? Int ?? 0
                reveal=destination;preview=destination;previewVersion=UUID()
                let entries=json["entries"] as? [[String:Any]] ?? []
                report="Combined \(total) notes into one PDF · \(pages) page\(pages==1 ? "":"s")"
                let warnings=Set(entries.flatMap{($0["warnings"] as? [String]) ?? []}).sorted()
                if !warnings.isEmpty {report! += "\n"+warnings.joined(separator:"\n")}
                status="Folder PDF export complete"
            } catch {failure=error.localizedDescription;status="Folder export did not complete"}
            busy=false
        }
    }
}

struct PDFPreview:NSViewRepresentable {
    let url:URL
    func makeNSView(context:Context)->PDFView { let v=PDFView();v.autoScales=true;v.displayMode = .singlePageContinuous;v.backgroundColor=NSColor(srgbRed:0.075,green:0.08,blue:0.09,alpha:1);return v }
    func updateNSView(_ view:PDFView,context:Context) { if view.document?.documentURL != url {view.document=PDFDocument(url:url)} }
}

struct MainView:View {
    @StateObject var model=ExportModel()
    var body:some View {
        NavigationSplitView {
            VStack(alignment:.leading,spacing:0) {
                VStack(alignment:.leading,spacing:8) {
                    Label("Ink Notes",systemImage:"pencil.tip.crop.circle.fill").font(.system(size:23,weight:.semibold))
                    Text("Your handwriting. Every stroke.").font(.subheadline).foregroundStyle(.secondary)
                    Picker("Folder",selection:$model.folderId) {
                        Text("All folders").tag(Optional<Int>.none)
                        ForEach(model.folders) {folder in
                            Text("\(folder.path) (\(folder.count))").tag(Optional(folder.id))
                        }
                    }.disabled(model.busy).padding(.top,8)
                    Picker("Sort",selection:$model.sort) {
                        Text("Alphabetical").tag("alphabetical")
                        Text("Date added (oldest first)").tag("date-added")
                    }.disabled(model.busy)
                    TextField("Search notes or folders",text:$model.search).textFieldStyle(.roundedBorder).padding(.top,8)
                }.padding(20)
                List(selection:$model.selected) {
                    ForEach(model.filtered) { note in
                        VStack(alignment:.leading,spacing:5) {
                            Text(note.title).font(.system(size:13,weight:.medium)).lineLimit(2)
                            Text("\(note.folderPath) · \(note.contentSummary)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if model.sort=="date-added" {
                                if let created=note.created {
                                    Text(Date(timeIntervalSinceReferenceDate:created),format:.dateTime.day().month(.abbreviated).year())
                                        .font(.caption2).foregroundStyle(.tertiary)
                                } else {Text("Date unavailable").font(.caption2).foregroundStyle(.tertiary)}
                            }
                        }.padding(.vertical,7).tag(note.id)
                    }
                }.listStyle(.sidebar)
                HStack { Image(systemName:"lock.shield");Text("Local processing · Notes stay untouched").font(.caption2) }
                    .foregroundStyle(.secondary).padding(16)
            }.navigationSplitViewColumnWidth(min:240,ideal:300,max:400)
        } detail: {
            VStack(spacing:0) {
                HStack(alignment:.top) {
                    VStack(alignment:.leading,spacing:6) {
                        Text(model.chosen?.title ?? "Vector handwriting export").font(.title2.weight(.semibold)).lineLimit(2)
                        Text("Dark pages, clear ink, crisp at every zoom.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {model.export()} label:{Label("Export PDF…",systemImage:"square.and.arrow.up")}
                        .buttonStyle(.borderedProminent).tint(.orange).disabled(model.busy || model.chosen==nil)
                }.padding(24)
                HStack {
                    if let folder=model.chosenFolder {
                        Text("\(folder.count) notes in \(folder.path)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else {Text("Choose a folder in the sidebar to combine its notes into one PDF.").font(.caption).foregroundStyle(.secondary)}
                    Spacer()
                    Button {model.exportFolder()} label:{Label("Export Folder PDF…",systemImage:"doc.on.doc")}
                        .disabled(model.busy || model.chosenFolder==nil)
                }.padding(.horizontal,24).padding(.bottom,18)
                HStack(spacing:24) {
                    Picker("Pages",selection:$model.paper) {Text("Continuous").tag("continuous");Text("A4").tag("a4");Text("US Letter").tag("letter")}.frame(width:205)
                    Picker("Background",selection:$model.background) {Text("Notes dark").tag("#1C1C1E");Text("Black").tag("#000000");Text("Slate").tag("#171F2A")}.frame(width:190)
                    Spacer()
                }.padding(.horizontal,24).padding(.bottom,16)
                HStack(spacing:24) {
                    Toggle("Adapt text and ink colors for dark pages",isOn:$model.neutralInk)
                    Toggle("Title and page numbers",isOn:$model.header)
                    Spacer()
                }.font(.caption).padding(.horizontal,24).padding(.bottom,20).disabled(model.busy)
                Divider()
                if let failure=model.failure {
                    VStack(alignment:.leading,spacing:14) {
                        Label("Couldn’t complete the request",systemImage:"exclamationmark.circle").font(.headline)
                        Text(failure).textSelection(.enabled).font(.callout)
                        HStack {
                            Button("Open Full Disk Access settings") {NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)}
                            Button("Retry") {model.refresh()}.disabled(model.busy)
                        }
                    }.padding(24).frame(maxWidth:.infinity,alignment:.leading).background(Color.orange.opacity(0.08))
                }
                if let url=model.preview {
                    PDFPreview(url:url).id(model.previewVersion)
                } else {
                    VStack(spacing:16) {
                        Image(systemName:"scribble.variable").font(.system(size:62,weight:.ultraLight)).foregroundStyle(.orange)
                        Text("Made from the original ink").font(.title3.weight(.medium))
                        Text("Select a note or folder and export a PDF to preview it here.\nStroke widths and relative positions stay intact.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Text("Vector handwriting, original images and typed text stay in note order.")
                            .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding(.top,8)
                    }.padding(40).frame(maxWidth:.infinity,maxHeight:.infinity).background(Color.black.opacity(0.15))
                }
                if let report=model.report {
                    HStack(alignment:.top) {
                        Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)
                        Text(report).font(.caption).textSelection(.enabled)
                        Spacer()
                        if let url=model.reveal {Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([url])}}
                    }.padding(16)
                }
                Divider()
                HStack(spacing:10) {
                    if model.busy {ProgressView().controlSize(.small)}
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {model.refresh()} label:{Image(systemName:"arrow.clockwise")}.buttonStyle(.plain).disabled(model.busy).help("Refresh Notes")
                }.padding(14)
            }.frame(minWidth:650)
        }.preferredColorScheme(.dark).frame(minWidth:1000,minHeight:700).task{model.refresh()}
            .onChange(of:model.folderId) {model.selectVisibleNote()}
    }
}

struct InkExporterApp:App {
    var body:some Scene { WindowGroup {MainView()}.defaultSize(width:1150,height:800) }
}

@main struct Program {
    static func main() {
        if CommandLine.arguments.count==4 && ["--render","--merge"].contains(CommandLine.arguments[1]) {
            do {
                let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
                if CommandLine.arguments[1]=="--merge" {
                    let request=try JSONDecoder().decode(MergeRequest.self,from:data)
                    let report=try mergePDFs(request,output:CommandLine.arguments[3])
                    print(String(data:try JSONEncoder().encode(report),encoding:.utf8)!)
                } else {
                    let request=try JSONDecoder().decode(RenderRequest.self,from:data)
                    let report=try renderPDF(request,output:CommandLine.arguments[3])
                    print(String(data:try JSONEncoder().encode(report),encoding:.utf8)!)
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8));exit(1)
            }
        } else { InkExporterApp.main() }
    }
}
