import DiskCore
import Foundation
import Observation

/// Drives one scan, the navigation through its result, and deletion.
///
/// The engine hands progress and partial trees back from a background task;
/// everything here stays on the main actor so views never observe a torn state.
@MainActor
@Observable
final class ScanModel {

    enum Phase {
        case idle
        case scanning(ScanProgress)
        case loaded
        case failed(String)
    }

    enum Presentation: String, CaseIterable, Identifiable {
        case sunburst, treemap, list, largeFiles, duplicates, apps, cleanup
        case reboot, snapshots
        case trash
        var id: String { rawValue }

        /// The five ways of looking at the tree. Applications, Cleanup and
        /// Reboot are not among them: each is a destination of its own, reached
        /// from the sidebar.
        static let browsing: [Presentation] = [
            .sunburst, .treemap, .list, .largeFiles, .duplicates,
        ]

        /// The three ways of *standing in* a folder. Large files and Duplicates
        /// browse the tree like the others, but each is a flat extract of a
        /// whole subtree — "show me where this lives" needs an actual tree view
        /// to land in.
        static let treeViews: [Presentation] = [.sunburst, .treemap, .list]

        /// The two drawn views. They share a palette, so the colour mode means
        /// something in these and nowhere else.
        static let charts: [Presentation] = [.sunburst, .treemap]

        /// The destinations that are not a view of the tree. Each shows its own
        /// findings, so the inspector must not go on describing whatever folder
        /// was selected before arriving here.
        static let tools: [Presentation] = [
            .apps, .cleanup, .reboot, .snapshots, .trash,
        ]

        var label: String {
            switch self {
            case .sunburst: "Anneaux"
            case .treemap: "Blocs"
            case .list: "Liste"
            case .largeFiles: "Fichiers volumineux"
            case .duplicates: "Doublons"
            case .apps: "Applications"
            case .cleanup: "Caches et résidus"
            case .reboot: "Redémarrage"
            case .snapshots: "Snapshots"
            case .trash: "Corbeille"
            }
        }
        var symbol: String {
            switch self {
            case .sunburst: "chart.pie"
            case .treemap: "square.grid.2x2"
            case .list: "list.bullet"
            case .largeFiles: "doc.text.magnifyingglass"
            case .duplicates: "doc.on.doc"
            case .apps: "app.badge"
            case .cleanup: "wand.and.sparkles"
            case .reboot: "restart.circle"
            case .snapshots: "clock.arrow.circlepath"
            case .trash: "trash"
            }
        }

        /// Shown on hover: the icons alone do not say what each view is for.
        var hint: String {
            switch self {
            case .sunburst: "Anneaux — vue d'ensemble du dossier"
            case .treemap: "Blocs — surface proportionnelle à la taille"
            case .list: "Liste — éléments triés par taille"
            case .largeFiles: "Fichiers volumineux — les plus gros du dossier et de ses sous-dossiers"
            case .duplicates: "Doublons — dossiers et fichiers au contenu identique dans ce dossier et ses sous-dossiers"
            case .apps: "Applications — ce que chaque application occupe, bundle et fichiers liés"
            case .cleanup: "Caches et résidus — ce que vos outils régénèrent tout seuls"
            case .reboot: "Redémarrage — espace qu'un redémarrage libérerait"
            case .snapshots: "Snapshots — copies APFS locales qui retiennent de l'espace"
            case .trash: "Corbeille — ce que Silt y a mis, et qu'il peut remettre en place"
            }
        }
    }

    /// Everything the confirmation sheet needs to describe a pending deletion.
    ///
    /// Its arrays are parallel — `requests`, `names`, `trashlessVolumes` — and
    /// the sheet's withdrawals address them by index, which is why `marking`
    /// rebuilds all three in one pass rather than filtering any of them.
    struct DeletionPlan {
        var requests: [SafeDeleter.Request]
        var names: [String]
        var totalBytes: Int64
        var cautions: [String]
        var refused: [String]
        /// The volume each request lives on, aligned with `requests` and
        /// non-nil only where that volume's trash was probed and found not to
        /// move anything — so nil for everything on the startup disk, always.
        /// The second confirmation names these; the sheet marks their rows.
        var trashlessVolumes: [String?] = []

        var count: Int { requests.count }

        /// The volume of a request, once the sheet's indices are in play.
        /// Tolerant of a short array so that a plan built before the survey
        /// landed still answers.
        func trashlessVolume(at index: Int) -> String? {
            trashlessVolumes.indices.contains(index)
                ? trashlessVolumes[index] : nil
        }

        /// Volumes still in the batch whose trash does not work, in order and
        /// without repeats — what the second confirmation has to name.
        func trashlessVolumeNames(excluding excluded: Set<Int>) -> [String] {
            var seen: Set<String> = []
            return requests.indices.compactMap { index in
                guard !excluded.contains(index),
                      let volume = trashlessVolume(at: index),
                      seen.insert(volume).inserted
                else { return nil }
                return volume
            }
        }

        /// Re-reads the plan against what the volumes answered.
        ///
        /// A volume whose trash was watched failing to move anything turns its
        /// requests permanent; a read-only volume drops them altogether. That
        /// last one is not a trash problem: nothing can be removed from such a
        /// volume at all, and making the user agree to an irreversible deletion
        /// only to fail on EROFS would be the worst of the three answers.
        func marking(_ survey: [String: VolumeTrash]) -> Self {
            var marked = self
            marked.requests = []
            marked.names = []
            marked.trashlessVolumes = []
            marked.totalBytes = 0

            for (index, request) in requests.enumerated() {
                let name = names.indices.contains(index) ? names[index] : ""
                switch survey[request.path]?.verdict {
                case .readOnly:
                    let volume = survey[request.path]?.volumeName ?? ""
                    marked.refused.append(
                        "\(name) — Le volume « \(volume) » est en lecture seule."
                    )
                case .unusable:
                    marked.requests.append(.init(
                        node: request.node, path: request.path,
                        bytes: request.bytes, permanent: true
                    ))
                    marked.names.append(name)
                    marked.trashlessVolumes.append(survey[request.path]?.volumeName)
                    marked.totalBytes += request.bytes
                case .usable, nil:
                    marked.requests.append(request)
                    marked.names.append(name)
                    marked.trashlessVolumes.append(nil)
                    marked.totalBytes += request.bytes
                }
            }
            guard marked.requests.count != requests.count else { return marked }
            // A caution about a request that left the batch would warn about
            // something the sheet no longer shows. Names align with cautions by
            // construction in `requestDeletion`.
            let kept = Set(marked.names)
            marked.cautions = marked.cautions.filter { caution in
                kept.contains { caution.hasPrefix("\($0) — ") }
            }
            return marked
        }
    }

    var presentation: Presentation = .sunburst {
        didSet {
            if Presentation.treeViews.contains(presentation) {
                lastBrowsingPresentation = presentation
            }
            // Remembered across folders and launches for "Dernière utilisée".
            if Presentation.browsing.contains(presentation),
               Preferences.shared.lastUsedPresentation != presentation {
                Preferences.shared.lastUsedPresentation = presentation
            }
        }
    }
    /// Where "show me where this lives" should land. Cleanup, Reboot and the
    /// large-files extract are lists of findings, not places in the tree, so
    /// none of them can ever be that destination.
    private var lastBrowsingPresentation: Presentation = .sunburst

    init() {
        let initial = Preferences.shared.resolvedDefaultView
        presentation = initial
        // didSet does not fire during init, so the mirror is set by hand.
        // A large-files default still needs a tree view to land in.
        if Presentation.treeViews.contains(initial) {
            lastBrowsingPresentation = initial
        }
    }

    /// Increments once per scan. Node indices only mean anything within a
    /// single store, so anything caching geometry by node must drop it when
    /// this changes.
    private(set) var scanID = 0

    /// Bumped every time what is on screen changes — a scan snapshot, the final
    /// result, a deletion, an undo, and every step of navigation.
    ///
    /// The visualisations used to key off `rows.count`, which only moves when
    /// the *number* of children changes. A home folder settles on its twenty-odd
    /// entries within the first second while their sizes keep growing for ten
    /// more, so the rings froze almost immediately and only caught up at the end.
    private(set) var treeVersion = 0

    /// Bumped only when the tree's *contents* change, never when we merely walk
    /// around in it.
    ///
    /// `treeVersion` cannot serve here because it moves on every `enter` and
    /// `goUp` too, and a search mask is a full pass over every name in the
    /// store. Keying it on navigation would make opening a folder cost more
    /// than the scan that found it.
    private(set) var contentVersion = 0

    private(set) var phase: Phase = .idle
    /// Held separately from `phase` rather than inside it: deletion mutates the
    /// tree in place, and an enum payload is a poor place to mutate.
    private(set) var result: ScanResult?
    /// Tree built so far, refreshed a few times a second while scanning.
    private(set) var partialStore: NodeStore?

    /// Path from the location's node down to the directory on screen. Always
    /// starts at `anchor`, so it doubles as the breadcrumb.
    private(set) var trail: [Int32] = [0]

    /// The node the location on screen stands on: the scan root, or a folder
    /// inside a tree scanned from higher up.
    ///
    /// Opening "Téléchargements" after a whole-disk analysis must not mean
    /// walking it again — the tree already holds it. The location is then
    /// shown from inside that tree, and nothing above it is reachable: it
    /// behaves exactly as if it had been scanned on its own, and a deletion
    /// made here is a deletion in the one tree there is.
    private(set) var anchor: Int32 = 0
    var selection: Set<Int32> = []

    /// Contents of an "others" slice the user has stepped into.
    ///
    /// Not part of the trail: an aggregated slice has no node of its own, so it
    /// cannot be an index. It restricts what the visualisations show without
    /// moving where we stand — going up from here simply drops it.
    private(set) var othersScope: [Int32]?

    /// Children of the visible directory, largest first. Stored rather than
    /// computed: a directory can hold six figures of entries and re-sorting on
    /// every view update would be felt.
    private(set) var rows: [Int32] = []

    /// Recoverable space found by the rule engine.
    ///
    /// Computed lazily, the first time the Cleanup view asks for it, and never
    /// as part of finishing a scan: it walks the whole tree, and the end of a
    /// scan is precisely the moment the user is waiting for the first picture.
    private(set) var junkReport: JunkReport?
    private(set) var junkPhase: JunkPhase = .idle
    var junkSelection: Set<Int32> = []
    private var junkTask: Task<Void, Never>?

    enum JunkPhase {
        case idle, running, ready
    }

    /// Biggest files under the directory on screen, largest first.
    ///
    /// Computed lazily when the Files view asks, like the junk report, and for
    /// the same reason: it walks a whole subtree, and that cost belongs to the
    /// view that wants it, never to the end of a scan.
    private(set) var largeFiles: [Int32]?
    private(set) var largeFilesPhase: LargeFilesPhase = .idle
    private var largeFilesTask: Task<Void, Never>?

    enum LargeFilesPhase {
        case idle, running, ready
    }

    /// Everything the large-files extract depends on, folded into one value the
    /// view can key its `.task` on: any change recomputes, anything else does
    /// not. Navigation, deletion, undo and the size toggle all pass through
    /// `refreshRows`, so `treeVersion` carries most of the weight.
    struct LargeFilesKey: Hashable {
        var scanID: Int
        var treeVersion: Int
        var node: Int32
        var useLogical: Bool
        var age: AgeFilter
        var scanning: Bool
        var searchVersion: Int
    }

    var largeFilesKey: LargeFilesKey {
        LargeFilesKey(
            scanID: scanID, treeVersion: treeVersion,
            node: currentNode, useLogical: useLogicalSize,
            age: largeFilesAgeFilter, scanning: isScanning,
            searchVersion: searchVersion
        )
    }

    /// How stale a file has to be to make the list at all. Stored in
    /// `Preferences`, like the colour mode and for the same reason.
    var largeFilesAgeFilter: AgeFilter {
        get { Preferences.shared.largeFilesAgeFilter }
        set { Preferences.shared.largeFilesAgeFilter = newValue }
    }

    /// Identical-content groups under the directory on screen, or nil before
    /// the first pass.
    ///
    /// Unlike every other derived pass this one reads file *contents* off the
    /// disk, so finished results are cached per scope and survive deletions:
    /// trashed copies are hidden at display time instead of rehashing the
    /// survivors.
    private(set) var duplicates: DuplicateFinder.Result? {
        didSet {
            duplicatesResultVersion += 1
            offerableByNode = [:]
            cardByNode = [:]
        }
    }

    /// `isOfferable` by node, for the result above.
    ///
    /// The verdict hangs on the path alone, and a path does not move while the
    /// result stands — but asking means building the path and splitting it
    /// against the deny list, for every copy of every group, hidden ones
    /// included. Recomputed on each rebuild, that was two seconds of frozen
    /// window per search keystroke and per click on the field's ✕.
    @ObservationIgnored private var offerableByNode: [Int32: Bool] = [:]

    /// Cards already drawn for the result above, by node, and the folder they
    /// were drawn from — the one part of a card that is not the node's own
    /// (`relativeFolder` reads from it). Same reason as the verdicts: paths,
    /// names and the managed-storage test, for every copy, on every keystroke.
    @ObservationIgnored private var cardByNode: [Int32: DuplicateCopy] = [:]
    @ObservationIgnored private var cardsFolder: String?
    private(set) var duplicatesPhase: DuplicatesPhase = .idle
    private(set) var duplicatesProgress: DuplicateFinder.Progress?
    private var duplicatesTask: Task<Void, Never>?
    /// Key the running task was started for, so coming back to the view while
    /// it is still hashing resumes the wait instead of starting over.
    private var duplicatesRunningKey: DuplicatesKey?
    /// Finished results by scope, oldest first. Hashing a big folder costs
    /// minutes of disk time; stepping out of it and back must not.
    private var duplicatesCache: [(key: DuplicatesKey, result: DuplicateFinder.Result)] = []
    private static let duplicatesCacheLimit = 8

    enum DuplicatesPhase {
        case idle, running, ready, cancelled
    }

    /// Everything the duplicates pass depends on. Deliberately *without*
    /// `treeVersion`: deleting copies is the whole point of the view, and
    /// rehashing gigabytes to remove a row would make the trash button
    /// unaffordable. `visibleDuplicateGroups` filters instead.
    struct DuplicatesKey: Hashable {
        var scanID: Int
        var node: Int32
        var thresholdBytes: Int64
        var folderThresholdBytes: Int64
        var scanning: Bool
    }

    var duplicatesKey: DuplicatesKey {
        DuplicatesKey(
            scanID: scanID, node: currentNode,
            thresholdBytes: Preferences.shared.duplicateThresholdBytes,
            folderThresholdBytes:
                Preferences.shared.duplicateFolderThresholdBytes,
            scanning: isScanning
        )
    }

    /// Bumped whenever `duplicates` is replaced, so the display model below
    /// knows a rebuild is due without comparing whole results.
    private(set) var duplicatesResultVersion = 0

    /// What the Doublons view actually draws — names, paths and per-group
    /// arithmetic resolved once per *change* instead of once per render.
    ///
    /// `store.path(of:)` walks to the root; called per row per render it made
    /// the first version of the view crawl past a few hundred groups. This is
    /// rebuilt only when `duplicateDisplayKey` moves: a new result, a
    /// deletion, a search. Never on a click.
    private(set) var duplicateDisplay: [DuplicateGroupDisplay] = []

    /// What each group keeps, by group id. Defaults to the newest copy
    /// outside app-managed storage; moved card by card by the user.
    private var duplicateKeepers: [[UInt8]: CopyIdentity] = [:]

    /// Groups promised to the trash, by content digest. Marking is the cheap,
    /// reversible gesture — nothing touches the disk until « Supprimer… »
    /// shows the one recap sheet for the whole batch. Confirming per group
    /// was tried first: triaging fifty groups meant fifty sheets.
    private(set) var duplicateMarked: Set<[UInt8]> = []

    /// Whether groups that are only duplicated *into* managed storage — an
    /// application's own folders, or a tool's hidden directory — are listed.
    /// Off by default: a clipboard manager holding a copy of a video the user
    /// once copied, or Next.js duplicating its chunks under `.next`, is
    /// technically a duplicate, but resolving it is the app's business more
    /// than the user's.
    var duplicatesShowManaged = false

    /// Groups the toggle above is currently hiding, so the bar can say what
    /// it is not showing instead of silently under-reporting.
    private(set) var duplicatesHiddenGroupCount = 0

    struct DuplicateDisplayKey: Hashable {
        var resultVersion: Int
        var deletionEpoch: Int
        var searchVersion: Int
        var showManaged: Bool
    }

    var duplicateDisplayKey: DuplicateDisplayKey {
        DuplicateDisplayKey(
            resultVersion: duplicatesResultVersion,
            deletionEpoch: deletionEpoch,
            searchVersion: searchVersion,
            showManaged: duplicatesShowManaged
        )
    }

    /// What a group keeps, whichever kind of group it is.
    ///
    /// Two cards of a file group can name one storage — they are hard links —
    /// so a file keeper is an inode, not a node. A folder has no such thing:
    /// a directory cannot be hard-linked, and its identity is the node.
    enum CopyIdentity: Hashable {
        case storage(DuplicateFinder.FileID)
        case folder(Int32)
        /// Several of the above over one set of blocks: APFS clones. Folded
        /// into a single identity for exactly the reason hard links already
        /// are — shared blocks are released only when the *last* holder goes,
        /// so the copies are one physical thing wearing several paths, and
        /// counting them separately promised their bytes once per path.
        ///
        /// Only ever compared within one group, which is what lets the set be
        /// a plain index.
        case blocks(Int)
    }

    /// One path holding a copy.
    struct DuplicateCopy: Identifiable, Hashable {
        /// The node — doubles as the identity and what selection understands.
        let id: Int32
        /// What « Conservée » points at: an inode for a file, the node itself
        /// for a folder.
        let identity: CopyIdentity
        /// Folders are shown in the same list, above the files.
        let isDirectory: Bool
        let name: String
        let path: String
        /// Folder holding the copy, relative to the folder on screen. Nil for
        /// a direct child — "right here" is what the breadcrumb already says.
        let relativeFolder: String?
        let modTime: Int32
        let isHardlinked: Bool
        /// Another card of this group holds the very same blocks: the two are
        /// one copy on disk, reached by two paths. Badged, and never counted
        /// twice — the same treatment `isHardlinked` gets, for the same reason
        /// by a different mechanism.
        let isClone: Bool
        let isPackage: Bool
        /// Sits in storage something else manages: an application's own
        /// folders (container, caches, Application Support) or a tool's
        /// hidden directory (`.next`, `.cache`…). Badged, and never the
        /// default keeper: a clipboard manager's blob can be *newer* than the
        /// document it copied, and "keep the newest" would then trash the
        /// user's file to preserve a cache.
        let isManaged: Bool
        /// Who manages it, when the path says: an app name ("PastePal") or
        /// the hidden folder itself (".next").
        let managedBy: String?
    }

    struct DuplicateGroupDisplay: Identifiable, Hashable {
        /// The engine's digest behind a domain byte, so a folder group and a
        /// file group can never share a row identity, a mark or a keeper.
        let id: [UInt8]
        let name: String
        let isFolder: Bool
        let copyCount: Int
        /// Regular files in one copy of a folder group; zero for a file group,
        /// where the count would only ever be one.
        let fileCount: Int
        /// The copies are APFS clones — different inodes over the same blocks.
        /// Their space is already shared, so the honest figure is close to
        /// zero, and the reason for it is worth more than the number.
        let sharesBlocks: Bool
        /// On-disk cost of one copy — what every copy of the group weighs.
        let eachBytes: Int64
        let reclaimableBytes: Int64
        /// Newest first, ties broken by depth then path.
        let copies: [DuplicateCopy]
        /// The newest copy living outside managed storage — or the newest of
        /// all when there is nothing else to prefer.
        let defaultKeeper: CopyIdentity?
        /// Cost of each copy whose deletion actually returns bytes: for a file,
        /// a storage all of whose hard links are listed here; for a folder,
        /// what its own arithmetic says survives it.
        let freeableStorages: [CopyIdentity: Int64]

        /// Bytes actually freed by keeping `keeper` and trashing the rest.
        func freedBytes(keeping keeper: CopyIdentity) -> Int64 {
            freeableStorages.reduce(Int64(0)) { sum, entry in
                entry.key == keeper ? sum : sum + entry.value
            }
        }
    }

    /// Where the search looks. Both scopes read the *same* mask — retained bytes
    /// depend only on a node's own subtree — so this moves the view rather than
    /// filtering anything differently.
    enum SearchScope: String, CaseIterable, Identifiable {
        /// From the scan root, recentring on wherever the results turn out to be.
        case everywhere
        /// The folder on screen and below, without moving.
        case here

        var id: String { rawValue }

        var label: String {
            switch self {
            case .everywhere: "Tout"
            case .here: "Ici"
            }
        }
    }

    enum SearchPhase {
        case idle, running, ready
    }

    /// What the user typed, pushed here by the search field. Raw text —
    /// `SearchQuery` decides what it means, and refuses anything that would not
    /// narrow the tree.
    var searchText = "" {
        didSet { untrackedSearchText = searchText }
    }

    /// The same string, readable without registering an observation.
    ///
    /// The search box lives in the toolbar. Any observed read of `searchText`
    /// from there re-renders the toolbar on every keystroke, and SwiftUI
    /// answers that by tearing the `NSSearchField` down and building a new one
    /// — which retakes focus, and taking focus selects all the text. That is
    /// what made the field unusable past one character.
    @ObservationIgnored private(set) var untrackedSearchText = ""

    /// Bumped when something other than typing changes the query — a new scan
    /// clearing it. The field syncs from the model only then.
    private(set) var searchResetToken = 0

    var searchScope: SearchScope = .everywhere {
        didSet {
            guard searchScope != oldValue, searchMask != nil else { return }
            applyScope()
        }
    }

    /// What survives the current query, or nil when nothing is being searched.
    private(set) var searchMask: SearchMask?
    private(set) var searchPhase: SearchPhase = .idle
    /// Bumped whenever the mask is replaced or dropped. The visualisations cache
    /// their geometry, so they need something to key a rebuild on — exactly what
    /// `treeVersion` does for the tree itself.
    private(set) var searchVersion = 0
    private var searchTask: Task<Void, Never>?

    /// Where the user stood when the search took over, so clearing it can put
    /// them back. Carries its own `scanID`: indices from a previous scan are
    /// meaningless, and a stale trail would be worse than no restore at all.
    private var placeBeforeSearch: (trail: [Int32], others: [Int32]?, scanID: Int)?
    /// The trail the recentring itself produced, compared against the current one
    /// to tell "the search moved me" from "I walked off on my own".
    private var focusedTrail: [Int32]?
    /// Query the last recentring was done for. A running scan rebuilds the mask
    /// two or three times a second, and recentring on each of them would drag the
    /// view around while the tree fills in.
    private var focusedFor: String?

    var isFiltering: Bool { searchMask != nil }

    /// Whether there is a tree to search and a view drawing the field. The
    /// breadcrumb bar — and with it the field — only exists in the browsing
    /// views, so ⌘F has to be dark everywhere else.
    var canSearch: Bool {
        store != nil && Presentation.browsing.contains(presentation)
    }

    /// Bumped by the Rechercher command. The field watches it and takes focus:
    /// a menu item has no other way to reach a control buried in the detail.
    private(set) var focusSearchRequests = 0

    func requestSearchFocus() {
        focusSearchRequests += 1
    }

    /// Files the current query away for the magnifying glass menu.
    ///
    /// Only queries that found something: offering a typo back as a suggestion
    /// makes the list a record of mistakes. Called when the user leaves a query
    /// behind, never per keystroke.
    func rememberSearch() {
        guard let mask = searchMask, mask.resultCount(under: anchor) > 0
        else { return }
        Preferences.shared.rememberSearch(mask.query.text)
    }

    /// Everything the mask depends on, folded into one value a view can key its
    /// `.task` on.
    ///
    /// The scope is deliberately absent, and so is `treeVersion`: the first
    /// changes nothing about the mask, and the second moves on every step of
    /// navigation.
    struct SearchKey: Hashable {
        var scanID: Int
        var contentVersion: Int
        var text: String
        var useLogical: Bool
        var filtersTree: Bool
    }

    var searchKey: SearchKey {
        SearchKey(
            scanID: scanID, contentVersion: contentVersion,
            text: searchText, useLogical: useLogicalSize,
            filtersTree: Presentation.browsing.contains(presentation)
        )
    }

    /// Set while the uninstall sheet is up, and while it is being built.
    var uninstallPlan: UninstallPlan?
    private(set) var uninstallPhase: UninstallPhase = .idle

    enum UninstallPhase {
        case idle, preparing
    }

    /// Full Disk Access explainer, shown once and reachable from the Help menu
    /// and from the warning in the status bar.
    var showsWelcome = !Preferences.shared.hasSeenWelcome
    /// The welcome sheet is up because an update cost the app its access —
    /// which wants different words from a first launch.
    var welcomeAfterUpdate = false
    /// Whether the inspector column is open. Held here rather than in the view
    /// so the menu command can reach it: its keyboard shortcut has to keep
    /// working when the column — and the toolbar button that lives in it — is
    /// folded away, which is exactly when you need it most.
    ///
    /// Open by default, and never opened or closed by the app afterwards. A
    /// column that comes and goes on its own was tried: it opened on a landed
    /// scan and on the Applications view, and had to stay shut on Cleanup,
    /// Reboot and Snapshots — a rule plus its exceptions, for a window whose
    /// behaviour nobody could predict. It also opened on "Aucune sélection" in
    /// Applications, which is the very emptiness it was meant to spare us.
    /// What the open column buys, on top of that, is discovery: showing in the
    /// Finder, uninstalling, what an app leaves behind all live in there.
    var showsInspector = true

    /// Set while the confirmation sheet is up.
    var deletionPlan: DeletionPlan? {
        didSet { deletionPlanBox = deletionPlan.map { PlanBox(plan: $0) } }
    }

    /// `sheet(item:)` needs an identity; the plan itself is a plain value.
    struct PlanBox: Identifiable {
        let id = UUID()
        let plan: DeletionPlan
    }
    var deletionPlanBox: PlanBox?
    /// Last successful deletion, kept so it can be undone.
    ///
    /// The quick undo — the menu's, and the banner's when there is one — and
    /// only that: it dies with the launch. Anything that has to outlive it
    /// belongs in `restorable` below.
    ///
    /// Nil when the deletion reached no trash at all — a batch removed outright
    /// on a volume that has none — so that no button is offered for a way back
    /// that does not exist.
    private(set) var lastDeletion: DeletionReport?
    /// Everything this app has trashed that is still in a trash folder, newest
    /// first — the Corbeille tool's contents, and the durable route back once
    /// the banner is gone.
    private(set) var restorable: [TrashLedgerEntry] = []
    /// Everything last seen in the trash, whoever put it there.
    private var trashContents: Set<String> = []
    /// How many items the trash holds, a folder counting for one.
    ///
    /// The union, not the listing alone: without Full Disk Access the listing
    /// comes back empty, and what Silt put there itself is still known.
    var trashItemCount: Int {
        trashContents.union(restorable.map(\.trashPath)).count
    }
    /// What is in the trash and Silt did not put there, by name. Listed, not
    /// restorable: only the Finder knows where these came from.
    var otherTrashItems: [String] {
        trashContents.subtracting(restorable.map(\.trashPath)).sorted {
            ($0 as NSString).lastPathComponent.localizedStandardCompare(
                ($1 as NSString).lastPathComponent) == .orderedAscending
        }
    }
    /// False when macOS will not let us list the trash, and the count is then
    /// only of what Silt put there. The tool has to say so.
    private(set) var canReadTrash = true
    private var hasLoadedLedger = false
    /// Bumped whenever the ledger changes, so a reading of the trash begun
    /// before the change is not applied over it.
    private var ledgerRevision = 0
    /// Bumped after every confirmed deletion and every undo, so tools that
    /// measure the disk outside the tree know to look again.
    private(set) var deletionEpoch = 0
    private(set) var deletionMessage: String? {
        didSet { messageOffersUndo = false }
    }
    /// Whether the message on screen is about `lastDeletion`. That deletion
    /// outlives its own message, and "Annuler" beside an unrelated one would
    /// undo something the user is not reading about.
    private(set) var messageOffersUndo = false
    /// A deletion failed because macOS refused to let us touch another app's
    /// bundle — the fix is the « Gestion des apps » toggle in Settings, not a
    /// retry, so the banner grows a button when this is set.
    private(set) var needsAppManagement = false
    /// Sizes captured before deletion; undo needs them to restore the roll-up.
    private var undoSizes: [Int32: (alloc: Int64, logical: Int64, files: Int32)] = [:]
    /// Bumped by every request for a sheet and by every cancellation, so that a
    /// volume survey landing late cannot present a batch the user has moved on
    /// from — or re-open the sheet they just dismissed.
    private var deletionRequestID = 0

    /// Report sizes as logical bytes rather than bytes on disk.
    var useLogicalSize = Preferences.shared.useLogicalSize {
        didSet {
            guard useLogicalSize != oldValue else { return }
            Preferences.shared.useLogicalSize = useLogicalSize
            refreshRows()
        }
    }

    /// What the treemap and the sunburst paint with. Purely a drawing choice —
    /// no geometry depends on it, so nothing needs rebuilding when it changes.
    ///
    /// Reads straight through to `Preferences` rather than keeping a copy: this
    /// one is settable from two places at once — the Présentation menu and the
    /// Settings window — and a cached copy would let them drift apart. Both are
    /// `@Observable`, so a view reading it here still tracks changes made there.
    var colorMode: ColorMode {
        get { Preferences.shared.colorMode }
        set { Preferences.shared.colorMode = newValue }
    }

    private var scanTask: Task<Void, Never>?

    /// Location on screen, and when the tree it comes from was taken.
    private(set) var rootPath: String?
    private(set) var scannedAt: Date?
    /// Where the tree in memory was scanned from. The same as `rootPath`
    /// unless the location is borrowed from an analysis higher up.
    private(set) var treeRootPath: String?

    /// What the sidebar points at, which is not the same as what has been
    /// scanned: the app opens with a volume highlighted and waits to be told to
    /// start, rather than seizing the disk on launch.
    private(set) var selectedRoot: String?
    /// How the sidebar names it. Carried rather than re-derived so the prompt
    /// calls the folder exactly what the row the user clicked calls it —
    /// the system's display name says "Downloads" where the row says
    /// "Téléchargements".
    private(set) var selectedRootName: String?

    private struct CachedScan {
        // `var`: a deletion reaches the trees in the cache too, not only the
        // one on screen.
        var result: ScanResult
        let date: Date
    }

    /// Roots visited earlier this session, oldest first.
    ///
    /// The tree on screen is deliberately *not* in here: deletions mutate
    /// `result` in place, so a second copy would quietly go stale and start
    /// showing files that no longer exist. A root enters the cache only when we
    /// leave it, which also means there is exactly one copy of each tree.
    private var cache: [(path: String, scan: CachedScan)] = []
    /// Roughly 60 MB per million files, so this is a memory decision more than
    /// anything else.
    private static let cacheLimit = 3

    var currentNode: Int32 { trail.last ?? 0 }

    /// What the inspector describes: an explicitly picked item, or failing that
    /// the directory we are standing in. Since a click now navigates, "where I
    /// am" is the thing the user most often wants to act on.
    var inspectedNode: Int32? {
        if selection.count == 1 { return selection.first }
        if selection.count > 1 { return nil }
        return store == nil ? nil : currentNode
    }

    /// What Quick Look would show right now, in the order its arrow keys walk
    /// them — the on-screen order, since that is the one the user is reading.
    ///
    /// Directories are dropped: there is nothing to preview in one, and an
    /// empty panel is worse than no panel. A package counts as a file, the way
    /// the Finder treats it. Nothing selected falls back to the inspected item,
    /// which is the directory we are standing in, and so comes back empty —
    /// that is what leaves space free to be page-down in the lists.
    var previewItems: [URL] {
        guard let store else { return [] }
        func previewable(_ node: Int32) -> Bool {
            !store.isDirectory(node) || store.flags[Int(node)].contains(.package)
        }
        guard !selection.isEmpty else {
            guard let node = inspectedNode, previewable(node) else { return [] }
            return [URL(fileURLWithPath: store.path(of: node))]
        }
        // Rows first, in their own order; then anything selected elsewhere —
        // Large Files and Duplicates both name items that are not children of
        // the visible directory. In the extract the drawn order *is* the
        // ranking, so the panel's arrows should walk that and not the paths.
        let ordered = presentation == .largeFiles ? (largeFiles ?? rows) : rows
        var picked = ordered.filter { selection.contains($0) && previewable($0) }
        let seen = Set(picked)
        picked += selection
            .filter { !seen.contains($0) && previewable($0) }
            .sorted { store.path(of: $0) < store.path(of: $1) }
        return picked.map { URL(fileURLWithPath: store.path(of: $0)) }
    }

    /// True when the node can be opened. A file cannot, and neither can a
    /// collapsed directory — those get selected instead.
    ///
    /// `childCount > 0` used to stand in for "was walked into", which quietly
    /// made every genuinely empty folder unopenable: the double-click did
    /// nothing at all and the row lost its chevron, so the folder read as a
    /// file with no way to tell. The flag is the honest test — `.notDescended`
    /// is set for exactly the directories that have no children in the store
    /// and never will: packages, collapsed names, mount points, firmlinks left
    /// behind. Everything else was read, and empty is an answer.
    ///
    /// `.unreadable` is deliberately not excluded: the Finder opens a folder it
    /// cannot read too, and saying so inside it beats a dead double-click.
    func canEnter(_ node: Int32) -> Bool {
        guard let store, node >= 0, Int(node) < store.count else { return false }
        let flags = store.flags[Int(node)]
        return flags.contains(.directory) && !flags.contains(.notDescended)
    }

    /// Whether standing *inside* the node would show anything.
    ///
    /// `canEnter` says the folder can be opened at all; this says it is worth
    /// opening. The difference is the empty folder — openable, but better
    /// pointed at from its parent, which is what revealing one is for.
    private func hasVisibleContents(_ node: Int32) -> Bool {
        guard let store else { return false }
        return canEnter(node) && store.childCount[Int(node)] > 0
    }

    /// What "ouvrir" means for a node, in the view it is opened from.
    ///
    /// Three answers, and they are the three the app already has: step into a
    /// folder, jump to where a listed item lives, hand the item to the Finder.
    /// Never a launch — Silt opens no documents, and a double-click that starts
    /// a video player or an installer is not a gesture anyone asked for.
    enum OpenIntent: Equatable {
        case enter(Int32)
        case reveal(Int32)
        case finder(String)
    }

    func openIntent(for node: Int32) -> OpenIntent? {
        guard let store, node >= 0, Int(node) < store.count,
              !store.isEffectivelyDeleted(node)
        else { return nil }
        // The flat extracts list items pulled from anywhere in the subtree, so
        // opening one means going where it lives — which is what their context
        // menus have always called "Voir dans l'arborescence". In the tree an
        // item is already shown where it lives, so "there" is the Finder.
        if presentation == .largeFiles || presentation == .duplicates {
            return .reveal(node)
        }
        if canEnter(node) { return .enter(node) }
        return .finder(store.path(of: node))
    }

    /// What ⌘↓ would do right now, and nil when it would do nothing.
    ///
    /// With several items picked there is no single place to go; with a tool on
    /// screen the selection describes a tree nobody is looking at, exactly as
    /// the inspector already has to account for.
    var openIntent: OpenIntent? {
        guard !Presentation.tools.contains(presentation),
              selection.count == 1, let node = selection.first
        else { return nil }
        return openIntent(for: node)
    }

    /// The menu item's title, which names what the key is about to do rather
    /// than a generic verb. Three wordings for one key is the Finder's own
    /// habit — "Ouvrir", "Afficher l'original".
    func openLabel(for intent: OpenIntent?) -> String {
        switch intent {
        case .reveal: "Voir dans l'arborescence"
        case .finder: "Afficher dans le Finder"
        case .enter, nil: "Ouvrir"
        }
    }

    /// Single click in a visualisation: open it if we can, otherwise pick it.
    func activate(_ node: Int32) {
        if canEnter(node) {
            enter(node)
        } else {
            selection = [node]
        }
    }

    /// Whatever tree we can show right now — the finished one, or the partial
    /// one still being built.
    var store: NodeStore? { result?.store ?? partialStore }

    var isScanning: Bool {
        if case .scanning = phase { return true }
        return false
    }

    // MARK: - Scanning

    /// Scans a root, or brings back the tree if it is still in memory.
    ///
    /// `force` is what the refresh button sends: re-tapping a volume in the
    /// sidebar should be free, but asking for fresh numbers has to mean it.
    func scan(path: String, force: Bool = false) {
        // Asking for the root you are already on is not a request to redo the
        // work. The cache cannot help here: while a scan is in flight there is
        // nothing cached yet, so every extra tap used to cancel it and start
        // again from zero — the more impatient the user, the less progress.
        // Once it has finished, re-running it would only flash the same tree.
        // Keeps the sidebar highlight honest when a scan starts from somewhere
        // else — the Open panel, a drag onto the window.
        if selectedRoot != path {
            selectedRoot = path
            let name = QuickLocation.displayName(of: path)
            selectedRootName = name
            Preferences.shared.lastLocation = (path, name)
        }

        purgeExpiredCache()
        if !force { retireExpiredTree() }
        if !force, rootPath == path, isScanning || result != nil { return }

        if !force, let found = tree(holding: path) {
            show(found, at: path)
            return
        }

        scanTask?.cancel()
        stashCurrentScan()
        cache.removeAll { $0.path == path }
        // The old tree has just left memory, and the new one may never finish
        // — cancelled, or dropped when another location is shown. Left on
        // disk, its file would miss every deletion from here on and come back
        // stale at the next launch. The new walk saves its own when it ends;
        // until then the location honestly has no saved analysis.
        discardSavedScan(of: path)

        anchor = 0
        trail = [0]
        othersScope = nil
        rows = []
        selection = []
        result = nil
        partialStore = nil
        resetSearch()
        junkTask?.cancel()
        junkReport = nil
        junkPhase = .idle
        junkSelection = []
        largeFilesTask?.cancel()
        largeFiles = nil
        largeFilesPhase = .idle
        resetDuplicates()
        lastDeletion = nil
        undoSizes = [:]
        deletionMessage = nil
        scanID += 1
        rootPath = path
        treeRootPath = path
        // Only stamped on success, which is also what keeps a failed or
        // cancelled scan out of the cache.
        scannedAt = nil
        phase = .scanning(ScanProgress())

        // Built outside the scan task so the engine's callbacks hold their own
        // weak reference: capturing the task's `self` binding as well would be
        // a mutable capture, which strict concurrency rejects.
        let onProgress: @Sendable (ScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.apply(progress) }
        }
        let onSnapshot: @Sendable (NodeStore) -> Void = { [weak self] tree in
            Task { @MainActor in self?.apply(partial: tree) }
        }

        // Task inherits this main-actor context, so the completion below is
        // already on the main actor; only the engine's own work is off it.
        scanTask = Task { [weak self] in
            let scanned = await ScanEngine.scan(
                root: path, options: Preferences.shared.scanOptions(),
                progress: onProgress, snapshot: onSnapshot
            )
            guard let self, !Task.isCancelled else { return }
            if scanned.store.isEmpty {
                phase = .failed("Impossible de lire « \(path) ».")
            } else {
                result = scanned
                partialStore = nil
                scannedAt = Date()
                Preferences.shared.forgetExpired(root: path)
                phase = .loaded
                // Only a finished walk is worth keeping across launches; a
                // forced rescan replaces its root's file here too.
                if let root = treeRootPath {
                    unsavedRoots.insert(root)
                    scheduleSave()
                }
                // Deliberately not a new scanID: indices are append-only within
                // a scan, so the final tree agrees with the last snapshot and
                // the view settles into it rather than flashing.
                treeDidChange()
                // The Cleanup view sat out the scan showing its progress; its
                // `.task` fired at scan *start*, when there was no tree yet, so
                // the finished tree has to hand it the report itself.
                if presentation == .cleanup, rootPath == "/" { rescanJunk() }
            }
        }
    }

    /// Points the window at a root without reading anything.
    ///
    /// Selecting is not analysing: a whole-disk walk takes minutes and starting
    /// one is the user's call. Bringing back a tree we already hold is not an
    /// analysis either — it costs nothing and is what returning somewhere is
    /// supposed to feel like — so that case is honoured immediately.
    func select(path: String, name: String? = nil) {
        selectedRoot = path
        let name = name ?? QuickLocation.displayName(of: path)
        selectedRootName = name
        Preferences.shared.lastLocation = (path, name)
        // Every selection lands in the folder's own view, or the global
        // default without one. With a fixed global default a view picked by
        // hand lasts only until the next selection; in "Dernière utilisée"
        // mode the resolved default *is* the view in use, so it carries over.
        presentation = Preferences.shared.presentation(for: path)
            ?? Preferences.shared.resolvedDefaultView
        purgeExpiredCache()
        retireExpiredTree()
        guard path != rootPath, let found = tree(holding: path) else { return }
        show(found, at: path)
    }

    /// True once an analysis is older than the limit the user set. A date in
    /// the future — the clock was set back, or the file was crafted — gives
    /// no age to trust, so it counts as expired too.
    func isExpired(_ date: Date) -> Bool {
        let age = Date().timeIntervalSince(date)
        return age < 0 || age > Double(Preferences.shared.scanMaxAgeDays) * 86_400
    }

    /// The tree on screen when it is a finished walk: not under way, not
    /// cancelled, dated. Only such a tree is saved, kept over its saved copy,
    /// or retired for age.
    private var finishedTree: (root: String, result: ScanResult, date: Date)? {
        guard !isScanning, let result, !result.wasCancelled,
              let scannedAt, let treeRootPath
        else { return nil }
        return (treeRootPath, result, scannedAt)
    }

    /// Takes the tree on screen down once it is past the limit, at a
    /// selection — the user's own act, so nothing is pulled away under their
    /// eyes, which is why `purgeExpiredCache` leaves this tree alone. Without
    /// it the location the user moves to would be blank with no word of why,
    /// and re-selecting the tree's own location would bring it straight back.
    /// The window falls back to "Prêt à analyser", which names the date.
    private func retireExpiredTree() {
        guard let tree = finishedTree, isExpired(tree.date) else { return }
        Preferences.shared.noteExpired(root: tree.root, scannedAt: tree.date)
        discardSavedScan(of: tree.root)

        anchor = 0
        trail = [0]
        othersScope = nil
        rows = []
        selection = []
        result = nil
        partialStore = nil
        resetSearch()
        junkTask?.cancel()
        junkReport = nil
        junkPhase = .idle
        junkSelection = []
        largeFilesTask?.cancel()
        largeFiles = nil
        largeFilesPhase = .idle
        resetDuplicates()
        lastDeletion = nil
        undoSizes = [:]
        deletionMessage = nil
        scanID += 1
        rootPath = nil
        treeRootPath = nil
        scannedAt = nil
        phase = .idle
        treeDidChange()
    }

    /// The tree on screen is older than a day: worth saying, not worth hiding.
    var isOld: Bool {
        guard let scannedAt else { return false }
        return Date().timeIntervalSince(scannedAt) > 86_400
    }

    /// For the empty screen: the expired analysis that used to cover the
    /// selected location, and the name of the folder it was taken from when
    /// that is a parent rather than the location itself.
    var expiredAnalysis: (date: Date, parentName: String?)? {
        guard let selectedRoot else { return nil }
        let expired = Preferences.shared.expiredScans
        if let date = expired[selectedRoot] { return (date, nil) }
        let covering = expired.keys
            .filter { $0 == "/" || selectedRoot.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        guard let root = covering, let date = expired[root] else { return nil }
        return (date, QuickLocation.displayName(of: root))
    }

    /// Drops cached trees past the limit, files included. Never touches the
    /// tree on screen: it only leaves when the user moves on, so the limit
    /// cannot pull figures away from under them.
    private func purgeExpiredCache() {
        let expired = cache.filter { isExpired($0.scan.date) }
        guard !expired.isEmpty else { return }
        cache.removeAll { isExpired($0.scan.date) }
        for entry in expired {
            Preferences.shared.noteExpired(root: entry.path, scannedAt: entry.scan.date)
            discardSavedScan(of: entry.path)
        }
    }

    /// True when the sidebar points somewhere that has not been analysed.
    var needsScan: Bool {
        guard let selectedRoot else { return false }
        return selectedRoot != rootPath
    }

    /// Starts the analysis the selection is waiting on.
    func startSelectedScan() {
        guard let selectedRoot else { return }
        scan(path: selectedRoot)
    }

    /// Re-scans the current root from disk, discarding what is on screen.
    ///
    /// A location borrowed from a bigger tree is walked on its own: the bigger
    /// tree goes back to the cache untouched, dated as it was, and the fresher
    /// of the two is what the location shows from then on.
    func rescan() {
        guard let rootPath else { return }
        scan(path: rootPath, force: true)
    }

    var canRescan: Bool { rootPath != nil && !isScanning }

    /// Parks the finished tree we are leaving so returning to it is instant.
    ///
    /// A cancelled scan is never cached: it is a partial tree, and silently
    /// serving it later as if it were complete would under-report.
    private func stashCurrentScan() {
        guard let result, let treeRootPath, let scannedAt,
              !result.wasCancelled
        else { return }
        cache.removeAll { $0.path == treeRootPath }
        cache.append((treeRootPath, CachedScan(result: result, date: scannedAt)))
        while cache.count > Self.cacheLimit {
            // The boot volume's tree answers for every folder on it, so two
            // small scans must not push it out: it goes last.
            let evicted = cache.remove(at: cache.firstIndex { $0.path != "/" } ?? 0)
            // Its file goes with it. Nothing in memory would keep it in step
            // with later deletions, so it could only come back stale.
            discardSavedScan(of: evicted.path)
        }
    }

    /// Where a finished tree that holds a location lives.
    private enum TreeHolder {
        case onScreen
        case cached(index: Int)
    }

    /// The freshest finished tree in memory that holds `path` — scanned from
    /// there, or from a folder above it — and the node it is at.
    ///
    /// A cancelled tree never qualifies, for the reason it is never cached. A
    /// folder the bigger walk did not go into, could not open, or that has
    /// since gone to the Trash would show up empty or wrong, so for those the
    /// location waits for a walk of its own. The scanned root itself is always
    /// honoured, as it was before trees were shared.
    private func tree(holding path: String) -> (holder: TreeHolder, node: Int32, date: Date)? {
        // The scanner resolves its root, so a store names its folders by their
        // real path; asking with the sidebar's spelling has to do the same.
        let resolved = realpath(path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? path
        var best: (holder: TreeHolder, node: Int32, date: Date)?
        func consider(_ holder: TreeHolder, _ tree: ScanResult, _ date: Date) {
            guard !tree.wasCancelled, !isExpired(date),
                  best.map({ date > $0.date }) ?? true,
                  let node = tree.store.node(atPath: resolved)
                      ?? tree.store.node(atPath: path)
            else { return }
            if node != 0 {
                let flags = tree.store.flags[Int(node)]
                guard flags.contains(.directory),
                      !flags.contains(.notDescended),
                      !flags.contains(.unreadable),
                      !tree.store.isEffectivelyDeleted(node)
                else { return }
            }
            best = (holder, node, date)
        }
        if !isScanning, let result, let scannedAt {
            consider(.onScreen, result, scannedAt)
        }
        for (index, entry) in cache.enumerated() {
            consider(.cached(index: index), entry.scan.result, entry.scan.date)
        }
        return best
    }

    /// Puts a location on screen from a tree already in memory — the one on
    /// screen, re-anchored, or one brought back from the cache.
    private func show(
        _ found: (holder: TreeHolder, node: Int32, date: Date), at path: String
    ) {
        if case .cached(let index) = found.holder {
            // Out of the cache before the tree we leave goes in, so the index
            // still points at the right entry and the two never share a slot.
            let entry = cache.remove(at: index)
            stashCurrentScan()
            result = entry.scan.result
            treeRootPath = entry.path
            scannedAt = entry.scan.date
        }
        // A scan may still be running — leaving Cleanup mid-walk lands here —
        // and letting it finish would drop its tree on top of the restored one.
        scanTask?.cancel()
        scanTask = nil
        junkTask?.cancel()
        anchor = found.node
        trail = [found.node]
        othersScope = nil
        rows = []
        selection = []
        partialStore = nil
        resetSearch()
        junkReport = nil
        junkPhase = .idle
        junkSelection = []
        largeFilesTask?.cancel()
        largeFiles = nil
        largeFilesPhase = .idle
        resetDuplicates()
        // The undo's exact sizes are keyed by node, in the tree being left.
        lastDeletion = nil
        undoSizes = [:]
        deletionMessage = nil
        // Bumped even when the tree stays: everything keyed on it — duplicates,
        // the extract, the charts' geometry — describes the old location.
        scanID += 1
        rootPath = path
        phase = .loaded
        treeDidChange()
    }

    /// When the location on screen is borrowed from a bigger tree, how the
    /// sidebar names where that tree was scanned from.
    var borrowedFromName: String? {
        guard anchor != 0, let treeRootPath else { return nil }
        return QuickLocation.displayName(of: treeRootPath)
    }

    /// Folders that could not be opened, within the location on screen. A
    /// borrowed location must not report the whole disk's.
    var unreadablePaths: [String] {
        guard let result else { return [] }
        guard anchor != 0, let store else { return result.unreadablePaths }
        let prefix = store.path(of: anchor) + "/"
        return result.unreadablePaths.filter { $0.hasPrefix(prefix) }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        guard isScanning else { return }
        // Keep what was found: a cancelled scan of a huge folder is still worth
        // looking at, and throwing it away would punish an impatient user.
        if let partial = partialStore, !partial.isEmpty {
            result = ScanResult(
                store: partial, unreadablePaths: [],
                filesSeen: 0, directoriesSeen: 0,
                duration: 0, wasCancelled: true
            )
            partialStore = nil
            phase = .loaded
            treeDidChange()
            // A cancelled scan still ends one: same hand-off as a finished scan.
            if presentation == .cleanup, rootPath == "/" { rescanJunk() }
        } else {
            phase = .idle
            rows = []
        }
    }

    private func apply(_ progress: ScanProgress) {
        guard isScanning, !progress.isFinished else { return }
        phase = .scanning(progress)
    }

    private func apply(partial tree: NodeStore) {
        guard isScanning else { return }
        partialStore = tree
        treeDidChange()
    }

    // MARK: - Navigation

    func enter(_ node: Int32) {
        guard canEnter(node) else { return }
        // Entering something found inside an "others" slice leaves the slice
        // behind: we are in a real folder now.
        othersScope = nil
        trail.append(node)
        selection = []
        refreshRows()
    }

    /// Steps into an aggregated slice, showing only what it stood for.
    func enterOthers(_ nodes: [Int32]) {
        guard !nodes.isEmpty else { return }
        othersScope = nodes
        selection = []
        refreshRows()
    }

    func goUp() {
        // The slice is the innermost level, so it is what a step up leaves.
        if othersScope != nil {
            othersScope = nil
            selection = []
            refreshRows()
            return
        }
        guard trail.count > 1 else { return }
        trail.removeLast()
        selection = []
        refreshRows()
    }

    var canGoUp: Bool { othersScope != nil || trail.count > 1 }

    /// Total of what an entered "others" slice holds, for the centre label.
    var scopeSize: Int64 {
        guard let othersScope else { return size(of: currentNode) }
        return othersScope.reduce(0) { $0 + size(of: $1) }
    }

    var scopeFileCount: Int32 {
        guard let othersScope, let store else { return 0 }
        return othersScope.reduce(0) { $0 + store.fileCount[Int($1)] }
    }

    /// Navigates the tree to a node, opening every folder above it.
    ///
    /// Used from the cleanup list, where a finding is a path with no relation to
    /// where the user currently stands.
    /// `selectingInParent` is what a duplicate folder card asks for: the
    /// question is "where does this copy live", and stepping *into* it answers
    /// a different one while replacing the list the user was working in.
    func reveal(_ node: Int32, selectingInParent: Bool = false) {
        guard let store, node >= 0, Int(node) < store.count else { return }
        othersScope = nil
        trail = ancestry(of: node)

        // Standing *inside* a file is not a thing, and neither is standing
        // inside a folder the scanner collapsed: show it selected in its parent.
        // An empty folder is openable but has nothing to show, so it belongs
        // with them — pointing at it among its siblings says more than dropping
        // the user into "Dossier vide".
        if hasVisibleContents(node), !selectingInParent || trail.count <= 1 {
            selection = []
        } else {
            trail.removeLast()
            selection = [node]
        }
        presentation = lastBrowsingPresentation
        refreshRows()
    }

    /// Jumps to a breadcrumb entry, dropping everything below it.
    func goTo(depth: Int) {
        guard depth >= 0, depth < trail.count - 1 else { return }
        othersScope = nil
        trail.removeSubrange((depth + 1)...)
        selection = []
        refreshRows()
    }

    /// Path from the anchor down to `node`, which is what `trail` is. A node
    /// outside the location has no place in it, and gets the anchor alone.
    private func ancestry(of node: Int32) -> [Int32] {
        guard let store, node >= 0, Int(node) < store.count else { return [anchor] }
        var ancestors: [Int32] = []
        var current = node
        while current != anchor {
            guard current != 0 else { return [anchor] }
            ancestors.append(current)
            current = store.parent[Int(current)]
        }
        ancestors.append(anchor)
        return ancestors.reversed()
    }

    // MARK: - Reading

    /// Size to *show* for a node, which under a filter is only the part of it
    /// that matched. The single place the rest of the app reads a size from, so
    /// the rows, the charts, the status bar and the inspector cannot disagree.
    func size(of node: Int32) -> Int64 {
        guard let store else { return 0 }
        return store.size(of: node, useLogical: useLogicalSize, through: searchMask)
    }

    /// Size a node really is, whatever is being searched for.
    ///
    /// What anything describing an *item* rather than the view has to report:
    /// the inspector sits above a "move to Trash" button, and a filtered figure
    /// there would understate what is about to go.
    func trueSize(of node: Int32) -> Int64 {
        guard let store else { return 0 }
        return store.size(of: node, useLogical: useLogicalSize, through: nil)
    }

    /// An entered "others" slice as the views should draw it: what the
    /// aggregation stood for, minus whatever a deletion or a filter has taken
    /// out of it since.
    var visibleOthersScope: [Int32]? {
        guard let othersScope, let store else { return othersScope }
        return othersScope.filter {
            !store.isEffectivelyDeleted($0) && (searchMask?.keeps($0) ?? true)
        }
    }

    /// Records that the tree itself changed, not just where we are standing in
    /// it. Anything derived from the whole store — the search mask above all —
    /// keys off `contentVersion` so that walking around costs nothing.
    private func treeDidChange() {
        contentVersion += 1
        refreshRows()
    }

    private func refreshRows() {
        treeVersion += 1
        guard let store else { rows = []; return }
        if othersScope != nil {
            // Already ordered largest first by the layout that built the slice.
            rows = visibleOthersScope ?? []
        } else {
            rows = Signposts.measure("refreshRows") {
                store.childrenSortedBySize(
                    of: currentNode, useLogical: useLogicalSize,
                    through: searchMask
                )
            }
        }
        // Effectively, not literally: trashing a folder leaves the flag on the
        // folder alone, and a file selected inside it is just as gone.
        selection = selection.filter { !store.isEffectivelyDeleted($0) }
    }

    // MARK: - Deletion

    /// Builds the plan the confirmation sheet describes, for whatever is picked.
    func requestDeletion() { requestDeletion(selection) }

    /// Builds the plan the confirmation sheet describes. Nothing touches the
    /// filesystem until `confirmDeletion` runs.
    ///
    /// The set is a parameter rather than the selection itself because a menu
    /// built with `contextMenu(forSelectionType:)` is handed the rows the
    /// *table* settled on: right-clicking an unselected row acts on that row
    /// alone. The call sites used to force the two to agree by assigning the
    /// selection first, which the table now does by itself — and doing it twice
    /// meant a right-click quietly rewrote a selection it had no business
    /// touching.
    func requestDeletion(_ nodes: Set<Int32>) {
        guard let store, !nodes.isEmpty else { return }
        var plan = DeletionPlan(
            requests: [], names: [], totalBytes: 0, cautions: [], refused: []
        )

        // Whatever is already going to the Trash on its own. A request nested
        // inside one of these is dropped: trashing the folder takes it along,
        // and the request that follows would then fail on a path that no
        // longer exists — while its bytes had already been counted twice in
        // the recap. Reachable by hand (a folder and a file inside it, ticked
        // together in the tree) and the normal case once a folder duplicate
        // and a file duplicate under it are both marked.
        //
        // `nodes.sorted()` is what makes the single pass enough: the store
        // appends children after their parent, so an ancestor is always seen
        // before its descendants.
        var claimed: Set<Int32> = []

        for node in nodes.sorted() {
            let path = store.path(of: node)
            let name = store.name(of: node)
            if FolderCoverage.hasAncestor(of: node, in: claimed, store: store) {
                continue
            }
            let verdict = DenyList.verdict(for: path)
            if case .forbidden(let reason) = verdict {
                plan.refused.append("\(name) — \(reason)")
                continue
            }
            if case .caution(let reason) = verdict {
                plan.cautions.append("\(name) — \(reason)")
            }
            // The tree may be days old: make sure the path still names what
            // was measured. Extra hard links are stored as 0 bytes, so their
            // size cannot be compared — only their date.
            var bytes = store.totalAlloc[Int(node)]
            let isDuplicateLink = store.flags[Int(node)].contains(.hardlinkDuplicate)
            switch DiskCheck.verdict(
                path: path,
                isDirectory: store.isDirectory(node),
                logical: isDuplicateLink ? nil : store.totalLogical[Int(node)],
                modified: store.modTime[Int(node)]
            ) {
            case .missing:
                // Not enqueued, so it does not claim its subtree either.
                plan.refused.append("\(name) — n'existe plus sur le disque")
                continue
            case .changed(let alloc):
                plan.cautions.append("\(name) — modifié depuis l'analyse")
                bytes = alloc
            case .unchanged:
                break
            }
            // Only what is actually enqueued claims its subtree: a folder the
            // deny list refused is staying put, so the file inside it is still
            // the user's to delete.
            claimed.insert(node)
            plan.requests.append(.init(node: node, path: path, bytes: bytes))
            plan.names.append(name)
            plan.totalBytes += bytes
        }

        guard !plan.requests.isEmpty || !plan.refused.isEmpty else { return }
        offer(plan)
    }

    /// Builds a plan from paths that were never part of any scanned tree —
    /// the Reboot tool measures /private/var/folders itself, scan or no scan.
    func requestDeletion(outOfTree items: [(name: String, path: String, bytes: Int64)]) {
        guard !items.isEmpty else { return }
        var plan = DeletionPlan(
            requests: [], names: [], totalBytes: 0, cautions: [], refused: []
        )

        for item in items {
            let verdict = DenyList.verdict(for: item.path)
            if case .forbidden(let reason) = verdict {
                plan.refused.append("\(item.name) — \(reason)")
                continue
            }
            if case .caution(let reason) = verdict {
                plan.cautions.append("\(item.name) — \(reason)")
            }
            plan.requests.append(.init(node: nil, path: item.path, bytes: item.bytes))
            plan.names.append(item.name)
            plan.totalBytes += item.bytes
        }

        guard !plan.requests.isEmpty || !plan.refused.isEmpty else { return }
        offer(plan)
    }

    /// Presents a plan, once the volumes it touches have said whether their
    /// trash works.
    ///
    /// Immediate for the ordinary case, which is everything on the volume that
    /// holds the home folder: its trash is `~/.Trash`, one rename away, and no
    /// probe could tell us anything we do not already know. `statfs` has no I/O
    /// behind it, so asking it per request costs microseconds here. Probing a
    /// foreign volume is another matter — it writes a file, trashes it and
    /// reads it back, which on a sleeping external disk is not a button press's
    /// worth of time — so that path steps aside and presents when it lands.
    private func offer(_ plan: DeletionPlan) {
        deletionRequestID += 1
        let id = deletionRequestID
        let home = VolumeTrashProbe.homeMountPoint()
        let foreign = plan.requests.contains {
            VolumeTrashProbe.mount(of: $0.path)?.point != home
        }
        guard foreign else { deletionPlan = plan; return }

        let paths = plan.requests.map(\.path)
        Task {
            let survey = await Task.detached {
                VolumeTrashProbe.survey(paths: paths)
            }.value
            // A survey that lands after the user asked for something else, or
            // changed their mind, describes a batch that no longer exists.
            guard id == deletionRequestID else { return }
            deletionPlan = plan.marking(survey)
        }
    }

    /// The sheet's way out.
    ///
    /// A method rather than `deletionPlan = nil` at the call site, so that a
    /// volume survey still in flight cannot re-present what was just dismissed.
    func cancelDeletion() {
        deletionRequestID += 1
        deletionPlan = nil
    }

    /// `excluding` names the requests the user pulled back out on the recap
    /// sheet, by index into the plan — the plan itself cannot be mutated
    /// while the sheet is up without re-presenting it.
    func confirmDeletion(excluding excluded: Set<Int> = []) async {
        // No store guard: an out-of-tree plan is deletable before any scan.
        guard let plan = deletionPlan else { return }
        deletionPlan = nil

        // A node is an index into one tree. The plan was drawn before the
        // volume survey and the sheet, and a location served by another tree
        // may have been shown since: each node has to still name its path.
        let requests = plan.requests.enumerated()
            .filter { !excluded.contains($0.offset) }
            .map(\.element)
            .map {
                SafeDeleter.Request(
                    node: liveNode($0.node, at: $0.path), path: $0.path,
                    bytes: $0.bytes, permanent: $0.permanent
                )
            }
        guard !requests.isEmpty else { return }

        // Capture sizes first: markDeleted zeroes them, and undo needs them.
        // Only for requests that came from the tree — an uninstaller's leftovers
        // have no node, and feeding a made-up index to the roll-up would corrupt
        // every ancestor's total.
        var sizes: [Int32: (alloc: Int64, logical: Int64, files: Int32)] = [:]
        if let store {
            for request in requests {
                guard let node = request.node else { continue }
                let index = Int(node)
                sizes[node] = (
                    store.totalAlloc[index], store.totalLogical[index],
                    store.fileCount[index]
                )
            }
        }
        let treeID = scanID
        let report = await delete(requests)
        // The user may have moved to a location served by another tree while
        // the deleter ran. The report's nodes index the old one then: they are
        // out of bounds or name something else, and a wrong mark would now be
        // saved to disk for days. By path only, and no exact undo sizes.
        let sameTree = scanID == treeID

        let removed = propagateDeletion(report.trashed, trustingNodes: sameTree)
        // Acting on a folder now means having opened it, so the deleted node is
        // often the one under our feet. Climb out before it becomes a view of
        // something that no longer exists.
        if let index = trail.firstIndex(where: removed.contains) {
            trail.removeSubrange(max(1, index)...)
        }
        // Undo only where undo exists. An outright removal has nothing to come
        // back from, and a banner offering to put one back would answer
        // "Élément supprimé sans passer par la corbeille." to every item it
        // touched — the reasoning `reportSnapshotOutcome` applies wholesale.
        let restorableNodes = Set(report.restorable.compactMap(\.node))
        undoSizes = sameTree ? sizes.filter { restorableNodes.contains($0.key) } : [:]
        lastDeletion = report.restorable.isEmpty ? nil : report
        remember(report.trashed)
        present(report)
        selection = []
        junkSelection = []
        deletionEpoch += 1
        treeDidChange()
        refreshJunkIfShown()
    }

    func undoLastDeletion() async {
        guard let report = lastDeletion else { return }
        // Taken now, and the banner's button with them: a second press must
        // not restore twice, and a deletion made while this one is put back
        // brings an undo of its own that the end of this one must not erase.
        let recorded = undoSizes
        lastDeletion = nil
        undoSizes = [:]
        let treeID = scanID
        // Only what reached a trash. Handing `restore` an item that was removed
        // outright would count it as a restoration failure, and the message
        // would report a loss on something nobody ever promised to bring back.
        let items = report.restorable
        let failures = await Task.detached { SafeDeleter.restore(items) }.value

        let failedPaths = Set(failures.map(\.path))
        // The exact sizes belong to the tree that was on screen at the
        // deletion. If another one is shown now, `item.node` indexes the wrong
        // tree: the exact path is skipped and `reinstate` finds the items by
        // path instead.
        let sameTree = scanID == treeID
        for item in items where sameTree && !failedPaths.contains(item.originalPath) {
            // Out-of-tree items restore on disk like any other; there is simply
            // no roll-up to put back.
            if let node = item.node, let sizes = recorded[node] {
                result?.store.unmarkDeleted(
                    node, alloc: sizes.alloc,
                    logical: sizes.logical, files: sizes.files
                )
                // No longer `.deleted`, so `reinstate` below passes them by
                // and would not mark the tree changed on their account.
                if let root = treeRootPath { unsavedRoots.insert(root) }
            }
        }
        // The on-screen tree went back with its exact sizes above; the same
        // paths may live in the cached trees, which have no such record.
        await reinstate(
            items.filter { !failedPaths.contains($0.originalPath) }
                .map(\.originalPath)
        )
        needsAppManagement = false
        // What went back is no longer in the trash, so it leaves the ledger too
        // — otherwise the Corbeille tool would offer to restore it a second
        // time, onto a path that is now occupied.
        forget(trashPaths: items
            .filter { !failedPaths.contains($0.originalPath) }
            .compactMap(\.trashPath))
        // Success needs no words: the sidebar's count goes down.
        deletionMessage = failures.isEmpty
            ? nil
            : "\(failures.count) élément(s) n'ont pas pu être restaurés."
        deletionEpoch += 1
        treeDidChange()
        refreshJunkIfShown()
    }

    /// `node` if it still names `path` in the tree on screen, else nil. A
    /// node is only an index, and one taken before an `await` may come from a
    /// tree that has been swapped out since — out of bounds, or another item.
    private func liveNode(_ node: Int32?, at path: String) -> Int32? {
        guard let node, let store, node >= 0, Int(node) < store.count,
              store.path(of: node) == path
        else { return nil }
        return node
    }

    // MARK: - Keeping every tree in step

    /// Roots (`treeRootPath` or a cache key) whose tree has changed since it
    /// was last saved. Only maintained here; the writer drains it.
    private var unsavedRoots: Set<String> = [] {
        didSet { updateTerminationHold() }
    }

    /// Marks trashed items deleted in every tree in memory, not just the one on
    /// screen. A location can be shown from a bigger tree (~/Downloads inside
    /// the "/" tree), so the same path may live in several trees, and trees now
    /// outlive the app: one left untouched would keep counting deleted files.
    /// `markDeleted` is idempotent, so an item found twice costs nothing.
    ///
    /// `trustingNodes` is false when the tree on screen may not be the one the
    /// items' nodes were taken from; they are then found by path alone.
    /// Returns the on-screen nodes it marked.
    @discardableResult
    private func propagateDeletion(_ items: [TrashedItem], trustingNodes: Bool) -> Set<Int32> {
        defer { scheduleSave() }
        if isLoadingSavedScans {
            editsDuringLoad.append(.trashed(items.map(\.originalPath)))
        }
        var marked: Set<Int32> = []
        if result != nil {
            for item in items {
                guard let node = (trustingNodes ? item.node : nil)
                    ?? result?.store.node(atPath: item.originalPath)
                else { continue }
                result?.store.markDeleted(node)
                marked.insert(node)
            }
            if !marked.isEmpty, let root = treeRootPath { unsavedRoots.insert(root) }
        }
        for index in cache.indices {
            var touched = false
            for item in items {
                guard let node = cache[index].scan.result.store
                    .node(atPath: item.originalPath)
                else { continue }
                cache[index].scan.result.store.markDeleted(node)
                touched = true
            }
            if touched { unsavedRoots.insert(cache[index].path) }
        }
        return marked
    }

    /// Brings put-back items back into every tree in memory that still holds
    /// them as deleted, measuring each from disk.
    ///
    /// The measuring is disk work — a package or a collapsed folder has to be
    /// walked whole, and Xcode.app is a few hundred thousand files — so it runs
    /// once per path, off the main actor, and only the arithmetic on the trees
    /// comes back here. A folder is walked only where some tree has no
    /// children to add up for it; the saved trees still being read are not
    /// known yet, so while they load every folder is walked for them.
    ///
    /// The banner's undo reinstates the on-screen nodes first, with their exact
    /// recorded sizes. Those are no longer `.deleted` when this runs, so they
    /// are left alone here without being named.
    private func reinstate(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        let unknownTrees = isLoadingSavedScans || !hasLoadedSavedScans
        let walked = Set(paths.filter { unknownTrees || needsContents($0) })
        let options = Preferences.shared.scanOptions()
        let measured = await Task.detached(priority: .userInitiated) {
            paths.map { path in
                (path: path, size: NodeStore.remeasure(
                    path, withContents: walked.contains(path), options: options))
            }
        }.value
        applyReinstated(measured)
    }

    /// True when a tree in memory holds `path` as deleted and has no children
    /// under it to rebuild its size from.
    private func needsContents(_ path: String) -> Bool {
        func needs(_ store: NodeStore) -> Bool {
            guard let node = store.node(atPath: path) else { return false }
            return store.flags[Int(node)].contains(.deleted)
                && store.needsContentsToReinstate(node)
        }
        if let result, needs(result.store) { return true }
        return cache.contains { needs($0.scan.result.store) }
    }

    /// The main-actor half of `reinstate`. By path, in every tree: the trees in
    /// memory may have changed while the measuring ran.
    ///
    /// Reads each store through its property every time instead of binding it
    /// to a local, as `replay` does: a local copy alive across `unmarkDeleted`
    /// would make every put-back duplicate the whole store.
    private func applyReinstated(_ measured: [(path: String, size: NodeStore.Remeasured?)]) {
        defer { scheduleSave() }
        if isLoadingSavedScans { editsDuringLoad.append(.reinstated(measured)) }
        if result != nil {
            var touched = false
            for (path, size) in measured {
                guard let size,
                      let node = result?.store.node(atPath: path),
                      result?.store.flags[Int(node)].contains(.deleted) == true,
                      let sizes = result?.store.reinstatedSizes(of: node, from: size)
                else { continue }
                result?.store.unmarkDeleted(
                    node, alloc: sizes.alloc,
                    logical: sizes.logical, files: sizes.files
                )
                touched = true
            }
            if touched, let root = treeRootPath { unsavedRoots.insert(root) }
        }
        for index in cache.indices {
            var touched = false
            for (path, size) in measured {
                guard let size,
                      let node = cache[index].scan.result.store.node(atPath: path),
                      cache[index].scan.result.store.flags[Int(node)].contains(.deleted),
                      let sizes = cache[index].scan.result.store
                          .reinstatedSizes(of: node, from: size)
                else { continue }
                cache[index].scan.result.store.unmarkDeleted(
                    node, alloc: sizes.alloc,
                    logical: sizes.logical, files: sizes.files
                )
                touched = true
            }
            if touched { unsavedRoots.insert(cache[index].path) }
        }
    }

    func dismissDeletionMessage() {
        deletionMessage = nil
        needsAppManagement = false
    }

    /// Empties the trash through the Finder: it owns the per-volume trash
    /// folders and their "put back" records, and TCC would deny us direct
    /// access to `~/.Trash` anyway.
    func emptyTrash() async {
        deletionMessage = nil
        needsAppManagement = false
        let success = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = [
                "-e", "tell application \"Finder\" to empty trash",
            ]
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch {
                return false
            }
        }.value
        if success {
            // The trashed items are gone for good; keeping the undo around
            // would offer a restoration that cannot happen.
            lastDeletion = nil
            undoSizes = [:]
            // Verified against the trash rather than cleared outright. The
            // Finder reports success while leaving behind what it could not
            // remove — a stranded system container is the case in point — and
            // that item is the one whose record matters most. Retiring the
            // ledger wholesale would erase it precisely then.
            await refreshRestorable()
            deletionMessage = restorable.isEmpty
                ? nil
                : "Corbeille vidée — \(restorable.count) élément(s) ont résisté et restent restaurables ici."
            deletionEpoch += 1
        } else {
            // The Finder balks at items it cannot remove — a stranded system
            // container is the usual one. The ledger is re-read rather than
            // cleared: what survived is still restorable, and saying so is the
            // whole point of the tool.
            await refreshRestorable()
            deletionMessage = restorable.isEmpty
                ? "Le Finder n'a pas pu vider la corbeille."
                : "Le Finder n'a pas pu vider la corbeille — \(restorable.count) élément(s) y sont encore, restaurables depuis « Corbeille »."
        }
    }

    // MARK: - Saved scans

    /// A change made to the trees in memory while the saved ones were still
    /// being read, kept by path so it can be replayed on them once they arrive.
    private enum TreeEdit {
        case trashed([String])
        /// With the sizes measured for the trees in memory, so a replay does
        /// no disk work on the main actor.
        case reinstated([(path: String, size: NodeStore.Remeasured?)])
    }

    private var hasLoadedSavedScans = false
    private var isLoadingSavedScans = false
    private var editsDuringLoad: [TreeEdit] = []
    /// The pending debounced write, cancelled and replaced on every change.
    private var saveTask: Task<Void, Never>?
    /// Vault jobs queued and not yet done. With `unsavedRoots`, what decides
    /// whether the app may still be killed without warning.
    private var pendingVaultJobs = 0 {
        didSet { updateTerminationHold() }
    }
    private var holdsTermination = false

    /// Every write and removal goes through one serial queue rather than a
    /// detached task each. Order is the point: two saves of the same root, or a
    /// save and the removal that follows an eviction, must land in the order
    /// they were decided, or an older tree overwrites a newer one and an
    /// evicted file comes back. A queue also lets the final flush wait for
    /// whatever is still in flight, which a fire-and-forget task cannot.
    private static let vaultQueue = DispatchQueue(
        label: "app.silt.mac.scan-vault", qos: .utility)

    /// Reads back the scans saved by earlier launches into the cache, and puts
    /// the selected location on screen if one of them holds it.
    ///
    /// Reading takes a while on a big tree, and the user may start working in
    /// the meantime. Nothing they did is overridden: a tree already in memory
    /// wins over its saved copy, and deletions made during the read are
    /// replayed on what arrives.
    func loadSavedScans() {
        guard !hasLoadedSavedScans else { return }
        hasLoadedSavedScans = true
        isLoadingSavedScans = true
        Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) {
                ScanVault.loadAll()
            }.value
            self?.adopt(saved)
        }
    }

    private func adopt(_ saved: [SavedScan]) {
        isLoadingSavedScans = false
        let edits = editsDuringLoad
        editsDuringLoad = []

        // Every reason to leave a saved scan on disk rather than bring it back
        // is decided in this one loop.
        var vetted: [SavedScan] = []
        for scan in saved {
            // Past the limit: not loaded, and its file goes — it could only
            // ever be refused again. Remembered so the empty screen can say so.
            // Before the check below, or the scan of a volume left unplugged
            // would be kept for ever.
            if isExpired(scan.scannedAt) {
                Preferences.shared.noteExpired(root: scan.rootPath, scannedAt: scan.scannedAt)
                discardSavedScan(of: scan.rootPath)
                continue
            }
            // An external volume that is not plugged in, a folder renamed: the
            // file is kept, since the volume may well come back.
            guard FileManager.default.fileExists(atPath: scan.rootPath) else { continue }
            vetted.append(scan)
        }

        var arrived: [(path: String, scan: CachedScan)] = []
        for scan in vetted.sorted(by: { $0.scannedAt < $1.scannedAt }) {
            // Memory wins: the tree on screen or being walked, or one already
            // cached, is at least as fresh as its saved copy and may carry
            // deletions the copy has not seen.
            if scan.rootPath == treeRootPath {
                // A walk of that root in flight, or one that was cancelled,
                // holds no finished tree to keep the file in step: drop it,
                // as `scan` does. A finished tree on screen saves over it.
                if finishedTree == nil { discardSavedScan(of: scan.rootPath) }
                continue
            }
            guard !cache.contains(where: { $0.path == scan.rootPath }),
                  !arrived.contains(where: { $0.path == scan.rootPath })
            else { continue }
            var tree = scan.result
            if Self.replay(edits, on: &tree) { unsavedRoots.insert(scan.rootPath) }
            arrived.append((scan.rootPath, CachedScan(result: tree, date: scan.scannedAt)))
        }
        // In front: the cache is ordered oldest first and evicts from the
        // front, and these predate everything this session has cached.
        cache.insert(contentsOf: arrived, at: 0)

        // Only on a window still waiting: a scan the user started, or a tree
        // they are already looking at, is not swapped out from under them.
        if result == nil, !isScanning, let selectedRoot,
           let found = tree(holding: selectedRoot) {
            show(found, at: selectedRoot)
        }

        // Over the limit, only what just arrived makes room — oldest first,
        // the boot volume last, as in `stashCurrentScan`. Its file goes too:
        // a tree left out of memory would miss this session's deletions.
        let arrivedRoots = Set(arrived.map(\.path))
        while cache.count > Self.cacheLimit {
            guard let index = cache.firstIndex(where: {
                arrivedRoots.contains($0.path) && $0.path != "/"
            }) ?? cache.firstIndex(where: { arrivedRoots.contains($0.path) })
            else { break }
            discardSavedScan(of: cache.remove(at: index).path)
        }
        scheduleSave()
    }

    /// Applies deletions and put-backs to a tree that was not in memory when
    /// they happened. By path, since node indices mean nothing across trees.
    /// Reads `result.store` afresh each time rather than holding a copy, which
    /// would make every mutation duplicate the whole store.
    private static func replay(_ edits: [TreeEdit], on result: inout ScanResult) -> Bool {
        var touched = false
        for edit in edits {
            switch edit {
            case .trashed(let paths):
                for path in paths {
                    guard let node = result.store.node(atPath: path) else { continue }
                    result.store.markDeleted(node)
                    touched = true
                }
            case .reinstated(let measured):
                for (path, size) in measured {
                    guard let size,
                          let node = result.store.node(atPath: path),
                          result.store.flags[Int(node)].contains(.deleted),
                          let sizes = result.store.reinstatedSizes(of: node, from: size)
                    else { continue }
                    result.store.unmarkDeleted(
                        node, alloc: sizes.alloc,
                        logical: sizes.logical, files: sizes.files
                    )
                    touched = true
                }
            }
        }
        return touched
    }

    /// Writes the changed trees after three quiet seconds. A batch deletion, or
    /// an undo right behind it, would otherwise rewrite a multi-megabyte file
    /// per step.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = nil
        guard !unsavedRoots.isEmpty else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            saveTask = nil
            // Counted before the roots are drained: emptying `unsavedRoots`
            // first would hand sudden termination back before the write that
            // carries them is even queued.
            pendingVaultJobs += 1
            let (scans, stale) = takeUnsavedScans()
            enqueueVaultJob(alreadyCounted: true) {
                for root in stale { ScanVault.remove(rootPath: root) }
                for scan in scans { ScanVault.save(scan) }
            }
        }
    }

    /// Last chance at quit: writes whatever is still unsaved, after anything
    /// already queued, and blocks until it is on disk. The main thread waiting
    /// is fine here — the app is going away, and there is no later moment.
    func flushUnsavedScans() {
        saveTask?.cancel()
        saveTask = nil
        // Holds sudden termination through the write below, which draining
        // `unsavedRoots` would otherwise release first. Never given back: the
        // app is terminating, and nothing comes after this write.
        pendingVaultJobs += 1
        let (scans, stale) = takeUnsavedScans()
        Self.vaultQueue.sync {
            for root in stale { ScanVault.remove(rootPath: root) }
            for scan in scans { ScanVault.save(scan) }
        }
    }

    /// Snapshots the unsaved trees on the main actor, so the write that follows
    /// works on values no deletion can reach. Only the roots captured here
    /// leave `unsavedRoots`: a deletion landing during the write marks its root
    /// again and is picked up by the next save.
    ///
    /// A root with no finished tree left — the one on screen was cancelled, or
    /// a forced rescan is under way — has a file that no longer agrees with
    /// what was deleted from it, and nothing complete to replace it with. That
    /// file is removed rather than left to come back stale.
    private func takeUnsavedScans() -> (scans: [SavedScan], stale: [String]) {
        var scans: [SavedScan] = []
        var stale: [String] = []
        for root in unsavedRoots {
            if let tree = finishedTree, tree.root == root {
                scans.append(SavedScan(rootPath: root, scannedAt: tree.date, result: tree.result))
            } else if let entry = cache.first(where: { $0.path == root }),
                      !entry.scan.result.wasCancelled {
                scans.append(SavedScan(
                    rootPath: root, scannedAt: entry.scan.date, result: entry.scan.result))
            } else {
                stale.append(root)
            }
        }
        unsavedRoots.subtract(scans.map(\.rootPath))
        unsavedRoots.subtract(stale)
        return (scans, stale)
    }

    /// Forgets a root's saved scan, in memory and on disk.
    private func discardSavedScan(of root: String) {
        // Queued before the root leaves `unsavedRoots`, for the same reason
        // `scheduleSave` counts its job first: the hold never lapses between.
        enqueueVaultJob { ScanVault.remove(rootPath: root) }
        unsavedRoots.remove(root)
    }

    /// `alreadyCounted` when the caller raised `pendingVaultJobs` itself, ahead
    /// of something that would otherwise release the termination hold.
    private func enqueueVaultJob(
        alreadyCounted: Bool = false, _ job: @escaping @Sendable () -> Void
    ) {
        if !alreadyCounted { pendingVaultJobs += 1 }
        Self.vaultQueue.async { [weak self] in
            job()
            Task { @MainActor in self?.pendingVaultJobs -= 1 }
        }
    }

    /// Silt declares sudden termination, so at logout or restart the system may
    /// kill it outright — no `willTerminate`, no flush. While a change is
    /// waiting to be written that would lose it, and the next launch would
    /// show trashed files as still there; so the permission is withdrawn for
    /// exactly that long.
    private func updateTerminationHold() {
        let needed = !unsavedRoots.isEmpty || pendingVaultJobs > 0
        guard needed != holdsTermination else { return }
        holdsTermination = needed
        let process = ProcessInfo.processInfo
        if needed {
            process.disableSuddenTermination()
            process.disableAutomaticTermination("Saving scans")
        } else {
            process.enableSuddenTermination()
            process.enableAutomaticTermination("Saving scans")
        }
    }

    // MARK: - The durable trash ledger

    /// Looks at the trash again: what it holds, and what has left it since.
    ///
    /// Only the looking happens off the main actor. The ledger is changed on
    /// it, through `forget`, like everywhere else: saving a copy filtered in
    /// the background would erase whatever was trashed in the meantime.
    func refreshRestorable() async {
        if !hasLoadedLedger {
            hasLoadedLedger = true
            restorable = TrashLedger.load()
        }
        let revision = ledgerRevision
        let known = restorable
        let (contents, gone, readable) = await Task.detached {
            let here = Set(TrashLedger.survivors(of: known).map(\.trashPath))
            return (
                TrashContents.items(),
                known.map(\.trashPath).filter { !here.contains($0) },
                TrashContents.isReadable()
            )
        }.value
        if readable != canReadTrash { canReadTrash = readable }
        // Something was trashed or put back meanwhile: this reading is already
        // out of date, and the next one is seconds away.
        guard revision == ledgerRevision else { return }

        // Compared first: this runs every few seconds, and assigning would
        // redraw the sidebar each time for nothing.
        if contents != trashContents { trashContents = contents }
        if !gone.isEmpty {
            forget(trashPaths: gone)
            // Emptied behind our back: the space is free, the gauges must move.
            deletionEpoch += 1
        }
    }

    /// Keeps the trash's count true while the window is open.
    ///
    /// A poll, because without Full Disk Access `~/.Trash` can be neither
    /// listed nor watched, while asking after each known item still works. One
    /// pass is a directory listing and a few `lstat`s.
    func watchTrash() async {
        while !Task.isCancelled {
            await refreshRestorable()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Puts back a selection from the Corbeille tool.
    ///
    /// Unlike the banner's undo there is no recorded size to put back — the
    /// nodes these came from belong to a scan that may no longer exist — so each
    /// tree in memory that still holds the path as deleted re-measures it from
    /// disk (`reinstate`). Restoring the file itself is identical either way.
    func restoreFromTrash(_ entries: [TrashLedgerEntry]) async {
        guard !entries.isEmpty else { return }
        let items = entries.map(\.item)
        let failures = await Task.detached { SafeDeleter.restore(items) }.value

        let failedPaths = Set(failures.map(\.path))
        forget(trashPaths: entries
            .filter { !failedPaths.contains($0.originalPath) }
            .map(\.trashPath))
        // A restore can fail because the item is no longer there to restore —
        // the trash was emptied since. Re-probing retires those too, instead of
        // leaving an entry that will fail the same way for ever.
        await refreshRestorable()

        await reinstate(
            entries.filter { !failedPaths.contains($0.originalPath) }
                .map(\.originalPath)
        )

        let restored = entries.count - failures.count
        var parts: [String] = []
        if let failure = failures.first {
            if restored > 0 { parts.append("\(restored) élément(s) restauré(s).") }
            let name = (failure.path as NSString).lastPathComponent
            parts.append(
                failures.count == 1
                    ? "Échec : \(name) — \(failure.reason)"
                    : "\(failures.count) échecs, dont \(name) — \(failure.reason)"
            )
        }
        deletionMessage = parts.isEmpty ? nil : parts.joined(separator: " ")
        needsAppManagement = false
        deletionEpoch += 1
        treeDidChange()
        refreshJunkIfShown()
    }

    /// Runs the deleter off the main actor, writing down what has reached the
    /// trash before the Finder is waited on: quit during that wait, and those
    /// items would otherwise be in no record, impossible to put back from here.
    private func delete(_ requests: [SafeDeleter.Request]) async -> DeletionReport {
        await Task.detached {
            SafeDeleter.delete(requests, beforeFinder: { items in
                Task { @MainActor in self.remember(items) }
            })
        }.value
    }

    /// Records what just went to the trash, so it survives the banner.
    private func remember(_ items: [TrashedItem]) {
        guard !items.isEmpty else { return }
        let entries = TrashLedger.record(
            items, at: Date(), into: TrashLedger.load()
        )
        TrashLedger.save(entries)
        restorable = entries
        ledgerRevision += 1
    }

    /// Retires trash paths whose items are no longer in the trash: put back,
    /// or emptied out of it.
    ///
    /// Never on a failed restore alone: that item is still sitting in the
    /// trash, and dropping it would strand it exactly as before.
    private func forget(trashPaths: [String]) {
        guard !trashPaths.isEmpty else { return }
        let kept = TrashLedger.forget(
            trashPaths: trashPaths, from: TrashLedger.load()
        )
        TrashLedger.save(kept)
        restorable = kept
        trashContents.subtract(trashPaths)
        ledgerRevision += 1
        // The quick undo must not offer what is no longer there to put back.
        if var report = lastDeletion {
            let gone = Set(trashPaths)
            report.trashed.removeAll { $0.trashPath.map(gone.contains) ?? false }
            lastDeletion = report.restorable.isEmpty ? nil : report
            if lastDeletion == nil {
                undoSizes = [:]
                messageOffersUndo = false
            }
        }
    }

    // MARK: - Uninstalling an application

    /// True for a node that is an application bundle.
    ///
    /// Tested on the name rather than `NodeFlags.package`, which does not tell
    /// `.app` from `.framework` and is not even set when the user turns on
    /// "descend into packages".
    func isApplication(_ node: Int32) -> Bool {
        guard let store, store.isDirectory(node) else { return false }
        return store.name(of: node).lowercased().hasSuffix(".app")
    }

    /// The inspector's route in: an application picked out of a scanned tree.
    func prepareUninstall(_ node: Int32) {
        guard let store, isApplication(node) else { return }
        prepareUninstall(appPath: store.path(of: node), node: node)
    }

    /// Gathers the bundle and its leftovers. Off the main actor: it stats every
    /// candidate under `~/Library`, which is far too much for a button press.
    ///
    /// The node is optional because the Applications view knows nothing of any
    /// tree — it lists `/Applications` itself, scan or no scan. Everything
    /// downstream was already built for that: `UninstallPlan.node` is optional,
    /// and `uninstall` only rolls a deletion back up when there is a node.
    func prepareUninstall(appPath path: String, node: Int32? = nil) {
        uninstallPhase = .preparing

        Task { [weak self] in
            let gathered = await Task.detached {
                () -> (AppBundle, [Leftover])? in
                guard let app = AppUninstaller.inspect(appPath: path) else {
                    return nil
                }
                return (app, AppUninstaller.leftovers(for: app))
            }.value

            guard let self else { return }
            uninstallPhase = .idle
            guard let (app, leftovers) = gathered else {
                deletionMessage = "« \((path as NSString).lastPathComponent) » n'est pas une application lisible."
                return
            }
            uninstallPlan = UninstallPlan(
                app: app, node: node, leftovers: leftovers,
                isRunning: RunningApps.isRunning(bundleID: app.bundleID)
            )
        }
    }

    /// Trashes the bundle and whichever leftovers were ticked.
    ///
    /// Goes through `SafeDeleter` like everything else, so the deny list still
    /// applies per path and the whole thing stays undoable. Never permanent:
    /// an app on a volume whose trash does not work is reported as stranded
    /// rather than erased — this sheet has no second confirmation to offer, and
    /// an uninstall is not the place to invent one.
    func uninstall(_ plan: UninstallPlan, keeping selected: Set<String>) async {
        // The plan's node was taken before the leftovers were gathered and the
        // sheet was up; another tree may be on screen since.
        let node = liveNode(plan.node, at: plan.app.path)
        var requests: [SafeDeleter.Request] = [
            .init(node: node, path: plan.app.path, bytes: plan.app.bytes)
        ]
        for leftover in plan.leftovers where selected.contains(leftover.path) {
            // No node: these were never part of the scanned tree.
            requests.append(
                .init(node: nil, path: leftover.path, bytes: leftover.bytes)
            )
        }
        uninstallPlan = nil

        var sizes: [Int32: (alloc: Int64, logical: Int64, files: Int32)] = [:]
        if let node, let store {
            let index = Int(node)
            sizes[node] = (
                store.totalAlloc[index], store.totalLogical[index],
                store.fileCount[index]
            )
        }

        let treeID = scanID
        let report = await delete(requests)
        // As in `confirmDeletion`: a tree swapped in meanwhile makes the
        // report's node an index into the wrong one.
        let sameTree = scanID == treeID

        let removed = propagateDeletion(report.trashed, trustingNodes: sameTree)
        if let index = trail.firstIndex(where: removed.contains) {
            trail.removeSubrange(max(1, index)...)
        }
        undoSizes = sameTree ? sizes : [:]
        lastDeletion = report.trashed.isEmpty ? nil : report
        remember(report.trashed)
        present(report)
        selection = []
        deletionEpoch += 1
        treeDidChange()
        refreshJunkIfShown()
    }

    // MARK: - Cleanup

    /// Called by the Cleanup view when it appears. Computing the report is the
    /// view's own cost to pay, not the scan's.
    func ensureJunkReport() {
        // Only for the disk: the tool never reports on a lone folder. And not
        // while scanning — the report would describe a partial tree, and the
        // end of the scan hands over a fresh one anyway.
        guard rootPath == "/", junkReport == nil, junkPhase != .running,
              !isScanning
        else { return }
        rescanJunk()
    }

    /// "Caches et résidus" entry in the sidebar: the whole disk, every time.
    ///
    /// The tool is global by design — caches live under `~/Library`, `/Library`,
    /// `/private` — so it only ever speaks about the boot volume. A disk still
    /// in memory comes back for free; actually walking it stays behind the
    /// "Démarrer l'analyse" button, like every other view.
    func showCleanup() {
        presentation = .cleanup
        if rootPath != "/", tree(holding: "/") != nil {
            scan(path: "/") // In memory: shown instantly, no walk starts.
        }
    }

    var showsCleanup: Bool { presentation == .cleanup }

    /// "Redémarrage" entry in the sidebar. Unlike Cleanup it never scans:
    /// its two measurements are targeted and independent of any tree.
    func showReboot() { presentation = .reboot }

    var showsReboot: Bool { presentation == .reboot }

    /// "Applications" entry in the sidebar. Never scans either: the list walks
    /// `/Applications` on its own, so the tool works before any volume is read.
    func showApps() { presentation = .apps }

    var showsApps: Bool { presentation == .apps }

    /// "Snapshots" entry in the sidebar, and the purgeable line under every
    /// volume gauge. `volume` says which one to open on; nil keeps whatever
    /// the tool was already showing.
    func showSnapshots(volume: String?) {
        if let volume { snapshotVolumeRequest = volume }
        presentation = .snapshots
    }

    var showsSnapshots: Bool { presentation == .snapshots }

    func showTrash() { presentation = .trash }

    var showsTrash: Bool { presentation == .trash }

    /// The mount point the Snapshots view should scroll to on arrival. Set by
    /// the sidebar, cleared by the view once it has honoured it — the model
    /// carries the request rather than the answer, so nothing here needs to
    /// know whether the tool is even on screen.
    var snapshotVolumeRequest: String?

    /// After a deletion or an undo. Only worth redoing if a report is already on
    /// screen — otherwise the next visit to the Cleanup view will build it.
    private func refreshJunkIfShown() {
        guard junkReport != nil else { return }
        rescanJunk()
    }

    /// Runs the rule engine off the main actor.
    ///
    /// `NodeStore` is a struct of arrays and `Sendable`, so handing it to a
    /// detached task copies nothing while nobody mutates it.
    private func rescanJunk() {
        guard let store else {
            junkReport = nil
            junkPhase = .idle
            return
        }
        junkTask?.cancel()
        junkPhase = .running
        junkTask = Task { [weak self] in
            let report = await Task.detached {
                Signposts.measure("junkScan") {
                    JunkScanner.scan(store: store, root: 0)
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            junkReport = report
            junkPhase = .ready
            junkSelection = junkSelection.intersection(Set(report.findings.map(\.node)))
        }
    }

    // MARK: - Large files

    /// Called by the Files view when it appears and whenever its key changes.
    ///
    /// Not while scanning — the extract would describe a partial tree, and the
    /// key changes once more when the scan settles, which lands back here.
    /// Runs off the main actor exactly like `rescanJunk`, and for the same
    /// `NodeStore`-is-Sendable reason.
    func ensureLargeFiles() {
        guard presentation == .largeFiles, !isScanning, let store else {
            largeFilesTask?.cancel()
            largeFiles = nil
            largeFilesPhase = .idle
            return
        }
        // A mask on its way in will change the answer, and the key moves again
        // when it lands. Keeping the previous list beats flashing an unfiltered
        // one for the length of the debounce.
        guard searchPhase != .running else { return }
        largeFilesTask?.cancel()
        largeFilesPhase = .running
        let node = currentNode
        let useLogical = useLogicalSize
        let id = scanID
        // Captured once here rather than read per node: "now" drifting mid-walk
        // would make the cutoff mean something slightly different at each end
        // of the tree.
        let cutoff = largeFilesAgeFilter.cutoff()
        let filter = searchMask
        largeFilesTask = Task { [weak self] in
            let top = await Task.detached {
                Signposts.measure("largestFiles") {
                    LargestFiles.top(
                        in: store, under: node,
                        useLogical: useLogical, modifiedBefore: cutoff,
                        filter: filter
                    )
                }
            }.value
            // Indices only mean anything within the store they came from: a
            // result computed against the previous scan must die here.
            guard let self, !Task.isCancelled, self.scanID == id else { return }
            largeFiles = top
            // The extract's selection may only ever name files of the extract.
            // Arriving here from the tree with a folder picked would otherwise
            // leave the trash button armed on something nobody can see, and a
            // file that has dropped out of the top hundred would keep counting
            // towards the summary. The tick boxes this replaced could not go
            // stale — they were drawn per row — but a real selection can.
            selection.formIntersection(top)
            largeFilesPhase = .ready
        }
    }

    // MARK: - Duplicates

    /// Called by the Doublons view when it appears and whenever its key changes.
    ///
    /// Unlike its siblings this one does *not* run detached: the finder is a
    /// nonisolated async function, so it already executes off the main actor,
    /// and staying a child of `duplicatesTask` is what lets Annuler stop the
    /// disk reads mid-file instead of after the whole pass.
    func ensureDuplicates() {
        guard presentation == .duplicates, !isScanning, let store else {
            duplicatesTask?.cancel()
            duplicatesRunningKey = nil
            duplicates = nil
            duplicatesPhase = .idle
            duplicatesProgress = nil
            return
        }
        let key = duplicatesKey
        if let cached = duplicatesCache.first(where: { $0.key == key }) {
            duplicates = cached.result
            duplicatesPhase = .ready
            duplicatesProgress = nil
            return
        }
        // Already hashing the very scope the view asks about — landing back on
        // the view must rejoin that work, not throw its progress away.
        if duplicatesPhase == .running, duplicatesRunningKey == key { return }
        duplicatesTask?.cancel()
        duplicates = nil
        duplicatesPhase = .running
        duplicatesProgress = nil
        duplicatesRunningKey = key
        var options = DuplicateFinder.Options()
        options.minimumSize = key.thresholdBytes
        options.folderMinimumSize = key.folderThresholdBytes
        let node = key.node
        let id = scanID
        // Progress arrives from worker threads; only the throttled snapshots
        // for the pass still on screen may land in the model.
        let onProgress: @Sendable (DuplicateFinder.Progress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scanID == id,
                      self.duplicatesRunningKey == key else { return }
                self.duplicatesProgress = progress
            }
        }
        duplicatesTask = Task { [weak self] in
            let found = await DuplicateFinder.find(
                in: store, under: node, options: options, onProgress: onProgress
            )
            // Indices only mean anything within the store they came from: a
            // result computed against the previous scan must die here.
            guard let self, !Task.isCancelled, self.scanID == id else { return }
            duplicatesRunningKey = nil
            duplicatesProgress = nil
            guard let found else {
                duplicatesPhase = .cancelled
                return
            }
            duplicates = found
            duplicatesPhase = .ready
            duplicatesCache.removeAll { $0.key == key }
            duplicatesCache.append((key, found))
            if duplicatesCache.count > Self.duplicatesCacheLimit {
                duplicatesCache.removeFirst(
                    duplicatesCache.count - Self.duplicatesCacheLimit
                )
            }
        }
    }

    /// Leaving a scan behind. The cache goes too: its keys carry the old
    /// `scanID`, so keeping the entries would only delay the memory coming back.
    private func resetDuplicates() {
        duplicatesTask?.cancel()
        duplicatesTask = nil
        duplicatesRunningKey = nil
        duplicates = nil
        duplicatesPhase = .idle
        duplicatesProgress = nil
        duplicatesCache = []
        duplicateDisplay = []
        duplicateKeepers = [:]
        duplicateMarked = []
        duplicatesHiddenGroupCount = 0
    }

    /// The Annuler button. Sets the phase itself: the task's own completion
    /// path is guarded on `!Task.isCancelled` precisely so it cannot publish a
    /// partial answer, which means it cannot publish the phase either.
    func cancelDuplicates() {
        guard duplicatesPhase == .running else { return }
        duplicatesTask?.cancel()
        duplicatesTask = nil
        duplicatesRunningKey = nil
        duplicatesPhase = .cancelled
        duplicatesProgress = nil
    }

    /// Rebuilds `duplicateDisplay` from the raw result: copies trashed this
    /// session disappear, a group reduced to a single copy follows them, and a
    /// search narrows the list like it narrows everything else. All from data
    /// already in memory — none of it rereads a byte off the disk.
    ///
    /// Order matters here and is the subject of half the comments below:
    /// managed filter, then the visible folder groups, then absorption, then
    /// the managed filter on the files. Any other arrangement makes one of the
    /// four steps quietly undo another.
    ///
    /// Called by the view's `.task` when `duplicateDisplayKey` moves.
    func rebuildDuplicateDisplay() {
        guard let store, let duplicates else {
            duplicateDisplay = []
            duplicateKeepers = [:]
            duplicatesHiddenGroupCount = 0
            return
        }
        let currentPath = store.path(of: currentNode)
        let prefix = currentPath.hasSuffix("/") ? currentPath : currentPath + "/"
        var hidden = 0
        if cardsFolder != currentPath {
            cardByNode = [:]
            cardsFolder = currentPath
        }

        // Everything passed in is fixed for a node within one result, which
        // is what lets the cache answer by node alone.
        func card(
            _ node: Int32, identity: CopyIdentity,
            isHardlinked: Bool, isClone: Bool
        ) -> DuplicateCopy {
            if let known = cardByNode[node] { return known }
            let path = store.path(of: node)
            let parent = store.path(of: store.parent[Int(node)])
            let relative: String? = parent == currentPath
                ? nil
                : parent.hasPrefix(prefix)
                    ? String(parent.dropFirst(prefix.count))
                    : parent
            let name = store.name(of: node)
            let managed = Self.managedOwner(
                of: path, relativeFolder: relative, name: name
            )
            let copy = DuplicateCopy(
                id: node,
                identity: identity,
                isDirectory: store.isDirectory(node),
                name: name,
                path: path,
                relativeFolder: relative,
                modTime: store.modTime[Int(node)],
                isHardlinked: isHardlinked,
                isClone: isClone,
                isPackage: store.flags[Int(node)].contains(.package),
                isManaged: managed.isManaged,
                managedBy: managed.owner
            )
            cardByNode[node] = copy
            return copy
        }

        // ---- Folder groups.
        var folderCandidates: [(display: DuplicateGroupDisplay, folders: [Int32])] = []
        for group in duplicates.folderGroups {
            let live = group.folders.filter {
                !store.isEffectivelyDeleted($0) && isOfferable($0, in: store)
            }
            guard live.count >= 2 else { continue }
            // A search picks groups, not copies: see the file groups below.
            if let searchMask, !live.contains(where: searchMask.keeps) {
                continue
            }
            // A clone takes the identity of its block set, so two cloned
            // folders count as one copy and « Conservée » keeps both.
            let copies = Self.grouped(live.map { node in
                card(
                    node,
                    identity: group.blockGroup[node].map(CopyIdentity.blocks)
                        ?? .folder(node),
                    isHardlinked: false,
                    isClone: group.blockGroup[node] != nil
                )
            })
            if !duplicatesShowManaged, copies.count(where: { !$0.isManaged }) < 2 {
                hidden += 1
                continue
            }
            // Recomputed over the copies still standing: a trashed or filtered
            // copy takes its contribution with it. Keyed by identity, so a set
            // of clones lands once and is worth one copy — assigning twice to
            // the same key is the fold.
            var byIdentity: [CopyIdentity: Int64] = [:]
            for copy in copies {
                byIdentity[copy.identity] = group.freeableBytes[copy.id] ?? 0
            }
            let freeable = Array(byIdentity.values)
            let names = Set(copies.map(\.name))
            folderCandidates.append((
                DuplicateGroupDisplay(
                    id: [Self.folderGroupDomain] + group.digest,
                    name: names.count == 1 ? names.first! : "Dossiers identiques",
                    isFolder: true,
                    copyCount: copies.count,
                    fileCount: group.fileCount,
                    sharesBlocks: group.sharesBlocks,
                    eachBytes: group.bytesEach,
                    reclaimableBytes:
                        freeable.reduce(0, +) - (freeable.max() ?? 0),
                    copies: copies,
                    defaultKeeper: (copies.first { !$0.isManaged }
                        ?? copies.first)?.identity,
                    freeableStorages: byIdentity
                ),
                live
            ))
        }

        // Which groups survive the "topmost only" rule, and which copies
        // swallow the files under them. Both rules live in `FolderCoverage`,
        // where they can be tested against a real tree.
        let managed = Set(
            folderCandidates.flatMap(\.display.copies)
                .filter(\.isManaged).map(\.id)
        )
        let coverage = FolderCoverage.plan(
            for: folderCandidates.map(\.folders), in: store,
            isManaged: { managed.contains($0) },
            // `keeps` is true for a folder that merely *contains* a result, so
            // a search for a file name would surface the folder group and have
            // it eat the very files being looked for. Absorb only when the
            // query is about the folder itself.
            absorbs: { searchMask == nil || searchMask?.matches($0) == true }
        )
        let visibleFolders = coverage.visible.map { folderCandidates[$0] }
        let absorbed = coverage.absorbing

        // ---- File groups, minus whatever a folder above them now covers.
        var fileGroups: [DuplicateGroupDisplay] = []
        for group in duplicates.groups {
            var storages: [DuplicateFinder.Storage] = []
            for storage in group.storages {
                var kept = storage
                kept.nodes = storage.nodes.filter { node in
                    !store.isEffectivelyDeleted(node)
                        && !FolderCoverage.hasAncestor(
                            of: node, in: absorbed, store: store
                        )
                        && isOfferable(node, in: store)
                }
                if !kept.nodes.isEmpty { storages.append(kept) }
            }
            // A group entirely covered by a folder group falls below two
            // members and disappears through the guard that was already here.
            guard storages.count >= 2 else { continue }
            // A search picks groups, not copies. Identical bytes need not
            // share a name: a video saved as `.mp4` from a messaging export
            // and kept as `.MOV` in an archive is one group, and filtering
            // copy by copy left the `.mp4` alone — one copy, no group, and
            // nothing listed for a query that plainly matches. The copies
            // that do not match are the very ones the decision is about.
            if let searchMask,
               !storages.contains(where: { $0.nodes.contains(where: searchMask.keeps) }) {
                continue
            }

            var copies: [DuplicateCopy] = []
            var freeable: [CopyIdentity: Int64] = [:]

            for storage in storages {
                if storage.nodes.count == storage.linkCount {
                    let identity: CopyIdentity = storage.sharedExtent
                        .map { .blocks(Int(truncatingIfNeeded: $0)) }
                        ?? .storage(storage.fileID)
                    // Clones collapse onto one key, so their bytes are counted
                    // once however many paths hold them.
                    freeable[identity] = storage.allocated
                }
                for node in storage.nodes {
                    copies.append(card(
                        node,
                        // The device offset is already the partition: two
                        // storages starting at the same one are the same bytes.
                        identity: storage.sharedExtent
                            .map { .blocks(Int(truncatingIfNeeded: $0)) }
                            ?? .storage(storage.fileID),
                        isHardlinked: storage.linkCount > 1,
                        isClone: storage.sharesBlocks
                    ))
                }
            }
            copies = Self.grouped(copies)
            // A "duplicate" that only exists because an app or a build tool
            // squirrelled a copy away is hidden unless asked for: two *user*
            // storages make a real duplicate, one user file plus a clipboard
            // blob or a `.next` chunk does not.
            let userStorages = Set(
                copies.filter { !$0.isManaged }.map(\.identity)
            )
            if !duplicatesShowManaged, userStorages.count < 2 {
                hidden += 1
                continue
            }
            let names = Set(copies.map(\.name))
            fileGroups.append(DuplicateGroupDisplay(
                id: [Self.fileGroupDomain] + group.digest,
                name: names.count == 1 ? names.first! : "Contenus identiques",
                isFolder: false,
                copyCount: copies.count,
                fileCount: 0,
                sharesBlocks: storages.contains(where: \.sharesBlocks),
                eachBytes: storages.first?.allocated ?? 0,
                reclaimableBytes: DuplicateFinder.reclaimableBytes(of: storages),
                copies: copies,
                defaultKeeper: (copies.first { !$0.isManaged } ?? copies.first)?
                    .identity,
                freeableStorages: freeable
            ))
        }

        // Folders first: they are the bigger decision, and resolving one
        // removes several file groups underneath it.
        duplicateDisplay =
            visibleFolders.map(\.display)
                .sorted { $0.reclaimableBytes > $1.reclaimableBytes }
            + fileGroups
        duplicatesHiddenGroupCount = hidden
        // Keepers and marks follow the groups: ids no longer on screen go, and
        // a keeper whose copy was itself trashed falls back to the newest.
        var keepers: [[UInt8]: CopyIdentity] = [:]
        for group in duplicateDisplay {
            if let chosen = duplicateKeepers[group.id],
               group.copies.contains(where: { $0.identity == chosen }) {
                keepers[group.id] = chosen
            }
        }
        duplicateKeepers = keepers
        duplicateMarked = duplicateMarked.intersection(duplicateDisplay.map(\.id))
    }

    /// Never propose what the deleter is going to refuse.
    ///
    /// macOS's own working area under `/private/var/folders` is the case that
    /// surfaced this. To validate the signature of a running app, macOS clones
    /// the whole bundle in there — and an APFS clone is byte-for-byte identical
    /// to its original, so it is a real duplicate by every measure Silt has.
    /// It is also regenerated on demand, cleared at every boot, and refused by
    /// the deny list. Listing it spent the user's attention on a decision whose
    /// only possible ending was "protégé".
    ///
    /// Worse, the figure beside it was fiction: `clonefile` gives each file a
    /// fresh inode with one link, so the reclaim arithmetic — which reads
    /// inodes and `st_nlink` — cannot tell a clone from a real copy and counted
    /// every shared byte as recoverable. Four gigabytes that deleting would
    /// never have returned.
    ///
    /// A group whose copies mostly disappear here falls below two members and
    /// leaves through the guard that was already there.
    private static func isOfferable(_ path: String) -> Bool {
        if case .forbidden = DenyList.verdict(for: path) { return false }
        return true
    }

    private func isOfferable(_ node: Int32, in store: NodeStore) -> Bool {
        if let known = offerableByNode[node] { return known }
        let verdict = Self.isOfferable(store.path(of: node))
        offerableByNode[node] = verdict
        return verdict
    }

    /// Cards of one copy, side by side.
    ///
    /// Paths sharing an inode were already adjacent by construction — they come
    /// out of a single `Storage`. Clones are not: they are separate storages
    /// folded into one identity afterwards, so the keeper ordering happily
    /// drops an unrelated copy between them, and two cards that are one thing
    /// on disk end up reading as strangers. That is precisely what the badge
    /// exists to deny.
    ///
    /// Identities keep the order they first appear in, so this only ever pulls
    /// cards together — the best copy stays first, and with it the default
    /// « Conservée ». The original position breaks ties, so the result does not
    /// depend on the sort being stable.
    private static func grouped(_ copies: [DuplicateCopy]) -> [DuplicateCopy] {
        var rank: [CopyIdentity: Int] = [:]
        for copy in copies where rank[copy.identity] == nil {
            rank[copy.identity] = rank.count
        }
        return copies.enumerated()
            .sorted {
                (rank[$0.element.identity] ?? 0, $0.offset)
                    < (rank[$1.element.identity] ?? 0, $1.offset)
            }
            .map(\.element)
    }

    /// Domain byte in front of every group id. Both kinds of group key their
    /// row identity, their mark and their keeper on a digest, and two SHA-256
    /// values being equal is only *unlikely*; a byte makes it impossible.
    private static let fileGroupDomain: UInt8 = 0
    private static let folderGroupDomain: UInt8 = 1

    /// The storage this group keeps — the user's pick, or the newest copy
    /// outside managed storage.
    func duplicateKeeper(for group: DuplicateGroupDisplay) -> CopyIdentity? {
        duplicateKeepers[group.id] ?? group.defaultKeeper
    }

    /// User-content islands inside Library. Apple parks cloud *documents*
    /// there, and those are the user's files in every sense that matters:
    /// iCloud Drive under Mobile Documents, the Dropbox/Drive/OneDrive
    /// mounts under CloudStorage. Everything else in a Library is app or
    /// system plumbing by construction — that inversion is the whole design:
    /// the set of tools storing things in Library is unbounded and cannot be
    /// enumerated (an Android SDK here, a JetBrains cache there), while the
    /// set of user areas Apple carved out of it is two entries and stable.
    private static let libraryUserAreas: Set<Substring> = [
        "Mobile Documents", "CloudStorage",
    ]

    /// The first component under a *structural* Library — `/Library`,
    /// `/System/Library`, or the `Library` of any user's home — or nil when
    /// the path is not inside one. Positional on purpose: a folder the user
    /// happened to name "Library" in their documents must not trigger this.
    private static func libraryComponent(of path: String) -> Substring? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        let libIndex: Int
        if parts.first == "Library" {
            libIndex = 0
        } else if parts.count > 1, parts[0] == "System", parts[1] == "Library" {
            libIndex = 1
        } else if parts.count > 2, parts[0] == "Users", parts[2] == "Library" {
            libIndex = 2
        } else {
            return nil
        }
        return parts.count > libIndex + 1 ? parts[libIndex + 1] : nil
    }

    /// Purely a naming refinement — coverage never depends on this list.
    /// Where the badge can do better than the raw top-level folder, it does:
    /// order is precedence, and Developer/Android come first because a
    /// simulator's device data is a complete fake filesystem with its own
    /// Caches and Application Support inside, and "interne à CoreSimulator"
    /// names what is going on where "interne à nsurlsessiond" only baffles.
    /// A non-nil owner overrides the derived component where it would be
    /// noise ("sdk").
    private static let namedManagedFolders: [(folder: String, owner: String?)] = [
        ("/Library/Developer/", nil),
        ("/Library/Android/", "Android SDK"),
        ("/Library/Containers/", nil),
        ("/Library/Group Containers/", nil),
        ("/Library/Application Support/", nil),
        ("/Library/Caches/", nil),
    ]

    /// Whether a copy sits in storage something else manages, and what to
    /// call that something.
    ///
    /// Two families: anything inside a structural Library except the user
    /// areas above (the owner is the app when the path names one), and
    /// hidden directories (`.next`, `.cache`… — the owner is the folder
    /// itself). The dot check runs on the path *relative to the folder on
    /// screen*, so deliberately scanning inside a hidden folder does not
    /// mark everything in sight.
    private static func managedOwner(
        of path: String, relativeFolder: String?, name: String
    ) -> (isManaged: Bool, owner: String?) {
        if let below = libraryComponent(of: path),
           !libraryUserAreas.contains(below) {
            return (true, refinedOwner(of: path) ?? String(below))
        }
        if let hidden = relativeFolder?.split(separator: "/")
            .first(where: { $0.hasPrefix(".") }) {
            return (true, String(hidden))
        }
        if name.hasPrefix(".") { return (true, nil) }
        return (false, nil)
    }

    /// A better badge than the raw folder, where one is known. Bundle
    /// identifiers keep their last component only: "com.onmyway133.PastePal"
    /// reads better as "PastePal".
    private static func refinedOwner(of path: String) -> String? {
        for (folder, owner) in namedManagedFolders {
            guard let range = path.range(of: folder) else { continue }
            if let owner { return owner }
            var component = path[range.upperBound...]
            if let slash = component.firstIndex(of: "/") {
                component = component[..<slash]
            }
            guard !component.isEmpty else { return nil }
            return component.split(separator: ".").last.map(String.init)
        }
        return nil
    }

    /// Copies of this group whose deletion would actually return bytes.
    ///
    /// Identity is the whole answer now: a clone of the kept copy *is* the kept
    /// copy as far as the disk is concerned, so it never appears here — the
    /// same way a second hard link to the kept inode never did.
    func removableCopies(of group: DuplicateGroupDisplay) -> [DuplicateCopy] {
        guard let keeper = duplicateKeeper(for: group) else { return [] }
        return group.copies.filter { $0.identity != keeper }
    }

    func setDuplicateKeeper(_ identity: CopyIdentity, for groupID: [UInt8]) {
        duplicateKeepers[groupID] = identity
    }

    func isDuplicateMarked(_ groupID: [UInt8]) -> Bool {
        duplicateMarked.contains(groupID)
    }

    func toggleDuplicateMark(_ groupID: [UInt8]) {
        if duplicateMarked.contains(groupID) {
            duplicateMarked.remove(groupID)
        } else {
            duplicateMarked.insert(groupID)
        }
    }

    /// Only groups that would actually return something. A group whose copies
    /// all share their blocks has nothing to give, and putting it in the
    /// basket would pad the count with a promise of zero.
    func markAllDuplicateGroups() {
        duplicateMarked = Set(
            duplicateDisplay
                .filter { !removableCopies(of: $0).isEmpty }
                .map(\.id)
        )
    }

    func unmarkAllDuplicateGroups() {
        duplicateMarked = []
    }

    /// What the marks add up to, for the bar: copies promised to the trash
    /// and the bytes their deletion would actually free — keeper arithmetic,
    /// evaluated against the *current* keepers, so moving a « Conservée »
    /// after marking is honoured.
    var duplicateMarkedStats: (groups: Int, copies: Int, bytes: Int64) {
        var copies = 0
        var bytes: Int64 = 0
        for group in duplicateDisplay where duplicateMarked.contains(group.id) {
            guard let keeper = duplicateKeeper(for: group) else { continue }
            copies += removableCopies(of: group).count
            bytes += group.freedBytes(keeping: keeper)
        }
        return (duplicateMarked.count, copies, bytes)
    }

    /// Sends every marked group's non-kept copies into the existing deletion
    /// flow: one recap sheet, one confirmation, for the whole batch.
    func requestMarkedDuplicatesDeletion() {
        var doomed: Set<Int32> = []
        for group in duplicateDisplay where duplicateMarked.contains(group.id) {
            for copy in removableCopies(of: group) { doomed.insert(copy.id) }
        }
        guard !doomed.isEmpty else { return }
        // Not through the selection: that is the card the user is looking at,
        // and a batch built from the marks has no business replacing it.
        requestDeletion(doomed)
    }

    // MARK: - Search

    /// Called by the browser whenever `searchKey` changes.
    ///
    /// Runs off the main actor exactly like `ensureLargeFiles`, and for the same
    /// `NodeStore`-is-Sendable reason: handing a struct of arrays to a detached
    /// task copies nothing while nobody mutates it.
    func ensureSearchMask() {
        guard Presentation.browsing.contains(presentation),
              let store, let query = SearchQuery(searchText)
        else {
            clearSearch()
            return
        }

        searchTask?.cancel()
        searchPhase = .running
        let useLogical = useLogicalSize
        let id = scanID

        searchTask = Task { [weak self] in
            // Typing is a stream of keystrokes, not a stream of questions. One
            // pass over every name in the store per keypress makes the field
            // feel gummy, and every pass but the last is thrown away anyway.
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }

            let mask = await Task.detached {
                Signposts.measure("searchMask") {
                    SearchMask.build(
                        store: store, query: query, useLogical: useLogical
                    )
                }
            }.value

            guard let self, !Task.isCancelled, self.scanID == id else { return }
            apply(mask)
        }
    }

    private func apply(_ mask: SearchMask) {
        if placeBeforeSearch == nil {
            placeBeforeSearch = (trail, othersScope, scanID)
        }
        searchMask = mask
        searchPhase = .ready
        searchVersion += 1
        if searchScope == .everywhere, focusedFor != mask.query.text {
            recenter(using: mask)
            focusedFor = mask.query.text
        }
        refreshRows()
    }

    /// Drops the filter and, if the user has not walked away since, puts them
    /// back where the search found them.
    private func clearSearch() {
        searchTask?.cancel()
        searchTask = nil
        guard searchMask != nil || searchPhase != .idle else { return }
        searchMask = nil
        searchPhase = .idle
        searchVersion += 1

        // Only when the recentring is still the reason they are standing here.
        // Yanking someone out of a folder they deliberately opened is how a
        // filter stops being trusted.
        if let place = placeBeforeSearch, place.scanID == scanID,
           trail == focusedTrail {
            trail = validated(place.trail)
            othersScope = place.others
        }
        forgetSearchPlace()
        refreshRows()
    }

    /// Moves onto the closest folder that holds every result.
    private func recenter(using mask: SearchMask) {
        guard let store else { return }
        let path = ancestry(of: mask.focus(from: anchor, in: store))
        guard path != trail else {
            focusedTrail = trail
            return
        }
        othersScope = nil
        trail = path
        focusedTrail = path
    }

    /// Switching scope moves the view and nothing else: "Tout" recentres on the
    /// results wherever they are, "Ici" hands back the folder the user was
    /// standing in when they started typing.
    private func applyScope() {
        guard let mask = searchMask else { return }
        switch searchScope {
        case .everywhere:
            recenter(using: mask)
            focusedFor = mask.query.text
        case .here:
            if let place = placeBeforeSearch, place.scanID == scanID {
                othersScope = nil
                trail = validated(place.trail)
                focusedTrail = trail
            }
            focusedFor = nil
        }
        refreshRows()
    }

    private func forgetSearchPlace() {
        placeBeforeSearch = nil
        focusedTrail = nil
        focusedFor = nil
    }

    /// A trail that may have gone stale — a folder trashed while the filter was
    /// up — truncated at the first entry that no longer holds.
    private func validated(_ candidate: [Int32]) -> [Int32] {
        guard let store else { return [anchor] }
        var result: [Int32] = [anchor]
        for node in candidate.dropFirst() {
            guard Int(node) < store.count, !store.isEffectivelyDeleted(node)
            else { break }
            result.append(node)
        }
        return result
    }

    /// Wipes every trace of a search. A fresh tree starts unfiltered: keeping
    /// the query would land the user at the bottom of an arbitrary branch of a
    /// disk they only just asked to look at.
    private func resetSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchText = ""
        searchResetToken += 1
        searchMask = nil
        searchPhase = .idle
        searchVersion += 1
        forgetSearchPlace()
    }

    func toggleJunk(_ node: Int32) {
        if junkSelection.contains(node) {
            junkSelection.remove(node)
        } else {
            junkSelection.insert(node)
        }
    }

    func selectJunk(_ nodes: [Int32]) {
        // Toggling a whole category off again is the obvious second press.
        if nodes.allSatisfy(junkSelection.contains) {
            junkSelection.subtract(nodes)
        } else {
            junkSelection.formUnion(nodes)
        }
    }

    /// Ticks everything the rules consider regenerable, and nothing that needs
    /// a judgement call.
    func selectSafeJunk() {
        guard let report = junkReport else { return }
        junkSelection = Set(
            report.findings.filter { $0.safety == .safe }.map(\.node)
        )
    }

    func requestJunkDeletion() {
        guard !junkSelection.isEmpty else { return }
        requestDeletion(junkSelection)
    }

    /// Turns a report into the banner: the counts, the first failure's actual
    /// reason — a bare "1 échec" left the user with nothing to act on — and,
    /// when macOS refused to touch an app bundle, the Settings toggle that
    /// unlocks it.
    ///
    /// Nothing at all when everything simply went to the trash: the sidebar's
    /// count says so, and the Corbeille tool and the menu hold the way back.
    private func present(_ report: DeletionReport) {
        // Only when the bundle is ours: a permission failure on someone else's
        // app is an ownership problem, and no Settings toggle changes that.
        needsAppManagement = report.failures.contains {
            $0.isPermissionDenied && $0.path.hasSuffix(".app")
                && foreignOwner(of: $0.path) == nil
        }
        guard !report.failures.isEmpty || !report.refused.isEmpty
                || !report.erased.isEmpty
        else {
            deletionMessage = nil
            return
        }

        var parts: [String] = []
        if !report.restorable.isEmpty {
            let bytes = report.reclaimedOnEmptyingBytes
                .formatted(.byteCount(style: .file))
            // Not "purgeables": that word now means the space macOS itself
            // holds back — snapshots and caches — and the Snapshots tool is
            // built around it. Trashed bytes are freed by emptying the trash,
            // which is a different gesture with a different button.
            parts.append(
                "\(report.restorable.count) élément(s) à la corbeille — \(bytes) libérés en la vidant."
            )
        }
        // Freed, full stop: these never went to a trash, so there is no second
        // gesture left to make the space appear.
        if !report.erased.isEmpty {
            let bytes = report.reclaimedNowBytes.formatted(.byteCount(style: .file))
            parts.append(
                "\(report.erased.count) élément(s) supprimés définitivement — \(bytes) libérés."
            )
        }
        if !report.restorable.isEmpty && !report.erased.isEmpty {
            parts.append("« Annuler » ne peut remettre que les premiers.")
        }
        // The Finder route loses the Finder's own "Remettre" often enough that
        // saying nothing would leave the user believing in an undo that is not
        // there. The Corbeille tool still has it.
        if !report.finderAssisted.isEmpty {
            parts.append(
                "\(report.finderAssisted.count) élément(s) sont passés par le Finder : « Remettre » peut y être indisponible, l'outil « Corbeille » reste fiable."
            )
        }
        if !report.refused.isEmpty {
            parts.append("\(report.refused.count) protégé(s).")
        }
        // Their own sentence, and out of the failure line below: a whole batch
        // held up by one broken trash would otherwise name a single file and
        // hide the rest behind "N échecs, dont…", which reads as N unrelated
        // problems rather than the one that they are.
        if !report.strandedByTrash.isEmpty {
            parts.append(
                "\(report.strandedByTrash.count) élément(s) n'ont pas pu être mis à la corbeille sur ce volume et sont restés en place."
            )
        }
        let failures = report.failures.filter { !$0.isTrashUnusable }
        if let failure = failures.first {
            let name = (failure.path as NSString).lastPathComponent
            let others = failures.count - 1
            parts.append(
                others == 0
                    ? "Échec : \(name) — \(failure.reason)"
                    : "\(failures.count) échecs, dont \(name) — \(failure.reason)"
            )
            if failure.isPermissionDenied,
               let owner = foreignOwner(of: failure.path) {
                parts.append(
                    "Cet élément appartient au compte « \(owner) » : le Finder demande un mot de passe administrateur pour le supprimer."
                )
            }
        }
        if needsAppManagement {
            parts.append(
                "macOS protège les applications : autorisez Silt dans « Gestion des apps », puis relancez-le."
            )
        }
        deletionMessage = parts.joined(separator: " ")
        messageOffersUndo = lastDeletion != nil
    }

    /// The banner, after the Snapshots tool has been at work.
    ///
    /// Its own entry point rather than a shared one: a deleted snapshot cannot
    /// be restored, so `lastDeletion` must stay nil and the banner must not
    /// grow an "Annuler" button it could not honour.
    func reportSnapshotOutcome(_ message: String) {
        guard !message.isEmpty else { return }
        lastDeletion = nil
        needsAppManagement = false
        deletionMessage = message
        // Moves the sidebar gauges now rather than at the next 30 s poll.
        deletionEpoch += 1
    }

    /// The account owning this path, or nil when it is the current user's —
    /// or unreadable, which permission-wise amounts to the same advice.
    private func foreignOwner(of path: String) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        guard let owner = attributes?[.ownerAccountName] as? String,
              owner != NSUserName()
        else { return nil }
        return owner
    }
}
