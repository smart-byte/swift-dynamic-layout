import AppKit
@testable import DynamicLayout
import Testing

@MainActor
struct CellReuseTests {
    /// Only registered identifiers resolve to a class; `makeItem` traps on the
    /// rest (untestable directly — a `fatalError` cannot be caught).
    @Test func onlyRegisteredIdentifiersResolveToAClass() {
        let identifier = NSUserInterfaceItemIdentifier("probe")
        let collection = NiblessCollectionView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        collection.registerProgrammatic(CountingCell.self, forItemWithIdentifier: identifier)

        #expect(collection.registeredItemClass(for: identifier) == CountingCell.self)
        #expect(collection.registeredItemClass(for: .init("unregistered")) == nil)
    }

    /// Every style `CollectionLayoutView` registers must resolve — the
    /// data source asks for whichever one the current `itemStyle` maps to.
    @Test func everyItemStyleIdentifierIsDistinctAndRegistrable() {
        let collection = NiblessCollectionView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        for style in ItemStyle.allCases {
            collection.registerProgrammatic(ThumbnailItem.self, forItemWithIdentifier: CollectionLayoutView.itemIdentifier(for: style))
        }
        let identifiers = Set(ItemStyle.allCases.map { CollectionLayoutView.itemIdentifier(for: $0) })

        #expect(identifiers.count == ItemStyle.allCases.count)
        for identifier in identifiers {
            #expect(collection.registeredItemClass(for: identifier) == ThumbnailItem.self)
        }
    }

    /// Cells that scrolled away have to serve the next ones, in every layout. The host registers its
    /// classes before it sets the first layout, and AppKit forgets registrations made that early.
    @Test func scrollingReusesCellsInEveryLayout() throws {
        let items = makeItems(aspectRatios: Array(repeating: 1, count: 400))
        let source = ProbeDataSource(count: items.count)
        let collection = NiblessCollectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        collection.dataSource = source
        collection.registerProgrammatic(CountingCell.self, forItemWithIdentifier: .init("probe"))
        let waterfall = WaterfallLayout(), justified = JustifiedLayout()
        waterfall.columns = 4
        waterfall.items = items
        justified.items = items
        collection.collectionViewLayout = waterfall
        let scroll = NSScrollView(frame: collection.frame)
        scroll.documentView = collection
        let window = NSWindow(contentRect: collection.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }

        for layout in [waterfall, justified] as [NSCollectionViewLayout] {
            collection.collectionViewLayout = layout
            collection.reloadData()
            scroll.contentView.scroll(to: .zero)
            settle(scroll)
            CountingCell.instances = 0
            var offset: CGFloat = 0, mostVisible = collection.visibleItems().count
            #expect(mostVisible > 0)
            while offset < layout.collectionViewContentSize.height {
                offset += 300
                scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle(scroll)
                mostVisible = max(mostVisible, collection.visibleItems().count)
                #expect(collection.visibleItems().allSatisfy { $0 is CountingCell && $0.identifier?.rawValue == "probe" })
            }
            #expect(CountingCell.instances <= mostVisible * 2)
            #expect(collection.subviews.count <= mostVisible * 4)
        }
    }

    @Test func hoverFollowsTheCellUnderTheCursor() throws {
        let layout = WaterfallLayout()
        layout.columns = 3
        layout.items = makeItems(aspectRatios: Array(repeating: 1, count: 12))
        let source = ThumbnailDataSource(count: layout.items.count)
        let collection = NiblessCollectionView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        collection.collectionViewLayout = layout
        collection.dataSource = source
        collection.registerProgrammatic(ThumbnailItem.self, forItemWithIdentifier: ThumbnailDataSource.identifier)
        let scroll = NSScrollView(frame: collection.frame)
        scroll.documentView = collection
        let window = NSWindow(contentRect: collection.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }

        collection.reloadData()
        settle(scroll)
        let first = try #require(collection.item(at: IndexPath(item: 0, section: 0)) as? ThumbnailItem)
        let second = try #require(collection.item(at: IndexPath(item: 1, section: 0)) as? ThumbnailItem)
        let firstFrame = collection.frameForItem(at: 0)
        let secondFrame = collection.frameForItem(at: 1)

        collection.updateHover(at: NSPoint(x: firstFrame.midX, y: firstFrame.midY))
        #expect(first.isHovered)
        #expect(!second.isHovered)

        collection.updateHover(at: NSPoint(x: secondFrame.midX, y: secondFrame.midY))
        #expect(!first.isHovered)
        #expect(second.isHovered)

        collection.updateHover(at: NSPoint(x: -50, y: -50))
        #expect(!second.isHovered)
    }

    private func settle(_ view: NSView) {
        for _ in 0 ..< 4 {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }
}

@MainActor
private final class ProbeDataSource: NSObject, NSCollectionViewDataSource {
    let count: Int
    init(count: Int) {
        self.count = count
    }

    func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
        count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        collectionView.makeItem(withIdentifier: .init("probe"), for: indexPath)
    }
}

@MainActor
private final class ThumbnailDataSource: NSObject, NSCollectionViewDataSource {
    static let identifier = CollectionLayoutView.itemIdentifier(for: .tile)
    let count: Int
    init(count: Int) {
        self.count = count
    }

    func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
        count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.identifier, for: indexPath)
        (item as? ThumbnailItem)?.itemStyle = .tile
        return item
    }
}

@MainActor
private final class CountingCell: NSCollectionViewItem {
    static var instances = 0

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        CountingCell.instances += 1
        super.init(nibName: nibName, bundle: bundle)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = NSView()
    }
}
