import AppKit
import Combine
import SwiftUI

/// State behind the bar: which pinboard is open, what's showing, what's
/// selected, and which transient editor (if any) currently owns the keyboard.
final class BarViewModel: ObservableObject {
    enum Mode: Equatable {
        case browsing
        /// Naming the selected item, so search can find it by name later.
        case renamingItem
        /// Picking a destination pinboard for the selected item.
        case movingItem
        /// Typing the name of a new pinboard.
        case creatingPinboard
        /// Editing the name of an existing pinboard from its tab menu.
        case renamingPinboard
    }

    @Published private(set) var pinboards: [Pinboard] = []
    @Published private(set) var visible: [ClipItem] = []
    @Published var selection = 0
    /// Extra cards picked with shift-click. `selection` stays the anchor, so a
    /// plain click or an arrow key still behaves exactly as before.
    @Published var multiSelection: Set<Int> = []
    @Published var activePinboardID: Int64?
    @Published var mode: Mode = .browsing
    @Published var draft = ""
    /// Highlighted destination while moving. Digits 1-9 are a shortcut, but the
    /// pinboard list outgrew them long ago — arrows have to reach the rest.
    @Published var moveSelection = 0

    @Published var search = "" {
        didSet { guard search != oldValue else { return }; refilter() }
    }

    /// Empty means "every type". Lives next to the search because it narrows the
    /// same result set — it is a way of searching, not a separate mode.
    @Published var kindFilter: Set<ClipKind> = [] {
        didSet { guard kindFilter != oldValue else { return }; refilter() }
    }

    /// Bumped every time the list is rebuilt.
    ///
    /// The card row is a ScrollView living inside a panel that is reused from one
    /// opening to the next, so it keeps the scroll offset it had last time. Open
    /// the bar, scroll to the right, close it, copy something, open it again —
    /// the new item is at the far left, off screen, and the bar looks exactly
    /// like it lost the copy. The view watches this to put the viewport back on
    /// the selection whenever the list underneath it changes.
    @Published private(set) var revision = 0

    private var loaded: [ClipItem] = []

    /// Every item, each paired with the text a search matches against, folded
    /// once here instead of once per keystroke. Search runs over the whole
    /// history on every character typed; folding hundreds of previews each time
    /// was the only part of it with a cost worth naming.
    private var everything: [(item: ClipItem, haystack: Haystack)] = []
    private let store: Store
    private let blobs: BlobStore?
    private var editingPinboardID: Int64?

    /// Fresh pinboards cycle through these, matching the palette Paste uses.
    /// Also offered when recolouring a pinboard by hand, so a folder you rename
    /// or recolour still looks like it belongs to the same set.
    static let paletteNames = [
        "Azul", "Verde", "Amarelo", "Vermelho",
        "Roxo", "Laranja", "Cinza", "Ciano",
    ]

    static let palette = [
        "#62A9F5", "#52CC64", "#FAB700", "#F0554D",
        "#B663E0", "#FA9214", "#8F8F93", "#4DD0E1",
    ]

    init(store: Store, blobs: BlobStore? = nil) {
        self.store = store
        self.blobs = blobs
    }

    var selectedItem: ClipItem? {
        visible.indices.contains(selection) ? visible[selection] : nil
    }

    var activePinboard: Pinboard? {
        pinboards.first { $0.id == activePinboardID }
    }

    // MARK: - Loading

    func reload() {
        revision &+= 1
        // Opening the bar and switching tabs both land here, and most of the
        // time nothing was written in between. Re-decrypting the store anyway
        // was what made every open and every Tab cost a quarter of a second.
        let version = store.version
        if version != loadedVersion {
            let start = Date()
            loadedVersion = version
            pinboards = (try? store.pinboards()) ?? []
            everything = ((try? store.allItems()) ?? []).map { ($0, Self.haystack(for: $0)) }
            Log.overlay.notice("store read — \(self.everything.count, privacy: .public) items, \(Int(Date().timeIntervalSince(start) * 1000), privacy: .public) ms")
        }
        // A pinboard is `everything` filtered: same rows, same order as
        // `Store.items(pinboardID:)`, without decrypting them a second time.
        let items = everything.map(\.item)
        loaded = activePinboardID == nil ? items : items.filter { $0.pinboardID == activePinboardID }
        refilter()
    }

    private var loadedVersion: Int64 = -1

    // MARK: - Search matching

    /// An item's searchable text, folded once per reload.
    struct Haystack {
        /// Name, contents, source app, link title and domain.
        let text: String
        /// Text read out of an image. Kept apart from `text` because it is the
        /// noisiest field: a name that appears in every screenshot of a
        /// desktop must not push real hits off screen.
        let imageText: String
        /// Text and image text with only letters and digits left, so
        /// "11987654321" finds "(11) 98765-4321" and a bare CPF finds one
        /// typed with dots.
        let compact: String
        /// Only the name given with ⌘R; a hit here ranks first.
        let customTitle: String
        /// The item's title, custom or derived, plus a link's page title.
        let titles: String
        /// Words of the title, for the typo-tolerant pass. Titles only: they
        /// are short, and they are what gets typed from memory.
        let titleWords: [String]
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }

    static func compact(_ folded: String) -> String {
        String(String.UnicodeScalarView(folded.unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// Everything a search is allowed to match: the name the user gave the item,
    /// its contents, where it came from, and a link's own title and domain.
    ///
    /// Only the head of the text is searchable. The haystack is rebuilt on every
    /// open, and on 02/12 four copies of 1.5 to 14 MB — each a single line, so
    /// the derived title was the whole thing too — made every open take five
    /// seconds of folding and splitting. Nobody searches for a word fifty
    /// thousand characters into a paste.
    static let searchableLength = 50_000

    static func haystack(for item: ClipItem) -> Haystack {
        let rawTitle = String((item.title ?? "").prefix(500))
        let text = fold([rawTitle, String(item.preview.prefix(searchableLength)), item.sourceName ?? "",
                         item.linkTitle ?? "", item.linkDomain ?? ""].joined(separator: " "))
        let imageText = fold(item.imageText ?? "")
        let title = fold(rawTitle)
        return Haystack(text: text, imageText: imageText,
                        compact: compact(text + " " + imageText),
                        customTitle: item.titleIsCustom ? title : "",
                        titles: title + " " + fold(item.linkTitle ?? ""),
                        titleWords: title.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    /// Any whitespace separates terms — a pasted query can carry tabs or
    /// line breaks, and splitting on " " alone left those glued to a word.
    static func terms(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Every term must appear somewhere. A term that misses as typed gets a
    /// second try with punctuation stripped from both sides: numbers are
    /// written with dots, dashes and parentheses in one place and bare in the
    /// other, and a stray dead-key accent ("´a") is not a letter either.
    /// Last, a term of four letters or more may be one typo away from a word
    /// of the title (two typos from seven letters): "burno" finds "Bruno".
    static func matches(_ terms: [String], _ haystack: Haystack) -> Bool {
        terms.allSatisfy { term in
            if haystack.text.contains(term) || haystack.imageText.contains(term) { return true }
            let bare = compact(term)
            if !bare.isEmpty && haystack.compact.contains(bare) { return true }
            guard bare.count >= 4 else { return false }
            let budget = bare.count >= 7 ? 2 : 1
            // Against the whole word and against its start, so a misspelled
            // word that is still being typed matches too.
            return haystack.titleWords.contains { word in
                editDistance(bare, word, limit: budget) <= budget
                    || editDistance(bare, String(word.prefix(bare.count)), limit: budget) <= budget
            }
        }
    }

    /// Lower is better. Every hit matches; this only orders them, so what the
    /// user typed as a *name* is never buried under incidental mentions.
    static func rank(_ terms: [String], _ haystack: Haystack) -> Int {
        if terms.allSatisfy(haystack.customTitle.contains) { return 0 }  // name given with ⌘R
        if terms.allSatisfy(haystack.titles.contains) { return 1 }       // first line, page title
        if terms.allSatisfy(haystack.text.contains) { return 2 }         // contents
        return 3                                                          // image text, digits, typos
    }

    /// Edit distance (Levenshtein plus adjacent swaps).
    /// Swapped neighbours ("burno" for "bruno") count as one edit, not two:
    /// that is the most common typo there is. Titles are a few words long, so
    /// the full table is cheap; only a hopeless length gap exits early.
    static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        let a = Array(a), b = Array(b)
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var d = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1,
                              d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count]
    }

    /// True while a search is showing results from outside the open pinboard.
    var isSearchingGlobally: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func pinboard(for item: ClipItem) -> Pinboard? {
        guard let id = item.pinboardID else { return nil }
        return pinboards.first { $0.id == id }
    }

    /// In-memory rather than SQL: `preview` and `title` are stored sealed, so
    /// the only place this text exists in the clear is right here, already
    /// decrypted. Matching the title is what makes "contrato modelo" work.
    private func refilter() {
        // Indices describe the old `visible` array. Keeping them while a search
        // replaces that array could make a later delete act on different items.
        multiSelection = []
        // A LazyHStack whose rows change under a still scroll offset does not
        // lay out the new cards until something scrolls: typing left the old
        // results on screen until the bar was dragged. A new scroll view per
        // result set is laid out from scratch and starts at the first hit.
        revision &+= 1
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || !kindFilter.isEmpty else {
            visible = loaded
            selection = min(selection, max(visible.count - 1, 0))
            return
        }

        // A type filter with no query narrows whatever list is already on screen,
        // rather than jumping to a global search you didn't ask for.
        guard !query.isEmpty else {
            visible = loaded.filter { kindFilter.contains($0.kind) }
            selection = min(selection, max(visible.count - 1, 0))
            return
        }

        // Searching spans every pinboard, not just the open one — filing
        // filing something away shouldn't hide it when you search for it.
        // Match on each whitespace-separated term so "contrato modelo" finds
        // an item titled "Contrato — modelo 2026".
        let terms = Self.terms(query)
        let hits = everything.filter { entry in
            guard kindFilter.isEmpty || kindFilter.contains(entry.item.kind) else { return false }
            return Self.matches(terms, entry.haystack)
        }
        // Best kind of match first, each group keeping recency order. Measured
        // on 21/11: a first name hit 79 items, 43 of them screenshots matching
        // only by text read out of the image, and they crowded the front.
        visible = hits.enumerated()
            .map { (rank: Self.rank(terms, $0.element.haystack), order: $0.offset, item: $0.element.item) }
            .sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
            .map(\.item)
        selection = min(selection, max(visible.count - 1, 0))
    }

    // MARK: - Filtro por tipo

    func toggleKindFilter(_ kind: ClipKind) {
        if kindFilter.contains(kind) { kindFilter.remove(kind) } else { kindFilter.insert(kind) }
    }

    func clearKindFilter() { kindFilter = [] }

    func setPinboardColor(_ hex: String, for id: Int64) {
        try? store.setPinboardColor(id: id, color: hex)
        reload()
    }

    // MARK: - Navigation

    func move(by delta: Int) {
        multiSelection = []
        guard !visible.isEmpty else { return }
        selection = min(max(selection + delta, 0), visible.count - 1)
    }

    func select(index: Int) {
        guard visible.indices.contains(index) else { return }
        selection = index
        multiSelection = []
    }

    /// Everything between the anchor and this card, the way Finder does it.
    func extendSelection(to index: Int) {
        guard visible.indices.contains(index) else { return }
        let range = index < selection ? index...selection : selection...index
        multiSelection = Set(range)
    }

    func toggleSelection(at index: Int) {
        guard visible.indices.contains(index) else { return }
        if multiSelection.isEmpty { multiSelection = [selection] }
        if multiSelection.contains(index), multiSelection.count > 1 {
            multiSelection.remove(index)
        } else {
            multiSelection.insert(index)
        }
        selection = index
    }

    func isSelected(_ index: Int) -> Bool {
        multiSelection.isEmpty ? index == selection : multiSelection.contains(index)
    }

    /// What an action applies to: the multi-selection if there is one, otherwise
    /// just the anchor.
    var actionableIndices: [Int] {
        multiSelection.isEmpty ? [selection] : multiSelection.sorted()
    }

    func switchPinboard(by delta: Int) {
        // nil (loose history) sits at index 0, pinboards follow.
        let ids: [Int64?] = [nil] + pinboards.compactMap { $0.id }
        let current = ids.firstIndex { $0 == activePinboardID } ?? 0
        open(pinboardID: ids[(current + delta + ids.count) % ids.count])
    }

    func open(pinboardID: Int64?) {
        // Animated here, not in the view: Tab, the arrows, a click and a new
        // pinboard all come through this one door.
        withAnimation(.smooth(duration: 0.22)) {
            activePinboardID = pinboardID
            selection = 0
            search = ""
            reload()
        }
    }

    func clearSearch() { search = "" }

    // MARK: - Items

    func deleteSelected() {
        let targets = actionableIndices.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
        let ids = targets.compactMap(\.id)
        guard !ids.isEmpty else { return }

        // The clipboard view and global search list filed rows themselves, not
        // copies, so ⌫ there deletes the item out of its folder. Inside the
        // folder that is obviously the intent; anywhere else it has to be asked.
        let filedElsewhere = targets.filter { $0.pinboardID != nil && $0.pinboardID != activePinboardID }
        if !filedElsewhere.isEmpty, !confirmDeletingFiled(filedElsewhere) { return }

        for id in ids {
            // Drop the encrypted file too, or blobs/ grows forever with images
            // nothing points at any more. `try?` flattens the double optional:
            // nil means either no blob or a failed delete, and neither leaves a
            // file worth chasing.
            if let orphans = try? store.delete(id: id) {
                for orphan in orphans { blobs?.delete(orphan) }
            }
        }

        // Land on where the block used to start, not past the end of the list.
        let landing = actionableIndices.first ?? 0
        multiSelection = []
        reload()
        selection = min(landing, max(visible.count - 1, 0))
    }

    private func confirmDeletingFiled(_ items: [ClipItem]) -> Bool {
        let names = Set(items.compactMap { pinboard(for: $0)?.name }).sorted()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = items.count == 1
            ? "Excluir um item guardado em pasta?"
            : "Excluir \(items.count) itens guardados em pastas?"
        alert.informativeText = "Está em: \(names.joined(separator: ", ")). Ele sai da pasta também, e não há como desfazer."
        alert.addButton(withTitle: "Excluir")
        alert.addButton(withTitle: "Cancelar")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func beginRename() {
        guard let item = selectedItem else { return }
        // Start from your name if you gave one; start empty otherwise, rather than
        // making you erase the first line of the copied text first.
        draft = item.titleIsCustom ? (item.title ?? "") : ""
        mode = .renamingItem
    }

    func commitRename() {
        defer { cancelEditing() }
        guard let id = selectedItem?.id else { return }
        try? store.setTitle(id: id, title: draft.trimmingCharacters(in: .whitespacesAndNewlines))
        reload()
    }

    // MARK: - Pinboards

    func beginMove() {
        guard selectedItem != nil, !pinboards.isEmpty else { return }
        moveSelection = 0
        mode = .movingItem
    }

    /// Clamps rather than wraps: at either end you want to notice you're there,
    /// not silently land on the opposite side of a 13-item list.
    func moveHighlight(by delta: Int) {
        guard !moveTargets.isEmpty else { return }
        moveSelection = min(max(moveSelection + delta, 0), moveTargets.count - 1)
    }

    /// Destinations offered while moving: loose history first, then pinboards.
    var moveTargets: [(id: Int64?, name: String, color: String)] {
        [(nil, "Área de transferência", "#8F8F93")]
            + pinboards.map { ($0.id, $0.name, $0.color) }
    }

    func completeMove(to index: Int) {
        defer { cancelEditing() }
        guard let id = selectedItem?.id, moveTargets.indices.contains(index) else { return }
        if let orphans = try? store.move(id: id, toPinboard: moveTargets[index].id) {
            for orphan in orphans { blobs?.delete(orphan) }
        }
        reload()
    }

    /// Using an item floats it to the top of the clipboard view — and that's all
    /// it does. No copy is made, because the clipboard view already lists every
    /// item including the filed ones; the item stays in its pinboard, keeps its
    /// colour, and simply becomes the most recent thing you touched.
    func recordUse(_ item: ClipItem) {
        guard let id = item.id else { return }
        try? store.touch(id: id)
    }

    func beginCreatePinboard() {
        draft = ""
        mode = .creatingPinboard
    }

    func commitCreatePinboard() {
        defer { cancelEditing() }
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let color = Self.palette[pinboards.count % Self.palette.count]
        guard let id = try? store.createPinboard(name: name, color: color, sortIndex: pinboards.count) else {
            return
        }
        open(pinboardID: id)
    }

    func beginRenamePinboard(id: Int64) {
        guard let board = pinboards.first(where: { $0.id == id }) else { return }
        editingPinboardID = id
        draft = board.name
        mode = .renamingPinboard
    }

    func commitRenamePinboard() {
        defer { cancelEditing() }
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let id = editingPinboardID else { return }
        try? store.renamePinboard(id: id, name: name)
        reload()
    }

    func deletePinboard(id: Int64) {
        guard let orphans = try? store.deletePinboard(id: id) else { return }
        for orphan in orphans { blobs?.delete(orphan) }
        if activePinboardID == id { activePinboardID = nil }
        reload()
    }

    func cancelEditing() {
        mode = .browsing
        draft = ""
        moveSelection = 0
        editingPinboardID = nil
    }
}
