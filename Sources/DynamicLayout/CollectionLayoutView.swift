import Quartz
import SwiftUI

// MARK: - CollectionLayoutView (for verticalFlow, horizontalFlow, justified)

public struct CollectionLayoutView: NSViewRepresentable {
    @Binding var layoutItems: [LayoutItemFrame]
    /// Change this identity whenever items, their order or geometry change.
    /// Omit it to retain automatic content comparison for existing hosts.
    var itemsRevision: UUID?
    @Binding var selection: Set<IndexPath>
    @Binding var layoutMode: LayoutMode
    @Binding var itemStyle: ItemStyle
    @Binding var itemSpacing: CGFloat
    @Binding var columns: Int
    @Binding var targetSize: CGFloat
    /// Voila-specific hint passed through to the Coordinator for two purposes:
    /// (1) scroll-position cache keyed by folder URL, so the view restores the
    ///     scroll offset when navigating back to a previously visited folder;
    /// (2) background-context-menu target (New Folder, Reveal in Finder) when
    ///     the user right-clicks on empty canvas.
    ///
    /// Long-term this could be replaced by a `backgroundMenuProvider: ((URL) -> NSMenu)?`
    /// callback so the package stays fully file-domain-agnostic. For now it
    /// remains as an optional hint — passing `nil` disables both features gracefully.
    let folderURL: URL?
    var actionHandler: (any ItemActionHandler)?
    /// Called during drag validation to determine the allowed drop operation.
    /// The host app binds `FileDropPerformer.proposedOperation` here so the
    /// package stays free of FileManager knowledge.
    var dropValidator: DropValidator?
    /// Called when a drop is accepted. The host app binds
    /// `FileDropPerformer.perform` here.
    var dropPerformer: DropPerformer?
    /// Resolves a frame ID to a file URL for cell rendering and drag operations.
    /// O(N) lookup in the host's FileLayoutItem array — acceptable because
    /// cell reuse limits call frequency to visible cells only. Profile before
    /// adding a cache here.
    var urlForFrame: (UUID) -> URL?
    /// Synchronous cache lookup — returns `nil` on miss. See `ImageProvider.swift`.
    var syncImageProvider: SyncImageProvider
    /// Async image loader — delivers on the main queue. See `ImageProvider.swift`.
    var asyncImageProvider: ImageProvider
    /// Allows the user to drag a cell within the same collection view
    /// to reorder it. Off by default — most apps (Voila included)
    /// drive item ordering from a sort descriptor or external model
    /// state, where a manual in-pane reorder would conflict with the
    /// authoritative order on the next reload. Cross-pane drags
    /// between two collection views remain unaffected; they go
    /// through the external drop-validator path.
    var allowsInternalReorder: Bool = false
    /// Whether folder switches play the 240 ms alpha-crossfade.
    /// `true` (default) preserves the historical look. Setting this
    /// to `false` reloads instantly via `CATransaction`-disabled
    /// updates — folder navigation feels noticeably snappier, which
    /// host apps may want to expose as a user preference.
    var folderSwitchAnimated: Bool = true

    public init(
        layoutItems: Binding<[LayoutItemFrame]>,
        itemsRevision: UUID? = nil,
        selection: Binding<Set<IndexPath>> = .constant([]),
        layoutMode: Binding<LayoutMode>,
        itemStyle: Binding<ItemStyle> = .constant(.photoFrame),
        itemSpacing: Binding<CGFloat>,
        columns: Binding<Int> = .constant(5),
        targetSize: Binding<CGFloat> = .constant(200),
        folderURL: URL? = nil,
        actionHandler: (any ItemActionHandler)? = nil,
        dropValidator: DropValidator? = nil,
        dropPerformer: DropPerformer? = nil,
        urlForFrame: @escaping (UUID) -> URL?,
        syncImageProvider: @escaping SyncImageProvider,
        asyncImageProvider: @escaping ImageProvider,
        allowsInternalReorder: Bool = false,
        folderSwitchAnimated: Bool = true
    ) {
        _layoutItems = layoutItems
        self.itemsRevision = itemsRevision
        _selection = selection
        _layoutMode = layoutMode
        _itemStyle = itemStyle
        _itemSpacing = itemSpacing
        _columns = columns
        _targetSize = targetSize
        self.folderURL = folderURL
        self.actionHandler = actionHandler
        self.dropValidator = dropValidator
        self.dropPerformer = dropPerformer
        self.urlForFrame = urlForFrame
        self.syncImageProvider = syncImageProvider
        self.asyncImageProvider = asyncImageProvider
        self.allowsInternalReorder = allowsInternalReorder
        self.folderSwitchAnimated = folderSwitchAnimated
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let collectionView = NiblessCollectionView()
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.setDraggingSourceOperationMask(.every, forLocal: true)
        collectionView.setDraggingSourceOperationMask([.copy, .delete], forLocal: false)
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.quickLookCoordinator = context.coordinator
        context.coordinator.actionHandler = actionHandler
        context.coordinator.dropValidator = dropValidator
        context.coordinator.dropPerformer = dropPerformer
        context.coordinator.collectionView = collectionView
        collectionView.actionHandler = actionHandler

        // One identifier per style. Cells are instantiated per request
        // rather than dequeued, so this only fills the identifier → class
        // map; the split keeps the identifier honest about which
        // `ItemStyle` the cell built its subviews for in `loadView`.
        for style in ItemStyle.allCases {
            collectionView.registerProgrammatic(ThumbnailItem.self, forItemWithIdentifier: Self.itemIdentifier(for: style))
        }

        let layout = createLayout()
        collectionView.collectionViewLayout = layout

        collectionView.selectionIndexPaths = selection

        let scrollView = AutoScrollView()
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let collectionView = nsView.documentView as? NSCollectionView else { return }
        updateCollectionView(collectionView, coordinator: context.coordinator)
    }

    func updateCollectionView(_ collectionView: NSCollectionView, coordinator: Coordinator) {
        // Skip collection view updates during active drag or drop processing
        if coordinator.isDragging || coordinator.isProcessingDrop {
            coordinator.parent = self
            return
        }

        let itemsSnapshot = coordinator.itemsSnapshotCache.resolve(revision: itemsRevision) { layoutItems }
        let itemsChanged = coordinator.lastItemsSnapshot != itemsSnapshot
        let layoutChanged = coordinator.lastLayoutMode != layoutMode
        let spacingChanged = coordinator.lastSpacing != itemSpacing
        let columnsChanged = coordinator.lastColumns != columns
        let targetSizeChanged = coordinator.lastTargetSize != targetSize
        let folderChanged = coordinator.currentFolderURL != folderURL

        coordinator.parent = self
        coordinator.actionHandler = actionHandler
        coordinator.dropValidator = dropValidator
        coordinator.dropPerformer = dropPerformer
        coordinator.syncImageProvider = syncImageProvider
        coordinator.asyncImageProvider = asyncImageProvider
        // Keep the collection view's pointer in sync with the latest handler;
        // each body re-render hands us a freshly-allocated handler instance.
        (collectionView as? NiblessCollectionView)?.actionHandler = actionHandler

        // Sanitize the host's selection up-front so out-of-range
        // index paths don't survive a folder change. Pushing it onto
        // the collection view is deferred until AFTER any reloadData
        // — NSCollectionView's `reloadData()` clears
        // `selectionIndexPaths`, so a pre-reload sync would be wiped
        // (regression observed via the pinboard's "Open Source Folder"
        // landing on a hidden / freshly-mounted tab).
        let validSelection = sanitizedSelection(selection, itemCount: layoutItems.count)
        if validSelection != selection {
            selection = validSelection
        }

        // Save scroll position for the current folder before switching
        if itemsChanged, let url = coordinator.currentFolderURL {
            let firstVisible = collectionView.indexPathsForVisibleItems()
                .sorted { $0.item < $1.item }.first?.item ?? 0
            Coordinator.scrollCache[url] = firstVisible
        }
        coordinator.currentFolderURL = folderURL

        if layoutChanged {
            applyLayoutChange(
                collectionView: collectionView,
                coordinator: coordinator,
                itemsSnapshot: itemsSnapshot
            )
        } else if itemsChanged {
            applyItemsChange(
                collectionView: collectionView,
                coordinator: coordinator,
                itemsSnapshot: itemsSnapshot,
                folderChanged: folderChanged
            )
        } else if spacingChanged || columnsChanged || targetSizeChanged {
            applyPropertyChange(collectionView: collectionView, coordinator: coordinator)
        }

        // Slider drives photo-frame matte thickness via
        // `scaleReference` on each cell. Push the new value to
        // already-visible cells when the slider moves; new / reused
        // cells pick it up via `itemForRepresentedObjectAt`.
        if targetSizeChanged {
            for item in collectionView.visibleItems() {
                (item as? ThumbnailItem)?.scaleReference = targetSize
            }
        }

        coordinator.lastSpacing = itemSpacing
        coordinator.lastColumns = columns
        coordinator.lastTargetSize = targetSize

        if coordinator.lastItemStyle != itemStyle {
            coordinator.lastItemStyle = itemStyle
            applyItemStyleChange(collectionView: collectionView, coordinator: coordinator)
        }
        // Include style reloads, too. An unchanged binding must not undo
        // AppKit's selection while a mouse gesture is still being tracked.
        coordinator.syncSelection()
    }

    // MARK: - Update Helpers

    private func applyLayoutChange(
        collectionView: NSCollectionView,
        coordinator: Coordinator,
        itemsSnapshot: DynamicLayoutItemsSnapshot
    ) {
        // FLIP morph: capture old positions → swap layout → animate old→new
        let oldFrames = coordinator.captureVisibleItemFrames(collectionView)
        let newLayout = createLayout()
        coordinator.lastLayoutMode = layoutMode
        coordinator.lastItemCount = layoutItems.count
        coordinator.lastItemIDs = layoutItems.map(\.id)
        coordinator.lastItemsSnapshot = itemsSnapshot

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.collectionViewLayout = newLayout
        coordinator.reloadCollection()
        collectionView.layoutSubtreeIfNeeded()
        CATransaction.commit()

        coordinator.animateFromOldFrames(oldFrames, in: collectionView, duration: 0.3)
        scheduleDeferredInvalidate(collectionView)
    }

    private func applyItemsChange(
        collectionView: NSCollectionView,
        coordinator: Coordinator,
        itemsSnapshot: DynamicLayoutItemsSnapshot,
        folderChanged: Bool
    ) {
        let oldIDs = coordinator.lastItemIDs
        let newIDs = layoutItems.map(\.id)
        coordinator.lastItemCount = layoutItems.count
        coordinator.lastItemIDs = newIDs
        coordinator.lastItemsSnapshot = itemsSnapshot
        updateLayoutItems(collectionView.collectionViewLayout, items: layoutItems)

        if folderChanged {
            if folderSwitchAnimated {
                crossfadeReload(collectionView: collectionView, coordinator: coordinator)
            } else {
                instantReload(collectionView: collectionView, coordinator: coordinator)
            }
        } else if oldIDs.isEmpty {
            // First load into this folder (no previous IDs). Skip the
            // remove+insert animation — there's nothing to fade out
            // and 100 simultaneous fade-ins look noisy.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coordinator.reloadCollection()
            collectionView.layoutSubtreeIfNeeded()
            CATransaction.commit()
        } else {
            animateDiff(collectionView: collectionView, coordinator: coordinator, oldIDs: oldIDs, newIDs: newIDs)
        }
        scheduleDeferredInvalidate(collectionView)
    }

    /// Belt-and-suspenders re-invalidate on the next runloop. Covers
    /// the timing window where `prepare()` runs against transient cv
    /// bounds (zero / mid-tab-swap / right after restart) before the
    /// scroll view has propagated its final size — without this the
    /// layout sometimes lands a 2x2-pixel cache and never recovers
    /// because `shouldInvalidateLayout` won't fire on the bounds
    /// change AppKit silently applies right after layoutSubtree.
    private func scheduleDeferredInvalidate(_ collectionView: NSCollectionView) {
        DispatchQueue.main.async { [weak collectionView] in
            collectionView?.collectionViewLayout?.invalidateLayout()
        }
    }

    func crossfadeReload(collectionView: NSCollectionView, coordinator: Coordinator) {
        let folderURL = folderURL
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            collectionView.animator().alphaValue = 0
        } completionHandler: { [weak coordinator] in
            if let coordinator {
                Self.finishCrossfadeReload(collectionView: collectionView, coordinator: coordinator, folderURL: folderURL)
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                collectionView.animator().alphaValue = 1
            }
        }
    }

    /// The deferred half of `crossfadeReload`. The selection may have changed
    /// during the fade, so it reads the coordinator's current binding rather
    /// than a snapshot from the fade's start.
    static func finishCrossfadeReload(collectionView: NSCollectionView, coordinator: Coordinator, folderURL: URL?) {
        guard coordinator.currentFolderURL == folderURL else { return }
        coordinator.reloadCollection()
        coordinator.syncSelection()
        if let url = folderURL,
           let savedIndex = Coordinator.scrollCache[url],
           savedIndex > 0, savedIndex < coordinator.parent.layoutItems.count
        {
            let ip = IndexPath(item: savedIndex, section: 0)
            collectionView.scrollToItems(at: [ip], scrollPosition: [.top, .left])
        }
    }

    private func instantReload(collectionView: NSCollectionView, coordinator: Coordinator) {
        // Folder swap with `folderSwitchAnimated == false`. Reloads
        // synchronously with implicit animations disabled so the new
        // content appears immediately. Selection + scroll restoration
        // is preserved.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coordinator.reloadCollection()
        collectionView.layoutSubtreeIfNeeded()
        coordinator.syncSelection()
        if let url = folderURL,
           let savedIndex = Coordinator.scrollCache[url],
           savedIndex > 0, savedIndex < layoutItems.count
        {
            let ip = IndexPath(item: savedIndex, section: 0)
            collectionView.scrollToItems(at: [ip], scrollPosition: [.top, .left])
        }
        CATransaction.commit()
    }

    /// Diff old vs new UUIDs and animate the remove+insert pairs. Pure
    /// reorders (same UUID set, different positions) fall back to the FLIP
    /// morph so existing items slide rather than flashing.
    private func animateDiff(
        collectionView: NSCollectionView,
        coordinator: Coordinator,
        oldIDs: [UUID],
        newIDs: [UUID]
    ) {
        let newIDSet = Set(newIDs)
        let oldIDSet = Set(oldIDs)
        var removedIndexPaths: Set<IndexPath> = []
        var insertedIndexPaths: Set<IndexPath> = []
        for (idx, id) in oldIDs.enumerated() where !newIDSet.contains(id) {
            removedIndexPaths.insert(IndexPath(item: idx, section: 0))
        }
        for (idx, id) in newIDs.enumerated() where !oldIDSet.contains(id) {
            insertedIndexPaths.insert(IndexPath(item: idx, section: 0))
        }

        if removedIndexPaths.isEmpty, insertedIndexPaths.isEmpty {
            let oldFrames = coordinator.captureVisibleItemFrames(collectionView)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coordinator.reloadCollection()
            collectionView.layoutSubtreeIfNeeded()
            CATransaction.commit()
            coordinator.animateFromOldFrames(oldFrames, in: collectionView)
        } else if !folderSwitchAnimated,
                  removedIndexPaths.count == oldIDs.count,
                  insertedIndexPaths.count == newIDs.count
        {
            // Fully disjoint UUID sets = effective folder swap, even
            // if `folderChanged` was false at this tick. The folder
            // binding and the items publish on separate runloop ticks
            // (the loader is async), so the URL change can land
            // without items in one update, and the items can land
            // without a fresh URL in the next. With folder-switch
            // animation off, treat this as a swap and reload without
            // per-cell animation. With the animation on, fall through
            // to the regular per-cell fade so the look matches the
            // explicit-swap path.
            instantReload(collectionView: collectionView, coordinator: coordinator)
        } else {
            collectionView.animator().performBatchUpdates({
                collectionView.deleteItems(at: removedIndexPaths)
                collectionView.insertItems(at: insertedIndexPaths)
            }, completionHandler: nil)
            // Structural changes can move/drop selected index paths even
            // when the binding still contains the same numeric indices.
            coordinator.lastAppliedSelection = nil
        }
    }

    private func applyPropertyChange(collectionView: NSCollectionView, coordinator _: Coordinator) {
        // No FLIP animation here on purpose: spacing / columns /
        // targetSize are slider-driven, and a continuous slider fires
        // dozens of changes per second. Stacking 200ms FLIP animations
        // on each tick reads as stutter — direct invalidation tracks
        // the slider 1:1 instead.
        updateLayoutProperties(collectionView.collectionViewLayout)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        collectionView.collectionViewLayout?.invalidateLayout()
        CATransaction.commit()
    }

    static func itemIdentifier(for style: ItemStyle) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier(rawValue: "ThumbnailItem.\(style.rawValue)")
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
}

// MARK: - Coordinator

public class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var parent: CollectionLayoutView
    var lastAppliedSelection: Set<IndexPath>?

    var lastLayoutMode: LayoutMode?
    var lastItemStyle: ItemStyle?
    var lastItemCount: Int = -1
    var lastItemIDs: [UUID] = []
    var lastItemsSnapshot: DynamicLayoutItemsSnapshot?
    var itemsSnapshotCache = ItemsSnapshotCache()
    var lastSpacing: CGFloat = -1
    var lastColumns: Int = -1
    var lastTargetSize: CGFloat?
    var actionHandler: (any ItemActionHandler)?
    var dropValidator: DropValidator?
    var dropPerformer: DropPerformer?
    var syncImageProvider: SyncImageProvider
    var asyncImageProvider: ImageProvider
    weak var collectionView: NSCollectionView?
    struct FolderTarget {
        let sequence: Int
        let path: IndexPath
        let url: URL
    }

    var validatedFolder: FolderTarget?
    var draggedIndexPaths: Set<IndexPath> = []
    var isDragging = false
    var isProcessingDrop = false
    var pendingDropIndex: Int?
    let dragSession = DragSessionState()
    /// Source-side cell snapshots captured at `willBeginAt`. Used to
    /// restore the preview when the cursor returns to this collection
    /// view after hovering over a different drop target. Cleared in
    /// `endedAt`.
    var sourceComponentsByURL: [URL: [NSDraggingImageComponent]] = [:]

    // Scroll-position cache: folder URL → first visible item index
    static var scrollCache: [URL: Int] = [:]
    var currentFolderURL: URL?

    init(_ parent: CollectionLayoutView) {
        self.parent = parent
        actionHandler = parent.actionHandler
        syncImageProvider = parent.syncImageProvider
        asyncImageProvider = parent.asyncImageProvider
    }

    public func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
        parent.layoutItems.count
    }

    public func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let identifier = CollectionLayoutView.itemIdentifier(for: parent.itemStyle)

        guard indexPath.item < parent.layoutItems.count else {
            return collectionView.makeItem(withIdentifier: identifier, for: indexPath)
        }

        let frame = parent.layoutItems[indexPath.item]
        // swiftlint:disable:next force_cast
        let item = collectionView.makeItem(withIdentifier: identifier, for: indexPath) as! ThumbnailItem
        item.itemStyle = parent.itemStyle

        let cellSize = collectionView.layoutAttributesForItem(at: indexPath)?.frame.size
        let maxDim = max(cellSize?.width ?? 256, cellSize?.height ?? 256)

        // Layout-level scale drives the photo-frame matte thickness
        // so it stays uniform across cells in the same layout. For
        // horizontalFlow the cell height is what's uniform (the
        // toolbar slider is decoupled there), for everything else the
        // toolbar slider's targetSize is the right reference.
        item.scaleReference = parent.layoutMode == .horizontalFlow
            ? cellSize?.height ?? parent.targetSize
            : parent.targetSize

        // Resolve frame ID → URL via the host-injected closure.
        // This is an O(N) lookup in the host's FileLayoutItem array.
        // Acceptable because cell reuse limits call frequency to visible cells.
        if let url = parent.urlForFrame(frame.id) {
            item.configure(
                with: url,
                maxDimension: maxDim,
                syncProvider: syncImageProvider,
                asyncProvider: asyncImageProvider
            )
        }
        return item
    }

    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt _: Set<IndexPath>) {
        publishSelection(from: collectionView)
        QuickLookHelpers.reloadPanelIfVisible()
    }

    public func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt _: Set<IndexPath>) {
        publishSelection(from: collectionView)
        QuickLookHelpers.reloadPanelIfVisible()
    }

    // MARK: - Quick Look Helpers

    var selectedURLs: [URL] {
        urls(for: parent.selection)
    }

    /// Resolves index paths to URLs directly, independent of the SwiftUI
    /// `selection` binding. Right-click selects programmatically (setting
    /// `selectionIndexPaths`), which does NOT fire `didSelectItemsAt`, so
    /// `parent.selection` is stale at that moment — the context menu must
    /// resolve from the collection view's live `selectionIndexPaths` instead.
    func urls(for indexPaths: Set<IndexPath>) -> [URL] {
        indexPaths
            .sorted { $0.item < $1.item }
            .compactMap { fileURL(at: $0) }
    }

    func fileURL(at indexPath: IndexPath) -> URL? {
        guard indexPath.count == 2, indexPath.section == 0, parent.layoutItems.indices.contains(indexPath.item) else { return nil }
        return parent.urlForFrame(parent.layoutItems[indexPath.item].id)
    }
}

// MARK: - Quick Look DataSource & Delegate

extension Coordinator: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public func numberOfPreviewItems(in _: QLPreviewPanel!) -> Int {
        selectedURLs.count
    }

    public func previewPanel(_: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = selectedURLs
        guard index < urls.count else { return nil }
        return urls[index] as NSURL
    }

    public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.specialKey {
        case .leftArrow?, .upArrow?:
            moveSelection(by: -1, panel: panel)
            return true
        case .rightArrow?, .downArrow?:
            moveSelection(by: 1, panel: panel)
            return true
        default:
            return event.characters == " "
        }
    }

    private func moveSelection(by delta: Int, panel: QLPreviewPanel) {
        guard let collectionView, !parent.layoutItems.isEmpty else { return }
        let current = collectionView.selectionIndexPaths.first?.item ?? 0
        let next = max(0, min(parent.layoutItems.count - 1, current + delta))
        guard next != current else { return }
        let path = IndexPath(item: next, section: 0)
        collectionView.selectionIndexPaths = [path]
        parent.selection = [path]
        collectionView.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
        panel.reloadData()
    }
}
