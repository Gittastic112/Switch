import AppKit

@MainActor
final class SwitcherPanel: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    struct Item {
        let appName: String
        let icon: NSImage?
        let windowNumber: Int
        fileprivate(set) var windowTitle: String? = nil
        fileprivate var detail: String { "Window \(windowNumber)" }
        fileprivate var accessibilityLabel: String {
            [windowTitle, appName, detail].compactMap { $0 }.joined(separator: ", ")
        }
    }

    private let panel = PassivePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: true)
    private let grid = NSCollectionView()
    private let layout = NSCollectionViewFlowLayout()
    private let scroll = NSScrollView()
    private let preview = NSImageView()
    private let previewStatus = NSTextField(labelWithString: "")
    private var gridTop: NSLayoutConstraint!
    private var previewHeightConstraint: NSLayoutConstraint!
    private let inset: CGFloat = 12
    private let gap: CGFloat = 8
    private var showsTitles = false
    private var columns = 1
    private var items: [Item] = []
    var isVisible: Bool { panel.isVisible }
    var visibleItemCount: Int {
        guard isVisible else { return 0 }
        return (0..<grid.numberOfSections).reduce(0) { $0 + grid.numberOfItems(inSection: $1) }
    }
    var highlightedIndex: Int? {
        guard isVisible, let path = grid.selectionIndexPaths.first,
              let tile = grid.item(at: path), tile.isSelected,
              tile.view.window === panel, !tile.view.visibleRect.isEmpty else { return nil }
        return path.section * columns + path.item
    }

    override init() {
        super.init()
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.title = "Window switcher"
        panel.setAccessibilityLabel("Window switcher")

        let surface = NSVisualEffectView()
        surface.material = .popover
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 16
        surface.layer?.masksToBounds = true
        panel.contentView = surface

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scroll)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setAccessibilityElement(false)
        previewStatus.textColor = .secondaryLabelColor
        previewStatus.font = .systemFont(ofSize: 13)
        for view in [preview, previewStatus] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(view)
            view.isHidden = true
        }
        gridTop = scroll.topAnchor.constraint(equalTo: surface.topAnchor, constant: inset)
        previewHeightConstraint = preview.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: surface.topAnchor, constant: inset),
            previewHeightConstraint,
            preview.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset),
            preview.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset),
            previewStatus.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            previewStatus.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset),
            gridTop,
            scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -inset)
        ])

        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = gap
        grid.collectionViewLayout = layout
        grid.backgroundColors = [.clear]
        grid.isSelectable = true
        grid.allowsMultipleSelection = false
        grid.autoresizingMask = [.width]
        grid.dataSource = self
        grid.delegate = self
        grid.register(PickerTile.self, forItemWithIdentifier: PickerTile.identifier)
        grid.setAccessibilityLabel("Available windows")
        scroll.documentView = grid
    }

    func show(items: [Item], selectedIndex: Int, screen: NSScreen? = nil,
              withPreview: Bool = false, withTitles: Bool = false) {
        guard items.indices.contains(selectedIndex),
              let display = screen ?? NSScreen.main ?? NSScreen.screens.first else { hide(); return }
        self.items = items
        showsTitles = withTitles
        let tileWidth: CGFloat = withTitles ? 214 : 138
        let tileHeight: CGFloat = withTitles ? 148 : 126
        let area = display.visibleFrame
        let maxWidth = max(1, area.width * 0.90 - 2 * inset)
        let capacity = max(1, min(7, Int((maxWidth + gap) / (tileWidth + gap))))
        let rows = (items.count + capacity - 1) / capacity
        columns = (items.count + rows - 1) / rows
        let tileArea = 2 * inset + CGFloat(columns) * min(tileWidth, maxWidth) + CGFloat(columns - 1) * gap
        let previewHeight = withPreview ? min(240, floor(area.height * 0.27)) : 0
        let previewArea = withPreview ? previewHeight + gap : 0
        previewHeightConstraint.constant = previewHeight
        gridTop.constant = inset + previewArea
        preview.isHidden = !withPreview
        preview.image = nil
        previewStatus.isHidden = true
        let width = min(area.width, max(tileArea, withPreview ? min(maxWidth, 390) : 0))
        let maxHeight = max(1, area.height * 0.75 - 2 * inset - previewArea)
        let visibleRows = max(1, min(rows, 4, Int((maxHeight + gap) / (tileHeight + gap))))
        let height = min(area.height, previewArea + 2 * inset + CGFloat(visibleRows) * tileHeight + CGFloat(visibleRows - 1) * gap)
        panel.setFrame(NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(),
                              width: width, height: height), display: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        let usableWidth = max(1, scroll.contentSize.width)
        layout.itemSize = NSSize(width: min(tileWidth, max(1, floor((usableWidth - CGFloat(columns - 1) * gap) / CGFloat(columns)))),
                                 height: tileHeight)
        grid.setFrameSize(NSSize(width: usableWidth, height: CGFloat(rows) * tileHeight + CGFloat(rows - 1) * gap))
        layout.invalidateLayout()
        grid.reloadData()
        grid.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()
        update(selectedIndex: selectedIndex)
    }

    func update(selectedIndex: Int) {
        guard items.indices.contains(selectedIndex), panel.isVisible else { return }
        let path = IndexPath(item: selectedIndex % columns, section: selectedIndex / columns)
        grid.selectionIndexPaths = [path]
        // In AppKit the horizontal edge is the top or bottom of the viewport.
        grid.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)

        let item = items[selectedIndex]
        let label = "\(item.accessibilityLabel), \(selectedIndex + 1) of \(items.count)"
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func setWindowTitle(_ title: String, at index: Int) {
        guard showsTitles, panel.isVisible, items.indices.contains(index), !title.isEmpty,
              items[index].windowTitle != title else { return }
        items[index].windowTitle = title
        let path = IndexPath(item: index % columns, section: index / columns)
        (grid.item(at: path) as? PickerTile)?.setLabels(items[index])
    }

    func setPreview(_ image: CGImage?, status: String? = nil) {
        preview.image = image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        previewStatus.stringValue = status ?? ""
        previewStatus.isHidden = preview.isHidden || status == nil
    }

    func hide() {
        guard panel.isVisible || !items.isEmpty else { return }
        for case let tile as PickerTile in grid.visibleItems() { tile.clearLabels() }
        panel.orderOut(nil)
        setPreview(nil)
        showsTitles = false
        items.removeAll()
        grid.reloadData()
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { (items.count + columns - 1) / columns }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        min(columns, max(0, items.count - section * columns))
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let tile = collectionView.makeItem(withIdentifier: PickerTile.identifier, for: indexPath) as! PickerTile
        tile.show(items[indexPath.section * columns + indexPath.item], width: layout.itemSize.width)
        return tile
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? PickerTile)?.clearLabels()
    }

    func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout,
                        insetForSectionAt section: Int) -> NSEdgeInsets {
        let count = self.collectionView(collectionView, numberOfItemsInSection: section)
        let occupied = CGFloat(count) * layout.itemSize.width + CGFloat(max(0, count - 1)) * gap
        let margin = max(0, floor((scroll.contentSize.width - occupied) / 2))
        return NSEdgeInsets(top: section == 0 ? 0 : gap, left: margin, bottom: 0, right: margin)
    }
}

private final class PassivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class TileSurface: NSView {
    var selected = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard selected else { return }
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 12, yRadius: 12)
        NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
        shape.fill()
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        (highContrast ? NSColor.labelColor : NSColor.controlAccentColor).setStroke()
        shape.lineWidth = highContrast ? 3 : 2
        shape.stroke()
    }
}

private final class PickerTile: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SwitcherTile")
    private let icon = NSImageView()
    private let name = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    override func loadView() {
        let surface = TileSurface(frame: .zero)
        view = surface
        icon.imageScaling = .scaleProportionallyUpOrDown
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        for field in [name, detail] {
            field.alignment = .center
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
        }
        for child in [icon, name, detail] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.setAccessibilityElement(false)
            surface.addSubview(child)
        }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            icon.topAnchor.constraint(equalTo: surface.topAnchor, constant: 12),
            icon.widthAnchor.constraint(equalToConstant: 62),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            name.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 7),
            name.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 7),
            name.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -7),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: name.trailingAnchor)
        ])
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.cell)
    }

    override var isSelected: Bool {
        didSet { if isViewLoaded { updateSelection() } }
    }

    func show(_ item: SwitcherPanel.Item, width: CGFloat) {
        _ = view
        name.preferredMaxLayoutWidth = max(1, width - 14)
        icon.image = item.icon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        setLabels(item)
        updateSelection()
    }

    func setLabels(_ item: SwitcherPanel.Item) {
        name.lineBreakMode = item.windowTitle == nil ? .byTruncatingTail : .byWordWrapping
        name.cell?.truncatesLastVisibleLine = true
        name.maximumNumberOfLines = item.windowTitle == nil ? 1 : 2
        name.stringValue = item.windowTitle ?? item.appName
        detail.stringValue = item.windowTitle == nil ? item.detail : "\(item.detail) · \(item.appName)"
        view.setAccessibilityLabel(item.accessibilityLabel)
    }

    func clearLabels() {
        name.stringValue = ""
        detail.stringValue = ""
        view.setAccessibilityLabel(nil)
    }

    private func updateSelection() {
        (view as? TileSurface)?.selected = isSelected
        view.setAccessibilitySelected(isSelected)
    }
}
