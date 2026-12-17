import SwiftUI
import PDFKit
import UniformTypeIdentifiers

struct Rate {
    let value: Double      // target units per 1 quote-currency unit
    let detail: String     // printed on the PDF: what the rate is and when it is from
    let source: String     // shown in the app only
    var doubt: String? = nil   // set when the two sources disagree
}

let currencies = ["USD", "EUR", "GBP", "AED", "AUD", "CAD", "CHF", "CNY", "DKK",
                  "HKD", "JPY", "NOK", "SAR", "SEK", "SGD"]

func utc(_ date: Date, _ format: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_GB")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = format
    return f.string(from: date)
}

/// The mid-market rate shown on XE's public converter page, with its time.
/// XE's server keeps each page for hours, so the address is made unique.
func fetchXE(from: String, to: String) async -> (value: Double, time: Date?)? {
    var request = URLRequest(url: URL(string: "https://www.xe.com/en-gb/currencyconverter/convert/?Amount=1&From=\(from)&To=\(to)&t=\(Int(Date().timeIntervalSince1970))")!)
    request.timeoutInterval = 12
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("HydraCurrencyConverter/1.0", forHTTPHeaderField: "User-Agent")
    guard let (data, _) = try? await URLSession.shared.data(for: request),
          let page = String(data: data, encoding: .utf8),
          let found = page.range(of: "1 \(from) = [0-9.]+ \(to)", options: .regularExpression),
          let value = Double(page[found].split(separator: " ")[3]), value > 0
    else { return nil }
    var time: Date?
    if let clock = page.range(of: "[0-9]{2}:[0-9]{2} UTC", options: .regularExpression) {
        let parts = page[clock].prefix(5).split(separator: ":").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        time = calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: Date())
    }
    return (value, time)
}

/// Live mid-market rate, falling back to the European Central Bank's daily rate.
func fetchRate(from: String, to: String) async throws -> Rate {
    func json(_ address: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: address)!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw URLError(.cannotParseResponse) }
        return object
    }
    if let root = try? await json("https://query1.finance.yahoo.com/v8/finance/chart/\(from)\(to)=X?interval=1d&range=1d"),
       let chart = root["chart"] as? [String: Any],
       let result = (chart["result"] as? [[String: Any]])?.first,
       let meta = result["meta"] as? [String: Any],
       let price = meta["regularMarketPrice"] as? Double, price > 0,
       let time = meta["regularMarketTime"] as? Double {
        let date = Date(timeIntervalSince1970: time)
        var rate = Rate(value: price,
                        detail: "Mid-market rate at \(utc(date, "HH:mm")) UTC, \(utc(date, "d MMM yyyy"))",
                        source: "Live, Yahoo Finance")
        // Compare with XE's converter page, and with the European Central Bank
        // as well so there is still a check if XE can't be read.
        var notes: [String] = []
        if let xe = await fetchXE(from: from, to: to) {
            let gap = abs(price / xe.value - 1) * 100
            let age = xe.time.map { abs(date.timeIntervalSince($0)) } ?? .infinity
            let at = xe.time.map { " at \(utc($0, "HH:mm")) UTC" } ?? ""
            if age < 3600 {
                notes.append("XE \(String(format: "%.4f", xe.value))\(at), \(String(format: "%.2f", gap))% apart")
                if gap > 0.25 {
                    rate.doubt = "Yahoo and XE differ by \(String(format: "%.2f", gap))%. Press Refresh rate, or check before sending."
                }
            } else {
                notes.append("XE \(String(format: "%.4f", xe.value))\(at) (older, not a like-for-like check)")
            }
        } else {
            notes.append("XE couldn't be read")
        }
        if let ecb = try? await json("https://api.frankfurter.dev/v1/latest?base=\(from)&symbols=\(to)"),
           let official = (ecb["rates"] as? [String: Double])?[to], official > 0 {
            notes.append("ECB daily \(String(format: "%.4f", official))")
            if abs(price / official - 1) > 0.015 {
                rate.doubt = "The live rate is more than 1.5% from the European Central Bank's. Check it before sending."
            }
        }
        rate = Rate(value: price, detail: rate.detail,
                    source: (["Live, Yahoo Finance"] + notes).joined(separator: "  ·  "), doubt: rate.doubt)
        return rate
    }
    let root = try await json("https://api.frankfurter.dev/v1/latest?base=\(from)&symbols=\(to)")
    guard let price = (root["rates"] as? [String: Double])?[to], let day = root["date"] as? String
    else { throw URLError(.cannotParseResponse) }
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.timeZone = TimeZone(identifier: "UTC")
    parser.dateFormat = "yyyy-MM-dd"
    let shown = parser.date(from: day).map { utc($0, "d MMM yyyy") } ?? day
    return Rate(value: price, detail: "ECB reference rate of \(shown)",
                source: "Daily ECB rate (live feed unavailable)")
}

@MainActor
final class Model: ObservableObject {
    static let shared = Model()

    @Published var update: Release?        // set when a newer version is out
    @Published var updating = false
    @Published var updateProblem: String?
    @Published var input: URL?
    @Published var original: PDFDocument?
    @Published var preview: PDFDocument?   // the new version; nil until it is ready
    @Published var dropping = false
    @Published var target = UserDefaults.standard.string(forKey: "target") ?? "USD" {
        didSet { UserDefaults.standard.set(target, forKey: "target"); refresh() }
    }
    @Published var items = Model.saved("items", true) { didSet { store("items", items) } }
    @Published var sections = Model.saved("sections", true) { didSet { store("sections", sections) } }
    @Published var summary = Model.saved("summary", true) { didSet { store("summary", summary) } }
    @Published var removeTax = Model.saved("removeTax", false) { didSet { store("removeTax", removeTax) } }
    @Published var useManual = false { didSet { convert() } }
    @Published var manualText = ""
    @Published var rate: Rate?
    @Published var quoteCurrency = "GBP"
    @Published var busy = false
    @Published var error: String?
    @Published var warnings: [String] = []
    @Published var placed = 0
    @Published var saved: URL?

    static func saved(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    private func store(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        convert()
    }

    var nothingSelected: Bool { !(items || sections || summary || removeTax) }

    private var output: URL?
    private var job = 0

    func open(_ url: URL) {
        guard url.pathExtension.lowercased() == "pdf" else { return fail("Please choose a PDF.") }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size == 0 {
            return fail("This file is empty on this Mac. If it is online-only in Dropbox, right-click it in Finder, choose \"Make available offline\", then try again.")
        }
        guard let doc = PDFDocument(url: url) else { return fail("That PDF could not be read.") }
        let text = doc.string ?? ""
        let found = [("GBP", "£"), ("EUR", "€"), ("USD", "$")]
            .map { code, symbol in (code, text.components(separatedBy: symbol).count - 1) }
            .max { $0.1 < $1.1 }!
        quoteCurrency = found.1 > 0 ? found.0 : "GBP"
        input = url
        original = doc
        preview = nil
        refresh()
    }

    private func fail(_ message: String) {
        input = nil; original = nil; preview = nil; output = nil; warnings = []; placed = 0
        error = message
    }

    /// Fetch a fresh rate, then rebuild the preview.
    func refresh() {
        guard input != nil else { return }
        job += 1
        let ticket = job
        rate = nil; output = nil; preview = nil; saved = nil; error = nil; warnings = []
        if target == quoteCurrency {
            error = "This quote is already in \(target). Choose a different currency."
            return
        }
        busy = true
        Task {
            do {
                let fresh = try await fetchRate(from: quoteCurrency, to: target)
                guard ticket == job else { return }
                rate = fresh
                convert()
            } catch {
                guard ticket == job else { return }
                busy = false
                if useManual { convert() } else {
                    self.error = "Couldn't get a live rate. Check your internet connection and press Refresh, or enter a rate by hand."
                }
            }
        }
    }

    func convert() {
        guard let input, target != quoteCurrency else { return }
        let value: Double
        let detail: String
        if useManual {
            guard let typed = Double(manualText.replacingOccurrences(of: ",", with: ".")), typed > 0 else {
                output = nil; busy = false; preview = nil
                return
            }
            value = typed
            detail = "Rate entered manually on \(utc(Date(), "d MMM yyyy"))"
        } else {
            guard let rate else { busy = false; return }
            value = rate.value
            detail = rate.detail
        }
        job += 1
        let ticket = job
        busy = true; error = nil; saved = nil; output = nil
        if nothingSelected {
            busy = false; preview = nil; warnings = []
            error = "Turn on at least one of the amounts at the top."
            return
        }

        let format = NumberFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.minimumIntegerDigits = 1
        format.minimumFractionDigits = 4
        format.maximumFractionDigits = 6
        let rateText = format.string(from: NSNumber(value: value))!

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".pdf")
        var arguments = [input.path, out.path, "--currency", target, "--rate", rateText,
                         "--note", "1.00 \(quoteCurrency) = \(rateText) \(target)",
                         "--note", detail]
        if !items { arguments.append("--no-items") }
        if !sections { arguments.append("--no-sections") }
        if !summary { arguments += ["--no-summary", "--no-total"] }
        if removeTax { arguments.append("--no-tax") }

        let engine = Bundle.main.resourceURL!.appendingPathComponent("engine/engine")
        Task.detached {
            let process = Process()
            process.executableURL = engine
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            var reply: [String: Any] = [:]
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                reply = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            } catch {
                reply = ["error": error.localizedDescription]
            }
            let result = reply
            await MainActor.run {
                guard ticket == self.job else { return }
                self.busy = false
                if let count = result["placed"] as? Int {
                    self.placed = count
                    self.warnings = result["warnings"] as? [String] ?? []
                    self.output = out
                    self.preview = PDFDocument(url: out)
                } else {
                    self.error = result["error"] as? String ?? "The PDF could not be converted."
                }
            }
        }
    }

    func installUpdate(_ release: Release) {
        updating = true
        updateProblem = nil
        Task {
            do {
                try await Task.detached { try await install(release) }.value
                relaunch()
            } catch {
                updating = false
                updateProblem = error.localizedDescription
            }
        }
    }

    func clear() {
        job += 1
        input = nil; original = nil; preview = nil; output = nil; saved = nil
        warnings = []; error = nil; busy = false; rate = nil
    }

    var canSave: Bool { output != nil && !busy }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func save() {
        guard let output, let input else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = input.deletingLastPathComponent()
        panel.nameFieldStringValue = input.deletingPathExtension().lastPathComponent + " - \(target).pdf"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        if destination.standardizedFileURL == input.standardizedFileURL {
            error = "Choose a different name, so the original quote is kept."
            return
        }
        do {
            try Data(contentsOf: output).write(to: destination, options: .atomic)
            saved = destination
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Original on the left, new version on the right, scrolling together.
struct Comparison: NSViewRepresentable {
    let original: PDFDocument
    let updated: PDFDocument?
    let currency: String

    final class Panes: NSStackView {
        let left = PDFView()
        let right = PDFView()
        let rightTitle = NSTextField(labelWithString: "")
        private var observers: [NSObjectProtocol] = []
        private var syncing = false

        func setUp() {
            orientation = .horizontal
            distribution = .fillEqually
            spacing = 1
            for (title, view) in [(NSTextField(labelWithString: "Original"), left), (rightTitle, right)] {
                title.font = .boldSystemFont(ofSize: 13)
                view.autoScales = true
                view.backgroundColor = Theme.bgNS
                title.textColor = .secondaryLabelColor
                view.setContentHuggingPriority(.defaultLow, for: .vertical)
                let column = NSStackView(views: [title, view])
                column.orientation = .vertical
                column.spacing = 6
                column.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
                addArrangedSubview(column)
                view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            }
        }

        private func scroller(_ view: NSView) -> NSScrollView? {
            if let found = view as? NSScrollView { return found }
            return view.subviews.lazy.compactMap { self.scroller($0) }.first
        }

        /// PDFView builds its scroll view only once it has a document.
        func link() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let a = scroller(left), let b = scroller(right) else { return }
            for (from, to) in [(a, b), (b, a)] {
                from.contentView.postsBoundsChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: from.contentView, queue: nil
                ) { [weak self, weak from, weak to] _ in
                    guard let self, let from, let to, !self.syncing else { return }
                    self.syncing = true
                    to.contentView.scroll(to: from.contentView.bounds.origin)
                    to.reflectScrolledClipView(to.contentView)
                    self.syncing = false
                })
            }
        }
    }

    func makeNSView(context: Context) -> Panes {
        let panes = Panes()
        panes.setUp()
        return panes
    }

    func updateNSView(_ panes: Panes, context: Context) {
        var changed = false
        if panes.left.document !== original { panes.left.document = original; changed = true }
        if panes.right.document !== updated { panes.right.document = updated; changed = true }
        panes.rightTitle.stringValue = updated == nil ? "New version" : "New version (\(currency) added)"
        // Let drops reach the window rather than the PDF views.
        panes.left.unregisterDraggedTypes()
        panes.right.unregisterDraggedTypes()
        if changed { DispatchQueue.main.async { panes.link() } }
    }
}

// The Hydra Dashboard's colours and shapes, in light and dark.
enum Theme {
    static func pair(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }
    static let bgNS = pair(0xf2f2f7, 0x000000)
    static let bg = Color(nsColor: bgNS)
    static let card = Color(nsColor: pair(0xffffff, 0x1c1c1e))
    static let fill = Color(nsColor: pair(0xe5e5ea, 0x2c2c2e))
    static let ink = Color(nsColor: pair(0x000000, 0xffffff))

    static let logo: NSImage = {
        let image = Bundle.main.url(forResource: "hydra-logo", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) } ?? NSImage()
        image.isTemplate = true
        return image
    }()

    static func registerFont() {
        if let url = Bundle.main.url(forResource: "nimbus-sans", withExtension: "otf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

/// The black capsule button (or its quiet grey partner).
struct Pill: ButtonStyle {
    var quiet = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 32)
            .background(Capsule().fill(quiet ? Theme.fill : Theme.ink))
            .foregroundStyle(quiet ? Theme.ink : Theme.card)
            .opacity(!enabled ? 0.3 : configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

extension View {
    func card(_ radius: CGFloat = 14) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.card))
    }
}

/// Where new versions are published.
let updateRepo = "Tshack-hydra/hydra-currency-converter"
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

struct Release {
    let version: String
    let download: URL
}

/// Asks GitHub for the latest release and returns it if it is newer than this
/// copy. Nothing about the quotes is sent. Quiet if GitHub can't be reached.
func newerRelease() async -> Release? {
    var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(updateRepo)/releases/latest")!)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 10
    request.setValue("HydraCurrencyConverter/\(appVersion)", forHTTPHeaderField: "User-Agent")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tag = release["tag_name"] as? String,
          let assets = release["assets"] as? [[String: Any]],
          let address = assets.compactMap({ $0["browser_download_url"] as? String })
              .first(where: { $0.hasSuffix(".zip") }),
          // Only ever install from this project's own releases.
          address.hasPrefix("https://github.com/\(updateRepo)/releases/download/"),
          let download = URL(string: address)
    else { return nil }
    let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    guard version.compare(appVersion, options: .numeric) == .orderedDescending else { return nil }
    return Release(version: version, download: download)
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw UpdateError("The download was damaged.") }
}

/// Downloads a release, swaps it in where this app is, removes the old copy
/// and opens the new one. The old copy is put back if anything fails.
func install(_ release: Release) async throws {
    let files = FileManager.default
    let current = Bundle.main.bundleURL
    let folder = current.deletingLastPathComponent()
    if current.path.contains("/AppTranslocation/") || !files.isWritableFile(atPath: folder.path) {
        throw UpdateError("Move the app into your Applications folder, open it from there, then update.")
    }
    let (archive, response) = try await URLSession.shared.download(from: release.download)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw UpdateError("The new version couldn't be downloaded.")
    }
    let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                             appropriateFor: current, create: true)
    defer { try? files.removeItem(at: work) }
    try run("/usr/bin/ditto", ["-x", "-k", archive.path, work.path])

    let fresh = work.appendingPathComponent("Hydra Currency Converter.app")
    // Check it is this app, complete, and actually the newer version.
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path])
    let info = NSDictionary(contentsOf: fresh.appendingPathComponent("Contents/Info.plist"))
    guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
          info?["CFBundleShortVersionString"] as? String == release.version
    else { throw UpdateError("The download wasn't the expected app.") }

    let old = work.appendingPathComponent("old.app")
    try files.moveItem(at: current, to: old)
    do {
        try files.moveItem(at: fresh, to: current)
    } catch {
        try? files.moveItem(at: old, to: current)
        throw error
    }
}

/// Opens the app again once this copy has quit.
@MainActor
func relaunch() {
    let waiter = Process()
    waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
    waiter.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"",
                        "relaunch", String(ProcessInfo.processInfo.processIdentifier),
                        Bundle.main.bundlePath]
    try? waiter.run()
    NSApp.terminate(nil)
}

/// The update pop-up, drawn inside the window.
struct UpdateCard: View {
    @ObservedObject var model: Model
    let release: Release

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 12) {
                Image(nsImage: Theme.logo).resizable().scaledToFit().frame(height: 22)
                    .foregroundStyle(Theme.ink)
                Text("Update available").font(.system(size: 20, weight: .bold))
                Text("Version \(release.version) is out. You have \(appVersion).")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                if let problem = model.updateProblem {
                    Text(problem).font(.system(size: 13)).foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                if model.updating {
                    ProgressView("Downloading and installing…").padding(.top, 4)
                } else {
                    HStack(spacing: 10) {
                        Button("Later") { model.update = nil }.buttonStyle(Pill(quiet: true))
                        Button("Download Update") { model.installUpdate(release) }.buttonStyle(Pill())
                    }.padding(.top, 4)
                }
            }
            .padding(24)
            .frame(width: 360)
            .card(18)
            .shadow(radius: 24)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model = Model.shared

    var body: some View {
        VStack(spacing: 12) {
            header
            help
            VStack(spacing: 0) {
                controls.padding(.horizontal, 16).padding(.vertical, 10)
                Divider().padding(.leading, 16)
                amounts.padding(.horizontal, 16).padding(.vertical, 10)
            }.card()
            ZStack {
                if let original = model.original {
                    Comparison(original: original, updated: model.preview, currency: model.target)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    dropBox
                }
                if model.busy { ProgressView().padding(20).background(.regularMaterial).cornerRadius(12) }
            }
            HStack(spacing: 16) {
                status
                Button("Export new PDF…") { model.save() }
                    .buttonStyle(Pill())
                    .keyboardShortcut("s")
                    .disabled(!model.canSave)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .card()
        }
        .padding([.horizontal, .bottom], 16)
        .overlay(alignment: .topLeading) {
            Text("v\(appVersion)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 16)
                .padding(.top, 6)
        }
        .overlay {
            if let release = model.update { UpdateCard(model: model, release: release) }
        }
        .task { model.update = await newerRelease() }
        .frame(minWidth: 1000, minHeight: 720)
        .background(Theme.bg.ignoresSafeArea())
        .onDrop(of: [.fileURL], isTargeted: $model.dropping) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.open(url) } }
            }
            return true
        }
    }

    var header: some View {
        VStack(spacing: 8) {
            Image(nsImage: Theme.logo)
                .resizable().scaledToFit()
                .frame(height: 34)
                .accessibilityLabel("Hydra")
            Text("CURRENCY CONVERTER")
                .font(.custom("Nimbus Sans", size: 13))
                .tracking(3)
        }
        .foregroundStyle(Theme.ink)
        .padding(.top, 2)
    }

    var help: some View {
        VStack(spacing: 3) {
            Text("Drop in a Hydra quote PDF, pick a currency, tick what you need, compare the two versions, then press Export new PDF.")
            Text("**Remove tax totals** takes off the Tax total and Charge and tax total rows  ·  **Item total** converts each line  ·  **Section total** converts each “Total for” line  ·  **Final total** converts the bottom block and adds a currency Total line")
            Text("**Manual rate** lets you type your own exchange rate instead of the live one.")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
    }

    var dropBox: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.doc").font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop a Hydra quote here").font(.system(size: 20, weight: .bold))
            Text("PDF exports only").font(.system(size: 13)).foregroundStyle(.secondary)
            Button("Choose a file…") { model.choose() }.buttonStyle(Pill())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .card(18)
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Theme.ink, lineWidth: 2)
            .opacity(model.dropping ? 1 : 0))
    }

    var controls: some View {
        HStack(spacing: 14) {
            Picker("Add prices in", selection: $model.target) {
                ForEach(currencies, id: \.self) { Text($0) }
            }.frame(width: 190)
            Toggle("Manual rate", isOn: $model.useManual)
            if model.useManual {
                TextField("1 \(model.quoteCurrency) = ?", text: $model.manualText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .onSubmit { model.convert() }
                Button("Apply") { model.convert() }.buttonStyle(Pill(quiet: true))
            }
            Spacer()
            Button("New quote") { model.clear() }.buttonStyle(Pill(quiet: true)).disabled(model.input == nil)
            Button("Refresh rate") { model.refresh() }.buttonStyle(Pill(quiet: true)).disabled(model.input == nil)
        }
    }

    var amounts: some View {
        HStack(spacing: 22) {
            Toggle("Remove tax totals", isOn: $model.removeTax)
            Divider().frame(height: 16)
            Text("Add exchanged amounts to").font(.system(size: 13, weight: .semibold))
            Toggle("Item total", isOn: $model.items)
            Toggle("Section total", isOn: $model.sections)
            Toggle("Final total", isOn: $model.summary)
            Spacer()
        }
        .toggleStyle(.checkbox)
    }

    var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = model.error {
                Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
            ForEach(model.warnings, id: \.self) {
                Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if !model.useManual, let doubt = model.rate?.doubt {
                Label(doubt, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if model.useManual {
                Text("Using your own rate.")
            } else if let rate = model.rate {
                Text("1 \(model.quoteCurrency) = \(String(format: "%.4f", rate.value)) \(model.target)  ·  \(rate.detail)")
                Text(rate.source).foregroundStyle(.secondary)
            } else if model.input == nil && model.error == nil {
                Text("Live rates are fetched when you add a quote.").foregroundStyle(.secondary)
            }
            if let saved = model.saved {
                HStack {
                    Text("Saved \(saved.lastPathComponent)")
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                        .buttonStyle(.link)
                }
            } else if model.canSave {
                Text("\(model.placed) amounts added. Compare the two versions, then export.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { Task { @MainActor in Model.shared.open(url) } }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct CurrencyConverterApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    init() { Theme.registerFont() }
    var body: some Scene {
        Window("Hydra Currency Converter", id: "main") { ContentView() }
            .windowStyle(.hiddenTitleBar)
    }
}
