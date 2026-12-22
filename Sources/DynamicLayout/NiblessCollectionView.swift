//
//  NiblessCollectionView.swift
//
//
//  Created by Mario Heubach on 29.04.24.
//

import AppKit
import Quartz

/// NSCollectionView subclass that bypasses nib loading, supports Quick Look,
/// context menus, double-click, and a custom drop indicator.
///
/// Internal to the package — not part of the public API surface.
/// External callers interact with CollectionLayoutView (NSViewRepresentable)
/// rather than with this raw AppKit subclass.
class NiblessCollectionView: NSCollectionView {
    override func setFrameSize(_ newSize: NSSize) {
        let layout = collectionViewLayout
        let newBounds = NSRect(origin: bounds.origin, size: newSize)
        let needsGeometry = frame.size != newSize && (layout?.shouldInvalidateLayout(forBoundsChange: newBounds) ?? false)
        super.setFrameSize(newSize)
        // Retained hosting views can catch up through a frame assignment rather
        // than AppKit's live-resize path. Explicitly invalidate that geometry so
        // visible cells do not retain the previous tab/window dimensions.
        if needsGeometry { layout?.invalidateLayout() }
    }

    private var programmaticClasses: [NSUserInterfaceItemIdentifier: NSCollectionViewItem.Type] = [:]
    /// Tokens for window-key notifications. Re-registered on
    /// `viewDidMoveToWindow` so a tab tearoff that moves us into a
    /// different window keeps the active-state appearance accurate.
    private var keyWindowObservers: [NSObjectProtocol] = []

    weak var quickLookCoordinator: Coordinator?

    /// A click into an inactive window selects right away, like Finder.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    var actionHandler: (any ItemActionHandler)?

    /// Pending "Finder slow-second-click" rename trigger. Cancelled
    /// on every fresh mouseDown so a double-click never gets
    /// misread as a slow-second-click on the same row. ~0.5 s
    /// matches macOS HIG.
    private var pendingRenameWorkItem: DispatchWorkItem?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installHoverTrackingIfNeeded()
        let center = NotificationCenter.default
        keyWindowObservers.forEach(center.removeObserver)
        keyWindowObservers.removeAll()
        guard let window else { return }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
        ]
        keyWindowObservers = names.map { name in
            center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.refreshActiveSelectionAppearance()
            }
        }
        // Initial pass — picks up the right colour as soon as the
        // collection appears in its window.
        refreshActiveSelectionAppearance()
    }

    deinit {
        keyWindowObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Pane-level focus changes within the same key window also need
    /// to trigger a refresh — clicking in a sibling pane shifts the
    /// window's first-responder away from this collection view, and
    /// the selection should fade to the inactive tint just like
    /// NSTableView does for the list pane in that case.
    ///
    /// Both callbacks fire *before* `NSWindow` actually transfers its
    /// `firstResponder` pointer, so we hop async to make sure the
    /// items see the post-transit value. Without that hop the cells
    /// read a stale first-responder and the swap doesn't paint.
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        DispatchQueue.main.async { [weak self] in
            self?.refreshActiveSelectionAppearance()
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        DispatchQueue.main.async { [weak self] in
            self?.refreshActiveSelectionAppearance()
        }
        return result
    }

    /// Tells every visible `ThumbnailItem` to recompute its selection
    /// colour. Driven by window-key and first-responder changes so
    /// non-list layouts get the same active / inactive distinction
    /// NSTableView gives the list view for free.
    private func refreshActiveSelectionAppearance() {
        for item in visibleItems() {
            (item as? ThumbnailItem)?.refreshActiveSelectionAppearance()
        }
    }

    func registerProgrammatic(
        _ itemClass: NSCollectionViewItem.Type,
        forItemWithIdentifier identifier: NSUserInterfaceItemIdentifier
    ) {
        programmaticClasses[identifier] = itemClass
        register(itemClass, forItemWithIdentifier: identifier)
    }

    /// AppKit forgets classes that were registered before the view got a layout. The next dequeue then
    /// looks for a nib named after the identifier and throws, so every layout gets the classes again.
    override var collectionViewLayout: NSCollectionViewLayout? {
        didSet {
            for (identifier, itemClass) in programmaticClasses {
                register(itemClass, forItemWithIdentifier: identifier)
            }
        }
    }

    /// Dequeues from AppKit's reuse queue. AppKit keeps every cell that scrolled away as a hidden
    /// subview for reuse, so building new ones instead kept all of them and their images alive.
    override func makeItem(
        withIdentifier identifier: NSUserInterfaceItemIdentifier,
        for indexPath: IndexPath
    ) -> NSCollectionViewItem {
        guard programmaticClasses[identifier] != nil else {
            fatalError("Unknown item identifier: \(identifier.rawValue)")
        }
        let item = super.makeItem(withIdentifier: identifier, for: indexPath)
        item.identifier = identifier
        return item
    }

    /// Internal for tests: the class an identifier resolves to, or `nil` when
    /// it was never registered — `makeItem` traps on those.
    func registeredItemClass(for identifier: NSUserInterfaceItemIdentifier) -> NSCollectionViewItem.Type? {
        programmaticClasses[identifier]
    }

    // MARK: - Hover

    /// One tracking area for the whole collection: per-cell areas made AppKit
    /// walk every cell's subviews on each scroll tick to mark them dirty.
    private var hoverTrackingArea: NSTrackingArea?
    private weak var hoveredItem: ThumbnailItem?

    private func installHoverTrackingIfNeeded() {
        guard hoverTrackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHoveredItem(nil)
    }

    /// Internal for tests; `point` is in the collection view's coordinates.
    func updateHover(at point: NSPoint) {
        let item = indexPathForItem(at: point).flatMap { self.item(at: $0) as? ThumbnailItem }
        setHoveredItem(item)
    }

    private func setHoveredItem(_ item: ThumbnailItem?) {
        if hoveredItem !== item {
            hoveredItem?.isHovered = false
        }
        // Always re-assert: a reused cell resets its flag in `prepareForReuse`.
        item?.isHovered = true
        hoveredItem = item
    }

    // MARK: - Quick Look + Inline Rename Triggers

    override func keyDown(with event: NSEvent) {
        // Return on a single-selected cell → enter inline rename
        // mode. Routed through `actionHandler` once the user
        // confirms the new name. Falls through for the keyless
        // selection case so arrow-key navigation isn't blocked.
        if event.keyCode == 0x24, // kVK_Return
           selectionIndexPaths.count == 1,
           let indexPath = selectionIndexPaths.first,
           !isAnyVisibleCellEditing
        {
            triggerRename(at: indexPath)
            return
        }
        if event.characters == " " {
            QuickLookHelpers.togglePanel()
        } else {
            super.keyDown(with: event)
        }
    }

    /// Whether any visible cell is currently in inline-rename mode
    /// — used to gate competing UI (a click during edit shouldn't
    /// retrigger rename, a Return shouldn't fire a second time).
    private var isAnyVisibleCellEditing: Bool {
        visibleItems().contains { ($0 as? ThumbnailItem)?.isEditingCaption == true }
    }

    private func triggerRename(at indexPath: IndexPath) {
        guard let cell = item(at: indexPath) as? ThumbnailItem,
              let url = cell.representedFileURL
        else { return }
        cell.beginCaptionEditing(
            isDirectory: actionHandler?.directoryStatus(for: url, at: indexPath.item),
            commit: { [weak self] newName in
                self?.actionHandler?.didRequestRename(url, to: newName)
            },
            cancel: {}
        )
    }

    override func acceptsPreviewPanelControl(_: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = quickLookCoordinator
        panel.delegate = quickLookCoordinator
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    // MARK: - Context Menu

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedIndexPath = indexPathForItem(at: point)

        // Background click — no item under cursor. Show the pane-level
        // menu (New Folder, Reveal in Finder, …) instead of falling
        // through to a no-op.
        if clickedIndexPath == nil {
            if let coordinator = quickLookCoordinator,
               let folderURL = coordinator.currentFolderURL
            {
                let menu = BackgroundContextMenuBuilder.menu(
                    forFolder: folderURL,
                    newFolder: { [weak self] in self?.actionHandler?.didRequestNewFolder(in: folderURL) },
                    revealInFinder: { [weak self] in self?.actionHandler?.didRequestRevealFolderInFinder(folderURL) }
                )
                NSMenu.popUpContextMenu(menu, with: event, for: self)
                return
            }
            super.rightMouseDown(with: event)
            return
        }

        // Select item under cursor if not already selected
        if let indexPath = clickedIndexPath,
           !selectionIndexPaths.contains(indexPath)
        {
            selectionIndexPaths = [indexPath]
        }

        guard let coordinator = quickLookCoordinator else {
            super.rightMouseDown(with: event)
            return
        }

        // Resolve from the collection view's live selection, not the SwiftUI
        // `selection` binding: the programmatic select above doesn't fire
        // `didSelectItemsAt`, so the binding (and `coordinator.selectedURLs`)
        // is still stale here and would bail to a no-op (no menu).
        let urls = coordinator.urls(for: selectionIndexPaths)
        guard !urls.isEmpty else {
            super.rightMouseDown(with: event)
            return
        }

        let menu = ItemContextMenuBuilder.menu(
            for: urls,
            isDirectory: urls.count == 1 ? clickedIndexPath.flatMap { actionHandler?.directoryStatus(for: urls[0], at: $0.item) } : nil,
            quickLookToggle: { QuickLookHelpers.togglePanel() },
            detailPreview: { [weak self] urls in self?.actionHandler?.didRequestDetailPreview(for: urls) },
            openInNewTab: { [weak self] url in self?.actionHandler?.didRequestOpenInNewTab(url) },
            openInNewWindow: { [weak self] url in self?.actionHandler?.didRequestOpenInNewWindow(url) },
            openInNewPane: { [weak self] url in self?.actionHandler?.didRequestOpenInNewPane(url) },
            copyPath: { [weak self] urls in self?.actionHandler?.didRequestCopyPath(urls) },
            // Rename routes back through the same indexPath the right-
            // click selected, so the cell can enter inline-edit mode
            // (rather than firing a free-form rename dialog at the host).
            rename: { [weak self] _ in
                guard let self,
                      let indexPath = clickedIndexPath
                else { return }
                triggerRename(at: indexPath)
            },
            moveToTrash: { [weak self] urls in self?.actionHandler?.didRequestMoveToTrash(urls) },
            additionalItems: actionHandler?.additionalContextMenuItems(for: urls) ?? []
        )
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: - Double-Click + Click-on-Selected

    override func mouseDown(with event: NSEvent) {
        // Capture the pre-click state — `super.mouseDown` will mutate
        // `selectionIndexPaths` if the click landed in empty space or
        // on a different cell, so we have to read what was selected
        // BEFORE that for the slow-second-click rename detection.
        let point = convert(event.locationInWindow, from: nil)
        let clickedIndex = indexPathForItem(at: point)
        let preSelection = selectionIndexPaths
        let wasSinglySelected = clickedIndex.map { preSelection == [$0] } ?? false

        // Cancel any in-flight rename schedule. A second mouseDown
        // within the slow-click window aborts the first; a
        // double-click also lands here twice (clickCount 1 then 2)
        // so the abort fires before the double-click handler runs.
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil

        super.mouseDown(with: event)

        if event.clickCount == 2 {
            if let clickedIndex, let url = quickLookCoordinator?.fileURL(at: clickedIndex) {
                let cmdHeld = event.modifierFlags.contains(.command)
                dispatchDoubleClick(url: url, index: clickedIndex.item, cmdHeld: cmdHeld)
            }
            return
        }

        guard event.clickCount == 1,
              wasSinglySelected,
              let indexPath = clickedIndex,
              !isAnyVisibleCellEditing
        else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  selectionIndexPaths == [indexPath],
                  !isAnyVisibleCellEditing
            else { return }
            triggerRename(at: indexPath)
        }
        pendingRenameWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func dispatchDoubleClick(url: URL, index: Int, cmdHeld: Bool) {
        let isDir = actionHandler?.directoryStatus(for: url, at: index) ?? (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

        if isDir {
            if cmdHeld {
                // Finder convention: ⌘-double-click opens in a new tab in
                // the current pane, not a new split. Split is reachable
                // explicitly via the context menu.
                actionHandler?.didRequestOpenInNewTab(url)
            } else {
                actionHandler?.didRequestNavigate(into: url)
            }
        } else {
            actionHandler?.didRequestOpenFile(url)
        }
    }

    // MARK: - Custom Drop Indicator

    private lazy var dropIndicatorView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        view.layer?.cornerRadius = 1.5
        view.isHidden = true
        addSubview(view)
        return view
    }()

    func showDropIndicator(at frame: CGRect) {
        dropIndicatorView.frame = frame
        dropIndicatorView.isHidden = false
    }

    func hideDropIndicator() {
        dropIndicatorView.isHidden = true
    }

    /// Hide the default gap indicator that NSCollectionView adds
    /// for .before drop operations — we draw our own.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        let className = String(describing: type(of: subview))
        if className.contains("Gap") || className.contains("Drop") {
            if subview !== dropIndicatorView {
                subview.isHidden = true
            }
        }
    }

    // MARK: - Pane-Level Drop Target Highlight

    /// Paints an accent-coloured border around the enclosing scroll view
    /// while a Finder / cross-pane drag hovers over the pane's whitespace
    /// (NOT over a folder cell — those use NSCollectionView's built-in
    /// `.asDropTarget` highlight via `ThumbnailItem.highlightState`).
    /// Apple has no built-in for "drop into the whole view", so this is
    /// custom.
    func setDropTargetHighlight(_ highlighted: Bool) {
        guard let scrollView = enclosingScrollView else { return }
        scrollView.wantsLayer = true
        let layer = scrollView.layer
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = highlighted ? 3 : 0
        layer?.cornerRadius = highlighted ? 6 : 0
    }

    /// Cleans up the pane border + insertion line when the cursor leaves
    /// without a drop. Neither `endedAt` (target side) nor `acceptDrop`
    /// fires in that case.
    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        setDropTargetHighlight(false)
        hideDropIndicator()
    }
}
