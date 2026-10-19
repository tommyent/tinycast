import AppKit

@MainActor
final class ClipboardManager {
    /// Marker we attach to the pasteboard when *we* write to it, so polling ignores our own pastes.
    static let internalType = NSPasteboard.PasteboardType("com.tinycast.internal")

    /// Markers put on secret copies by password managers, browsers and the OS.
    static let sensitiveTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"),
        .init("org.nspasteboard.TransientType"),
        .init("com.apple.is-sensitive")
    ]

    /// Clop's mark on its own output; Clop skips any board that carries it.
    static let clopOptimisedType = NSPasteboard.PasteboardType("clop.optimisation.status")

    /// The writer's bundle ID, per nspasteboard.org; an empty string means it doesn't know.
    static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

    static func isClopRewrite(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.string(forType: clopOptimisedType) == "true"
    }

    private let store: ClipboardStore
    private let settings: AppSettings
    private var timer: Timer?
    private var sessionTokens: [NotificationToken] = []
    private var lastChangeCount = 0
    private var lastTinycastChangeCount: Int?
    private var isCapturing = false
    private var isCapturePaused = false

    init(store: ClipboardStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
    }

    // Isolated so teardown can touch the main-actor timer; the poll block is already weak.
    isolated deinit {
        timer?.invalidate()
    }

    func start() {
        guard !isCapturing else { return }
        isCapturing = true
        installSessionObservers()
        startPolling()
    }

    func stop() {
        isCapturing = false
        sessionTokens = []
        stopPolling()
    }

    // Fast user switching: another session's clipboard isn't ours, so stop waking up for it.
    private func installSessionObservers() {
        guard sessionTokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        sessionTokens = [
            NotificationToken(
                center.addObserver(
                    forName: NSWorkspace.sessionDidResignActiveNotification, object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stopPolling() }
                }, center: center),
            NotificationToken(
                center.addObserver(
                    forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.startPolling() }
                }, center: center)
        ]
    }

    // Re-baselining first is what stops a clip made in another session reading as new on resume.
    private func startPolling() {
        guard isCapturing, timer == nil else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    // Drain first: the real copy must reach history before we overwrite the pasteboard.
    func prepareForTinycastPasteboardMutation() {
        guard isCapturing else { return }
        poll()
    }

    /// For a ⌘C Tinycast sends itself, whose copy is read and restored but never recorded.
    func pauseCapture() {
        prepareForTinycastPasteboardMutation()
        isCapturePaused = true
    }

    func resumeCapture() {
        isCapturePaused = false
    }

    // Load-bearing: a mismatched count means a foreign write the next poll must still see.
    func synchronizeAfterTinycastPasteboardMutation(changeCount: Int) {
        lastTinycastChangeCount = changeCount
        guard NSPasteboard.general.changeCount == changeCount else { return }
        lastChangeCount = changeCount
    }

    /// A Finder select-all must not insert ten thousand rows on one poll tick.
    nonisolated static let maxCapturedFiles = 32

    /// Reclaimable roots, without the `/private` that `resolvingSymlinksInPath` strips.
    nonisolated static let volatileRoots = [
        "/tmp/", "/var/tmp/", "/var/folders/", NSHomeDirectory() + "/Library/Caches/"
    ]

    /// Another app's container is closed to us, so a copy it stages there beside pixels is scratch.
    nonisolated static func volatileRoots(
        on pasteboard: NSPasteboard, copiedFrom bundleID: String?,
        containers: String = NSHomeDirectory() + "/Library/Containers/",
        roots: [String] = volatileRoots
    ) -> [String] {
        guard let bundleID, pasteboard.availableType(from: [.png, .tiff]) != nil else { return roots }
        return roots + [containers + bundleID + "/"]
    }

    /// Both parameters are injected environment facts, so a harness can drive its own scratch.
    nonisolated static func fileURLs(
        on pasteboard: NSPasteboard, volatileRoots roots: [String] = volatileRoots
    ) -> [String]? {
        let durable = PasteboardFiles.urls(on: pasteboard, limit: maxCapturedFiles) {
            isDurable($0, roots: roots)
        }
        // Nil rather than empty, so a copied `http` URL falls through and stays a link.
        guard !durable.isEmpty else { return nil }
        // Reversed on insert, so the first file copied ends up leading the history.
        return durable.map(\.standardizedFileURL.path).reversed()
    }

    /// An app that stages a temp file beside better inline content must keep the inline content.
    nonisolated private static func isDurable(_ url: URL, roots: [String]) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var path = url.resolvingSymlinksInPath().path
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        return !roots.contains { path.hasPrefix($0) }
    }

    private func poll() {
        let pb = NSPasteboard.general
        guard !isCapturePaused, pb.changeCount != lastChangeCount else { return }
        capture(pb, frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, at: Date())
    }

    /// One board read, with focus and the clock injected so a harness can drive a private board.
    func capture(_ pb: NSPasteboard, frontmost: String?, at now: Date) {
        let change = PasteboardChange(count: pb.changeCount, at: now)
        lastChangeCount = change.count

        if pb.types?.contains(Self.internalType) == true {
            lastTinycastChangeCount = change.count
            return
        }

        // Never record secrets: skip copies tagged sensitive by any of the marker owners.
        if let types = pb.types, !Set(types).isDisjoint(with: Self.sensitiveTypes) { return }

        let isClopRewrite = Self.isClopRewrite(pb)
        // Only image pastes carry Clop's mark; Clop can still optimise a pasted file or a restore.
        if isClopRewrite, let own = lastTinycastChangeCount, change.count == own + 1 { return }

        // A writer's own tag outranks focus, which can belong to another app by the time we poll.
        let sourceBundleID = Self.source(on: pb) ?? frontmost
        if let sourceBundleID, settings.clipboardDisabledApps.contains(sourceBundleID) { return }

        // Clop can put a path into its cache beside the optimised bytes; the bytes are the copy.
        let keepsImage = isClopRewrite && pb.availableType(from: [.png, .tiff]) != nil

        // Ahead of the text branch: Finder puts the file's *name* on `.string` beside its URL.
        let roots = Self.volatileRoots(on: pb, copiedFrom: sourceBundleID)
        if !keepsImage, let paths = Self.fileURLs(on: pb, volatileRoots: roots) {
            store.addFiles(paths, sourceBundleID: sourceBundleID, change: change)
            return
        }

        if !keepsImage, let text = pb.string(forType: .string),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            guard text.count <= ClipboardStore.maxTextLength else { return }
            store.addText(text, sourceBundleID: sourceBundleID, change: change)
            return
        }

        if let type = pb.availableType(from: [.png, .tiff]), let data = pb.data(forType: type) {
            let isPNG = type == .png
            let store = store
            let capture = store.captureGeneration
            // A big TIFF→PNG re-encode can take 100ms+, so keep the poll off that path.
            Task.detached(priority: .utility) {
                let png =
                    isPNG
                    ? data
                    : NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
                guard let png else { return }
                await store.addImage(
                    png, sourceBundleID: sourceBundleID, capture: capture,
                    change: change, rewrite: isClopRewrite)
            }
            return
        }

        guard let text = Self.plainText(fromRichTextOn: pb),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            text.count <= ClipboardStore.maxTextLength
        else { return }
        store.addText(text, sourceBundleID: sourceBundleID, change: change)
    }

    private static let maxImportedHTMLBytes = 256 * 1024

    static func plainText(fromRichTextOn pasteboard: NSPasteboard) -> String? {
        if let rtf = pasteboard.data(forType: .rtf) {
            return NSAttributedString(rtf: rtf, documentAttributes: nil)?.string
        }
        guard let html = pasteboard.data(forType: .html), html.count <= maxImportedHTMLBytes
        else { return nil }
        return NSAttributedString(html: html, documentAttributes: nil)?.string
    }

    static func source(on pasteboard: NSPasteboard) -> String? {
        guard let bundleID = pasteboard.string(forType: sourceType), !bundleID.isEmpty else {
            return nil
        }
        return bundleID
    }
}
