import AppKit
@testable import DynamicLayout
import Testing

@MainActor
struct TableBackgroundTests {
    /// AppKit's separate background view is what makes a change of the row count slow.
    @Test func theTableDrawsItsBackgroundWithoutAnotherView() {
        let pane = TablePane(NiblessTableView(), appearance: .aqua)
        defer { pane.window.close() }
        for count in [3, 0, 9] {
            pane.show(count)
            #expect(pane.table.subviews.allSatisfy { $0 is NSTableRowView })
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theStripesLookLikeThoseOfAPlainTable(appearance: NSAppearance.Name) throws {
        let nibless = TablePane(NiblessTableView(), appearance: appearance)
        let plain = TablePane(NSTableView(), appearance: appearance)
        defer { nibless.window.close(); plain.window.close() }
        for count in [0, 3, 8, 200] {
            nibless.show(count)
            plain.show(count)
            // The first frame has to be right; nothing may repair it later.
            let own = try nibless.picture(), expected = try plain.picture()
            // Blending the stripes in one pass instead of two may round differently.
            let looksAlike = own == expected || zip(own, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
            #expect(looksAlike, "\(count) rows")
            let downTheMiddle = Set(stride(from: own.count / 1600, to: own.count, by: own.count / 800).map { own[$0] })
            #expect(downTheMiddle.count > 1, "no stripes at all")
        }
    }
}

/// A list the way Voilà configures it, in an offscreen window.
@MainActor
private final class TablePane: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let table: NSTableView
    private let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
    private var count = 0

    init(_ table: NSTableView, appearance: NSAppearance.Name) {
        self.table = table
        super.init()
        table.style = .inset
        table.headerView = nil
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 8, height: 4)
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.wantsLayer = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = scroll
    }

    func numberOfRows(in _: NSTableView) -> Int {
        count
    }

    func tableView(_: NSTableView, viewFor _: NSTableColumn?, row _: Int) -> NSView? {
        NSView()
    }

    func show(_ rows: Int) {
        count = rows
        table.reloadData()
        window.layoutIfNeeded()
        CATransaction.flush()
    }

    /// The finished layers, as the screen gets them. `cacheDisplay` would draw the views again.
    func picture() throws -> [UInt8] {
        let width = 1000, height = 800
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: 2, y: 2)
        try #require(scroll.layer).render(in: context)
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: width * height * 4))
    }
}
