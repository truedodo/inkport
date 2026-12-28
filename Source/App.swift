import AppKit
import PDFKit
import SwiftUI

// Use the property wrapper with Command Line Tools SDKs that lack the SwiftUI macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct NoteItem: Decodable, Identifiable {
    let id: Int
    let identifier: String?
    let title, folder, folderPath: String
    let folderId, drawings, images, textCharacters, otherAttachments: Int
    let created: Double?

    var symbol: String {
        if drawings > 0 { return "pencil.and.scribble" }
        if images > 0 { return "photo" }
        return textCharacters > 0 ? "doc.text" : "paperclip"
    }

    var contentDescription: String {
        var parts = [String]()
        if drawings > 0 { parts.append("Handwriting") }
        if images > 0 { parts.append("Images") }
        if textCharacters > 0 { parts.append("Text") }
        if otherAttachments > 0 { parts.append("Attachments") }
        return parts.joined(separator: ", ")
    }
}

struct FolderItem: Identifiable {
    let id: Int
    let name, path: String
    let count: Int
}

struct PDFSettings: Equatable {
    var paper = "continuous"
    var background = "#1C1C1E"
    var adaptInk = true
    var header = true

    var arguments: [String] {
        ["--paper", paper, "--background", background, "--ink", adaptInk ? "dark" : "original"]
            + (header ? [] : ["--no-header"])
    }
}

struct PreviewRequest: Equatable {
    let note: Int?
    let settings: PDFSettings
    let generation: Int
}

struct JobReport: Decodable {
    struct Entry: Decodable { let warnings: [String] }
    let bytes: Int64
    let warnings: [String]?
    let entries: [Entry]?
    var messages: [String] {
        Set(warnings ?? entries?.flatMap(\.warnings) ?? []).sorted()
    }
}

enum Exporter {
    static func run(_ arguments: [String]) throws -> Data {
        guard let script = Bundle.main.url(forResource: "exporter", withExtension: "py"),
            let executable = Bundle.main.executableURL
        else {
            throw ExportFailure(message: "The app is missing its exporter. Rebuild it with build.sh.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--native", executable.path] + arguments
        let (data, error) = try runWorker(process)
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExportFailure(message: detail.isEmpty ? "The exporter stopped unexpectedly." : detail)
        }
        return data
    }
}

// A fast sequence of selections should never start a queue of expensive exports.
actor PreviewWorker {
    func render(_ id: Int, settings: PDFSettings) throws -> (Data, JobReport) {
        try Task.checkCancellation()
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Preview.pdf")
        let result = try Exporter.run(["export", "--note", String(id), "--output", file.path] + settings.arguments)
        try Task.checkCancellation()
        return try (Data(contentsOf: file, options: .mappedIfSafe), JSONDecoder().decode(JobReport.self, from: result))
    }
}

@MainActor final class ExportModel: ObservableObject {
    @Published var notes: [NoteItem] = []
    @Published var visible: [NoteItem] = []
    @Published var folders: [FolderItem] = []
    @Published var selected: Int?
    @Published var folderId: Int?
    @Published var sort = "alphabetical"
    @Published var search = ""
    @Published var settings = PDFSettings()
    @Published var loading = true
    @Published var libraryError: String?
    @Published var exportError: String?
    @Published var progress: String?
    @Published var previewError: String?
    @Published var document: PDFDocument?
    @Published var showingFolder = false
    @Published var saved: URL?
    @Published var report: JobReport?
    @Published var generation = 0
    private let previews = PreviewWorker()

    var chosen: NoteItem? { visible.first { $0.id == selected } }
    var folder: FolderItem? { folders.first { $0.id == folderId } }
    var request: PreviewRequest { PreviewRequest(note: selected, settings: settings, generation: generation) }

    func filter() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = notes.filter {
            (folderId == nil || $0.folderId == folderId)
                && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                    || $0.folderPath.localizedCaseInsensitiveContains(query))
        }.sorted {
            if sort == "date-added", $0.created != $1.created {
                return ($0.created ?? .infinity) < ($1.created ?? .infinity)
            }
            let comparison = $0.title.compare($1.title, options: [.numeric, .caseInsensitive, .diacriticInsensitive])
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        if chosen == nil { selected = visible.first?.id }
    }

    func refresh() async {
        loading = true
        libraryError = nil
        defer { loading = false }
        do {
            notes = try await Task.detached {
                try JSONDecoder().decode([NoteItem].self, from: Exporter.run(["list"]))
            }.value
            folders = Dictionary(grouping: notes, by: \.folderId).map { id, group in
                FolderItem(id: id, name: group[0].folder, path: group[0].folderPath, count: group.count)
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            if folder == nil { folderId = nil }
            filter()
            generation += 1
        } catch { libraryError = error.localizedDescription }
    }

    func preview(_ key: PreviewRequest) async {
        guard !loading, progress == nil else { return }
        saved = nil
        showingFolder = false
        report = nil
        document = nil
        previewError = nil
        guard let id = key.note else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            let (data, result) = try await previews.render(id, settings: key.settings)
            guard !Task.isCancelled, request == key, progress == nil, saved == nil else { return }
            guard let pdf = PDFDocument(data: data) else {
                throw ExportFailure(message: "PDFKit could not open this preview.")
            }
            document = pdf
            report = result
        } catch {
            if !Task.isCancelled, request == key, progress == nil, saved == nil {
                previewError = error.localizedDescription
            }
        }
    }

    func export(wholeFolder: Bool) {
        let name: String
        var arguments: [String]
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.prompt = "Export"
        if wholeFolder, let folder {
            name = folder.name
            panel.message =
                "Combine all \(folder.count) notes in \(folder.path) into one PDF, sorted \(sort == "alphabetical" ? "alphabetically" : "oldest first")."
            arguments = ["export-folder", "--folder", String(folder.id), "--sort", sort]
        } else if !wholeFolder, let chosen {
            name = chosen.title
            arguments = ["export", "--note", String(chosen.id)]
        } else {
            return
        }
        let invalid = CharacterSet(charactersIn: "/:\\\n\r")
        let leaf = name.components(separatedBy: invalid).joined(separator: "-")
        panel.nameFieldStringValue = (leaf.isEmpty ? "Notes" : String(leaf.prefix(60))) + ".pdf"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let command = arguments + ["--output", destination.path, "--overwrite"] + settings.arguments
        progress = wholeFolder ? "Combining notes…" : "Exporting PDF…"
        Task {
            defer { progress = nil }
            do {
                let result = try await Task.detached {
                    try JSONDecoder().decode(JobReport.self, from: Exporter.run(command))
                }.value
                document = PDFDocument(url: destination)
                saved = destination
                showingFolder = wholeFolder
                report = result
                previewError = document == nil ? "The PDF was saved, but its preview could not be opened." : nil
            } catch {
                exportError = error.localizedDescription
                if document == nil && previewError == nil { generation += 1 }
            }
        }
    }
}

struct MainView: View {
    @StateObject private var model = ExportModel()

    var body: some View {
        Group {
            if model.loading {
                ProgressView("Loading notes…")
            } else if let error = model.libraryError {
                LibraryIssue(error: error) { Task { await model.refresh() } }
            } else if model.notes.isEmpty {
                ContentUnavailableView {
                    Label("No notes found", systemImage: "note.text")
                } description: {
                    Text("Open Notes to sync your unlocked notes.")
                } actions: {
                    Button("Refresh") { Task { await model.refresh() } }
                }
            } else {
                NavigationSplitView {
                    NoteSidebar(model: model)
                        .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 400)
                } detail: {
                    Workspace(model: model)
                }
                .disabled(model.progress != nil)
                .onChange(of: model.folderId) { model.filter() }
                .onChange(of: model.sort) { model.filter() }
                .onChange(of: model.search) { model.filter() }
                .task(id: model.request) { [key = model.request] in await model.preview(key) }
                .alert(
                    "Export failed",
                    isPresented: Binding(get: { model.exportError != nil }, set: { if !$0 { model.exportError = nil } })
                ) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.exportError ?? "")
                }
            }
        }
        .frame(minWidth: 840, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .task { await model.refresh() }
    }
}

struct LibraryIssue: View {
    let error: String
    let retry: () -> Void
    private var access: Bool { error.hasPrefix("Cannot read Apple Notes") }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: access ? "lock.doc" : "exclamationmark.triangle")
                .font(.system(size: 48, weight: .medium)).foregroundStyle(.orange)
            VStack(spacing: 8) {
                Text(access ? "Allow access to Apple Notes" : "Couldn’t load notes").font(.title2.bold())
                Text(access ? "Enable Ink Notes Exporter in Full Disk Access, then quit and reopen the app." : error)
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 340).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                Button("Retry", action: retry)
                if access {
                    Button("Open Full Disk Access") {
                        NSWorkspace.shared.open(
                            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }.controlSize(.large)
        }.padding(32)
    }
}

struct NoteSidebar: View {
    @ObservedObject var model: ExportModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Folder", selection: $model.folderId) {
                        Text("All folders").tag(Optional<Int>.none)
                        ForEach(model.folders) { folder in
                            Text("\(folder.path) (\(folder.count))").tag(Optional(folder.id))
                        }
                    }.pickerStyle(.inline).labelsHidden()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "folder.fill").foregroundStyle(.orange)
                        Text(model.folder?.name ?? "All folders").fontWeight(.semibold).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                    }
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .help(model.folder?.path ?? "Choose a folder")
                Spacer(minLength: 0)
                Menu {
                    Picker("Sort by", selection: $model.sort) {
                        Text("Alphabetical").tag("alphabetical")
                        Text("Date added, oldest first").tag("date-added")
                    }.pickerStyle(.inline)
                } label: {
                    Label("Sort notes", systemImage: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly)
                .fixedSize().help("Sort notes")
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly).buttonStyle(.plain).keyboardShortcut("r").help("Refresh notes")
            }.padding(.horizontal, 16).padding(.vertical, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search notes or folders", text: $model.search).textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button {
                        model.search = ""
                    } label: {
                        Label("Clear search", systemImage: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(7).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12).padding(.bottom, 8)
            List(model.visible, selection: $model.selected) { note in
                HStack(spacing: 10) {
                    Image(systemName: note.symbol).frame(width: 20)
                        .accessibilityLabel(note.contentDescription).help(note.contentDescription)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(note.title).fontWeight(.medium).lineLimit(1)
                        if model.sort == "date-added", let date = note.created {
                            Text(Date(timeIntervalSinceReferenceDate: date), style: .date)
                                .font(.caption).foregroundStyle(.secondary)
                        } else if model.folderId == nil {
                            Text(note.folderPath).lineLimit(1).truncationMode(.head)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.vertical, 6).tag(note.id)
            }.listStyle(.sidebar)
            if let folder = model.folder {
                Divider()
                Button {
                    model.export(wholeFolder: true)
                } label: {
                    HStack {
                        Label("Export Folder…", systemImage: "doc.on.doc")
                        Spacer()
                        Text(folder.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .help("Combine all \(folder.count) notes in \(folder.path) into one PDF")
                .padding(12)
            }
        }
    }
}

struct Workspace: View {
    @ObservedObject var model: ExportModel
    @ViewState<Bool> private var showOptions = false

    var body: some View {
        VStack(spacing: 0) {
            if model.chosen != nil || model.saved != nil {
                if !model.showingFolder {
                    HStack(spacing: 16) {
                        Picker("Paper size", selection: $model.settings.paper) {
                            Text("Continuous").tag("continuous")
                            Text("A4").tag("a4")
                            Text("Letter").tag("letter")
                        }.pickerStyle(.segmented).labelsHidden().fixedSize().help("PDF page size")
                        Spacer()
                        HStack(spacing: 9) {
                            swatch("Notes dark", "#1C1C1E", Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
                            swatch("Black", "#000000", .black)
                            swatch("Slate", "#171F2A", Color(red: 23 / 255, green: 31 / 255, blue: 42 / 255))
                        }
                        Divider().frame(height: 18)
                        Button {
                            showOptions.toggle()
                        } label: {
                            Label("PDF options", systemImage: "slider.horizontal.3")
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("PDF options")
                        .popover(isPresented: $showOptions) {
                            VStack(alignment: .leading, spacing: 14) {
                                Toggle("Adapt ink and text for dark pages", isOn: $model.settings.adaptInk)
                                Toggle("Title and page numbers", isOn: $model.settings.header)
                            }.toggleStyle(.switch).controlSize(.small).padding(18)
                        }
                    }.padding(.horizontal, 20).frame(height: 48)
                    Divider()
                }
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let error = model.previewError {
                        ContentUnavailableView {
                            Label("Preview unavailable", systemImage: "doc.badge.ellipsis")
                        } description: {
                            Text(error).textSelection(.enabled)
                        } actions: {
                            Button("Retry") { model.generation += 1 }
                        }
                    } else if let document = model.document {
                        PDFCanvas(document: document, report: model.report, saved: model.saved)
                            .id(ObjectIdentifier(document))
                    } else if model.progress == nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Preparing preview")
                    }
                    if let progress = model.progress {
                        ProgressView(progress).padding(24)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            } else if !model.search.isEmpty && model.visible.isEmpty {
                ContentUnavailableView.search(text: model.search)
            } else {
                ContentUnavailableView("Select a note", systemImage: "note.text")
            }
        }
        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(model.saved?.lastPathComponent ?? model.chosen?.title ?? "Ink Notes Exporter")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if model.showingFolder {
                    Button {
                        model.generation += 1
                    } label: {
                        Label("Back to Note", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                    }
                } else {
                    Button {
                        model.export(wholeFolder: false)
                    } label: {
                        Label("Export PDF…", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.chosen == nil || model.progress != nil)
                    .help("Export the selected note")
                }
            }
        }
    }

    private func swatch(_ name: String, _ hex: String, _ color: Color) -> some View {
        let selected = model.settings.background == hex
        return Button {
            model.settings.background = hex
        } label: {
            Circle().fill(color).frame(width: 19, height: 19)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                .overlay {
                    if selected {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    }
                }
                .padding(2)
                .overlay { if selected { Circle().stroke(Color.accentColor, lineWidth: 2) } }
        }.buttonStyle(.plain).help(name).accessibilityLabel("\(name) background")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

final class WidthFittingPDFView: PDFView {
    private var lastWidth: CGFloat = 0
    var fitWidth = true

    override func layout() {
        super.layout()
        guard fitWidth, bounds.width > 40, lastWidth != bounds.width else { return }
        lastWidth = bounds.width
        fit()
    }

    func fit() {
        fitWidth = true
        guard let page = currentPage ?? document?.page(at: 0), bounds.width > 40 else { return }
        let width = page.bounds(for: .mediaBox).width
        guard width > 0 else { return }
        scaleFactor = (bounds.width - 36) / width
    }
}

struct PDFSurface: NSViewRepresentable {
    let pdf: WidthFittingPDFView
    let document: PDFDocument
    func makeNSView(context: Context) -> WidthFittingPDFView {
        pdf.displayMode = .singlePageContinuous
        pdf.backgroundColor = .underPageBackgroundColor
        pdf.pageBreakMargins = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        pdf.document = document
        pdf.fit()
        return pdf
    }
    func updateNSView(_ view: WidthFittingPDFView, context: Context) {}
}

struct PDFCanvas: View {
    let document: PDFDocument
    let report: JobReport?
    let saved: URL?
    @ViewState<WidthFittingPDFView> private var pdf = WidthFittingPDFView()
    @ViewState<Int> private var page = 1
    @ViewState<Bool> private var showWarnings = false

    var body: some View {
        VStack(spacing: 0) {
            PDFSurface(pdf: pdf, document: document)
                .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: pdf)) { _ in
                    if let current = pdf.currentPage { page = document.index(for: current) + 1 }
                }
            Divider()
            HStack(spacing: 14) {
                Text("\(page) / \(document.pageCount)").monospacedDigit()
                    .accessibilityLabel("Page \(page) of \(document.pageCount)")
                if let report {
                    Text(ByteCountFormatter.string(fromByteCount: report.bytes, countStyle: .file)).foregroundStyle(
                        .secondary)
                    if !report.messages.isEmpty {
                        Button {
                            showWarnings.toggle()
                        } label: {
                            Label("Export warnings", systemImage: "exclamationmark.triangle.fill").foregroundStyle(
                                .orange)
                        }
                        .help("Export warnings").popover(isPresented: $showWarnings) {
                            Text(report.messages.joined(separator: "\n")).frame(maxWidth: 320).padding()
                        }
                    }
                }
                Spacer()
                if let saved {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    } label: {
                        Label("Show in Finder", systemImage: "folder").labelStyle(.titleAndIcon)
                    }.help("Show saved PDF in Finder")
                    Divider().frame(height: 14)
                }
                Button {
                    pdf.fitWidth = false
                    pdf.zoomOut(nil)
                } label: {
                    Label("Zoom out", systemImage: "minus.magnifyingglass")
                }.help("Zoom out")
                Button {
                    pdf.fit()
                } label: {
                    Label("Fit width", systemImage: "arrow.left.and.right")
                }.help("Fit width")
                Button {
                    pdf.fitWidth = false
                    pdf.zoomIn(nil)
                } label: {
                    Label("Zoom in", systemImage: "plus.magnifyingglass")
                }.help("Zoom in")
            }
            .font(.callout).buttonStyle(.plain).labelStyle(.iconOnly)
            .padding(.horizontal, 18).frame(height: 36).background(.bar)
        }
    }
}

struct InkExporterApp: App {
    var body: some Scene { WindowGroup { MainView() }.defaultSize(width: 1150, height: 800) }
}

@main struct Program {
    static func main() {
        if CommandLine.arguments.count == 4 && ["--render", "--merge"].contains(CommandLine.arguments[1]) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
                if CommandLine.arguments[1] == "--merge" {
                    let request = try JSONDecoder().decode(MergeRequest.self, from: data)
                    let report = try mergePDFs(request, output: CommandLine.arguments[3])
                    print(String(data: try JSONEncoder().encode(report), encoding: .utf8)!)
                } else {
                    let request = try JSONDecoder().decode(RenderRequest.self, from: data)
                    let report = try renderPDF(request, output: CommandLine.arguments[3])
                    print(String(data: try JSONEncoder().encode(report), encoding: .utf8)!)
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        } else {
            InkExporterApp.main()
        }
    }
}
