import AppKit
@testable import DynamicLayout
import SwiftUI
import Testing

@MainActor
struct DirectoryTargetTests {
    private let index = IndexPath(item: 0, section: 0)

    @Test func cachedTypesDriveFolderDropsAndMenus() {
        let missing = URL(fileURLWithPath: "/tmp/absent-\(UUID()).file", isDirectory: false)
        let handler = Types()
        let coordinator = makeCoordinator(handler: handler, url: { missing })
        #expect(coordinator.directoryURL(at: index) == nil)
        handler.folder = true
        for _ in 0 ..< 20 {
            #expect(coordinator.directoryURL(at: index) == missing)
        }
        let menu = ItemContextMenuBuilder.menu(
            for: [missing], isDirectory: true, quickLookToggle: {}, detailPreview: { _ in }, openInNewTab: { _ in }
        )
        #expect(menu.items.contains { $0.title == "Open in New Tab" })
        #expect(coordinator.directoryURL(at: IndexPath(item: 1, section: 0)) == nil)
        #expect(coordinator.directoryURL(at: IndexPath()) == nil)
    }

    @Test func staleFolderDropCannotLandOnAnotherItem() {
        let handler = Types()
        var url = FileManager.default.temporaryDirectory
        let coordinator = makeCoordinator(handler: handler, url: { url })
        #expect(coordinator.directoryURL(at: index) == url)
        handler.folder = false
        #expect(coordinator.directoryURL(at: index) == nil)
        coordinator.validatedFolder = Coordinator.FolderTarget(sequence: 17, path: index, url: url)
        #expect(coordinator.acceptedFolder(at: index, sequence: 17) == nil)
        handler.folder = true
        #expect(coordinator.acceptedFolder(at: index, sequence: 17) == url)
        #expect(coordinator.acceptedFolder(at: index, sequence: 18) == nil)
        url = url.appendingPathComponent("replacement", isDirectory: true)
        #expect(coordinator.acceptedFolder(at: index, sequence: 17) == nil)
    }

    private func makeCoordinator(handler: Types, url: @escaping () -> URL) -> Coordinator {
        CollectionLayoutView(
            layoutItems: .constant([LayoutItemFrame(size: CGSize(width: 50, height: 50))]),
            selection: .constant([]), layoutMode: .constant(.verticalFlow), itemStyle: .constant(.tile),
            itemSpacing: .constant(4), actionHandler: handler, urlForFrame: { _ in url() },
            syncImageProvider: { _, _ in nil }, asyncImageProvider: { _, _, completion in completion(nil) }
        ).makeCoordinator()
    }
}

@MainActor
private final class Types: ItemActionHandler {
    var folder: Bool?

    func directoryStatus(for _: URL, at index: Int) -> Bool? {
        index == 0 ? folder : nil
    }

    func didRequestOpenFile(_: URL) {}
    func didRequestNavigate(into _: URL) {}
    func didRequestOpenInNewTab(_: URL) {}
    func didRequestOpenInNewPane(_: URL) {}
    func didRequestOpenInNewWindow(_: URL) {}
    func didRequestDetailPreview(for _: [URL]) {}
    func didRequestCopyPath(_: [URL]) {}
    func didRequestMoveToTrash(_: [URL]) {}
    func didRequestNewFolder(in _: URL) {}
    func didRequestRevealFolderInFinder(_: URL) {}
}
