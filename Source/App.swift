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
    let label: String

    static func makeList(_ notes: [NoteItem]) -> [FolderItem] {
        let groups = Dictionary(grouping: notes, by: \.folderId)
        let names = Dictionary(grouping: groups.values.map { $0[0] }, by: { $0.folder.lowercased() })
        let roots = Set(groups.values.compactMap { group -> String? in
            let note = group[0]
            return note.folderPath == note.folder ? nil : note.folderPath.components(separatedBy: " / ").first
        })
        return groups.map { id, group in
            let note = group[0]
            let path = note.folderPath
            var label = path
            // A shared account is redundant. Preserve nested breadcrumbs and
            // enough context to distinguish identical names across accounts.
            if roots.count == 1, let root = roots.first, path.hasPrefix(root + " / "), path != note.folder {
                label = String(path.dropFirst(root.count + 3))
            } else if roots.count > 1, names[note.folder.lowercased()]?.count == 1 {
                label = note.folder
            }
            return FolderItem(id: id, name: note.folder, path: path, count: group.count, label: label)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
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
    let folder: Int?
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
    private(set) var folderLabels: [Int: String] = [:]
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
    var request: PreviewRequest { PreviewRequest(note: selected, folder: folderId, settings: settings, generation: generation) }

    func stepFolder(_ delta: Int) {
        // All folders occupies index zero.
        let current = folders.firstIndex { $0.id == folderId }.map { $0 + 1 } ?? 0
        let next = min(folders.count, max(0, current + delta))
        folderId = next == 0 ? nil : folders[next - 1].id
    }

    func stepNote(_ delta: Int) {
        guard !visible.isEmpty else { return }
        let current = visible.firstIndex { $0.id == selected } ?? (delta > 0 ? -1 : visible.count)
        selected = visible[min(visible.count - 1, max(0, current + delta))].id
    }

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
            folders = FolderItem.makeList(notes)
            folderLabels = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.label) })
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
                Text(access ? "Enable InkPort in Full Disk Access, then quit and reopen the app." : error)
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

// The arrow handlers live on this control and its popover. The note list,
// search field and PDF view keep their own native keyboard behavior.
struct FolderMenu: View {
    @ObservedObject var model: ExportModel
    @Binding var open: Bool
    @FocusState private var browsing: Bool
    @ViewState<Int?> private var hoveredRow: Int? = nil

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 7) {
                Image(systemName: "folder.fill").foregroundStyle(.orange)
                Text(model.folder?.label ?? "All folders").fontWeight(.semibold)
                    .lineLimit(1).truncationMode(.head)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.folder?.path ?? "Choose a folder")
        .accessibilityLabel("Folder")
        .accessibilityValue(model.folder?.path ?? "All folders")
        .focusable()
        .onKeyPress(.upArrow) { model.stepFolder(-1); return .handled }
        .onKeyPress(.downArrow) { model.stepFolder(1); return .handled }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        row(nil)
                        Divider().padding(.vertical, 4).padding(.horizontal, 8)
                        ForEach(model.folders) { folder in row(folder) }
                    }.padding(6)
                }
                .frame(width: 258, height: min(348, CGFloat(model.folders.count + 1) * 30 + 22))
                .focusable().focusEffectDisabled().focused($browsing)
                .onAppear {
                    browsing = true
                    proxy.scrollTo(model.folderId ?? 0, anchor: .center)
                }
                .onChange(of: model.folderId) { proxy.scrollTo(model.folderId ?? 0) }
                .onKeyPress(.upArrow) { model.stepFolder(-1); return .handled }
                .onKeyPress(.downArrow) { model.stepFolder(1); return .handled }
                .onKeyPress(.return) { open = false; return .handled }
                .onKeyPress(.escape) { open = false; return .handled }
            }
        }
    }

    private func row(_ folder: FolderItem?) -> some View {
        let selected = model.folderId == folder?.id
        let rowID = folder?.id ?? 0
        let highlight = selected ? Color.accentColor.opacity(0.17) :
            (hoveredRow == rowID ? Color.primary.opacity(0.07) : .clear)
        return Button {
            model.folderId = folder?.id
            open = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.caption.bold()).opacity(selected ? 1 : 0)
                Text(folder?.label ?? "All folders").lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                if let folder { Text(folder.count.formatted()).monospacedDigit().foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 9).frame(height: 29)
            .background(highlight, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false).id(rowID)
        .onHover { inside in
            if inside { hoveredRow = rowID }
            else if hoveredRow == rowID { hoveredRow = nil }
        }
        .help(folder?.path ?? "All folders")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct NoteSidebar: View {
    @ObservedObject var model: ExportModel
    @ViewState<Bool> private var folderMenuOpen = false
    @FocusState private var notesFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                FolderMenu(model: model, open: $folderMenuOpen)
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
            ScrollViewReader { proxy in
                List(model.visible, selection: $model.selected) { note in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(note.title).fontWeight(.medium).lineLimit(1)
                        if model.sort == "date-added", let date = note.created {
                            Text(Date(timeIntervalSinceReferenceDate: date), style: .date)
                                .font(.caption).foregroundStyle(.secondary)
                        } else if model.folderId == nil {
                            Text(model.folderLabels[note.folderId] ?? note.folder).lineLimit(1)
                                .truncationMode(.head).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle()).tag(note.id).id(note.id)
                    .help(note.folderPath + " · " + note.contentDescription)
                    .accessibilityHint(note.contentDescription)
                }.listStyle(.sidebar)
                .focused($notesFocused)
                .onAppear { notesFocused = true }
                .onChange(of: folderMenuOpen) {
                    if !folderMenuOpen { notesFocused = true }
                }
                .onKeyPress(.upArrow) { model.stepNote(-1); return .handled }
                .onKeyPress(.downArrow) { model.stepNote(1); return .handled }
                .onChange(of: model.selected) {
                    if let id = model.selected { proxy.scrollTo(id) }
                }
            }
            if let folder = model.folder {
                Divider()
                Button {
                    model.export(wholeFolder: true)
                } label: {
                    HStack {
                        Label("Export Folder", systemImage: "doc.on.doc")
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
                            swatch("White", "#FFFFFF", .white)
                        }
                        Divider().frame(height: 18)
                        Button {
                            showOptions.toggle()
                        } label: {
                            Label("PDF options", systemImage: "slider.horizontal.3")
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("PDF options")
                        .popover(isPresented: $showOptions) {
                            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 14) {
                                option("Adapt ink and text colors", isOn: $model.settings.adaptInk)
                                option("Title and page numbers", isOn: $model.settings.header)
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
        .navigationTitle(model.saved?.lastPathComponent ?? model.chosen?.title ?? "InkPort")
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
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.up")
                            Text("Export PDF").lineLimit(1)
                        }.fixedSize().frame(minWidth: 104, alignment: .center)
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.chosen == nil || model.progress != nil)
                    .help("Export the selected note")
                }
            }
        }
    }

    private func option(_ title: String, isOn: Binding<Bool>) -> some View {
        GridRow {
            Text(title)
            Toggle(title, isOn: isOn).labelsHidden()
        }
    }

    private func swatch(_ name: String, _ hex: String, _ color: Color) -> some View {
        let selected = model.settings.background == hex
        return Button {
            model.settings.background = hex
        } label: {
            Circle().fill(color).frame(width: 19, height: 19)
                .overlay(Circle().stroke((hex == "#FFFFFF" ? Color.black : .white).opacity(0.25), lineWidth: 1))
                .overlay {
                    if selected {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(hex == "#FFFFFF" ? Color.black : .white)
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

struct InkPortApp: App {
    var body: some Scene { WindowGroup { MainView() }.defaultSize(width: 1150, height: 800) }
}

@main struct Program {
    static func main() {
        if CommandLine.arguments.count == 4 && ["--render", "--merge", "--render-batch"].contains(CommandLine.arguments[1]) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
                if CommandLine.arguments[1] == "--render-batch" {
                    let request = try JSONDecoder().decode(BatchRequest.self, from: data)
                    let report = try renderBatch(request, output: CommandLine.arguments[3])
                    print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
                } else if CommandLine.arguments[1] == "--merge" {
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
            InkPortApp.main()
        }
    }
}
