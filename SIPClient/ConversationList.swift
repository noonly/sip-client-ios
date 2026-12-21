import SwiftUI
import UIKit

// History is already in display order (newest first). Use the same snapshot for
// both the visible window and its continuation, even while SQLite is being updated.
struct ConversationHistoryPage {
    struct Boundary: Equatable {
        let id: UUID
        let count: Int
    }

    static let size = 30
    let messages: [OutgoingMessage]
    let boundary: Boundary?
    let next: Boundary?

    init(history: [OutgoingMessage], recipient: String, through anchor: Boundary?) {
        var rows: [OutgoingMessage] = []
        var end = anchor == nil ? Self.size : Int.max
        var continuation: Boundary?
        for message in history where message.recipient == recipient {
            if rows.count < end {
                rows.append(message)
                if message.id == anchor?.id { end = max(Self.size, rows.count) }
            } else {
                let count = (continuation?.count ?? rows.count) + 1
                continuation = Boundary(id: message.id, count: count)
                if count == end + Self.size { break }
            }
        }
        // If a deletion removed the anchor, retain the previous depth instead
        // of exposing the whole history or starting over at the latest message.
        if end == Int.max, let anchor {
            let keep = min(rows.count, max(Self.size, anchor.count))
            let limit = min(rows.count, keep + Self.size)
            if limit > keep { continuation = Boundary(id: rows[limit - 1].id, count: limit) }
            rows.removeLast(rows.count - keep)
        }
        boundary = rows.last.map { Boundary(id: $0.id, count: rows.count) }
        next = continuation
        messages = rows.reversed()
    }
}

struct ConversationRow: Equatable, Identifiable {
    let message: OutgoingMessage
    let quoteSource: OutgoingMessage?
    let quoteSender: String?
    let highlighted: Bool
    let photoFailed: Bool
    let photoPreparing: Bool

    var id: UUID { message.id }

    func hasSameHeight(as other: Self) -> Bool {
        photoFailed == other.photoFailed && message.text == other.message.text && message.attachment == other.message.attachment
            && message.pendingAttachmentName == other.message.pendingAttachmentName
            && message.callLog == other.message.callLog && message.quote == other.message.quote
            && quoteSource?.attachment == other.quoteSource?.attachment
            && quoteSource?.summary == other.quoteSource?.summary && quoteSender == other.quoteSender
    }
}

struct ConversationScrollRequest: Equatable {
    enum Destination: Equatable {
        case latest, message(UUID)
    }

    let id = UUID()
    let destination: Destination
}

struct ConversationList<Content: View>: UIViewControllerRepresentable {
    let rows: [ConversationRow]
    let request: ConversationScrollRequest?
    let reduceMotion: Bool
    let imageSize: (OutgoingMessage) -> CGSize?
    let reachedLatest: () -> Void
    let hasEarlierMessages: Bool
    let loadEarlier: () -> Void
    @ViewBuilder let content: (ConversationRow, CGSize?) -> Content

    func makeUIViewController(context: Context) -> ConversationListController {
        ConversationListController()
    }

    func updateUIViewController(_ controller: ConversationListController, context: Context) {
        let locale = context.environment.locale
        let typeSize = context.environment.dynamicTypeSize
        let direction = context.environment.layoutDirection
        controller.update(rows: rows, request: request, reduceMotion: reduceMotion,
                          locale: locale, typeSize: typeSize, direction: direction,
                          imageSize: imageSize, reachedLatest: reachedLatest,
                          hasEarlierMessages: hasEarlierMessages, loadEarlier: loadEarlier) { row, size in
            AnyView(content(row, size)
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.layoutDirection, direction)
                .id(row.id))
        }
    }
}

private final class ConversationListLayout: UICollectionViewLayout {
    private(set) var heights: [CGFloat] = []

    func setHeights(_ heights: [CGFloat], movingViewportBy delta: CGFloat = 0) {
        self.heights = heights
        let context = UICollectionViewLayoutInvalidationContext()
        context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
        invalidateLayout(with: context)
    }
    private var edges: [CGFloat] = [0]

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let height = heights.reduce(16, +)
        var y = max(0, collectionView.bounds.height - height)
        edges = [y]
        edges.reserveCapacity(heights.count + 1)
        for height in heights {
            y += height
            edges.append(y)
        }
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: edges.last.map { $0 + 16 } ?? 0)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        collectionView?.bounds.size != newBounds.size
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard edges.indices.contains(indexPath.item + 1) else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = CGRect(x: 0, y: edges[indexPath.item], width: collectionView?.bounds.width ?? 0,
                                  height: edges[indexPath.item + 1] - edges[indexPath.item])
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var lower = 0
        var upper = edges.count - 1
        while lower < upper {
            let mid = (lower + upper) / 2
            if edges[mid + 1] <= rect.minY { lower = mid + 1 }
            else { upper = mid }
        }
        return (lower..<edges.count - 1).prefix { edges[$0] < rect.maxY }.compactMap {
            layoutAttributesForItem(at: IndexPath(item: $0, section: 0))
        }
    }
}

final class ConversationListController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    private static let pageSize = 30
    private static let insertionSize = 8

    private let layout = ConversationListLayout()
    private lazy var list = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let sizing = UIHostingController(rootView: AnyView(EmptyView()))
    private var source: [ConversationRow] = []
    private var displayed: [ConversationRow] = []
    private var heights: [UUID: CGFloat] = [:]
    private var measuredRows: [UUID: ConversationRow] = [:]
    private var prefetchTask: Task<Void, Never>?
    private var prefetchIDs: [UUID] = []
    private var wantsOlderPage = false
    private var earlierRequestScheduled = false
    private var measurementScheduled = false
    private let olderIndicator = UIActivityIndicatorView(style: .medium)
    private let olderLabel = UILabel()
    private lazy var olderStatus: UIStackView = {
        let status = UIStackView(arrangedSubviews: [olderIndicator, olderLabel])
        status.alignment = .center
        status.spacing = 8
        status.isLayoutMarginsRelativeArrangement = true
        status.directionalLayoutMargins = .init(top: 6, leading: 10, bottom: 6, trailing: 10)
        status.backgroundColor = .secondarySystemBackground
        status.layer.cornerRadius = 12
        status.isUserInteractionEnabled = false
        status.isAccessibilityElement = true
        status.isHidden = true
        status.translatesAutoresizingMaskIntoConstraints = false
        olderLabel.font = .preferredFont(forTextStyle: .caption1)
        olderLabel.adjustsFontForContentSizeCategory = true
        olderLabel.textColor = .secondaryLabel
        olderLabel.numberOfLines = 0
        return status
    }()
    private var imageSizes: [UUID: CGSize] = [:]
    private var measuredWidth: CGFloat = 0
    private var viewportHeight: CGFloat = 0
    private var pendingHeights: [UUID: CGFloat] = [:]
    private var sizingEnvironment: SizingEnvironment?
    private var request: ConversationScrollRequest?
    private var completedRequest: UUID?
    private var makeRow: ((ConversationRow, CGSize?) -> AnyView)?
    private var imageSize: ((OutgoingMessage) -> CGSize?)?
    private var reachedLatest: (() -> Void)?
    private var hasEarlierMessages = false
    private var loadEarlier: (() -> Void)?
    private var reduceMotion = false
    private var followingLatest = true
    private var updating = false

    private struct SizingEnvironment: Equatable {
        let locale: Locale
        let typeSize: DynamicTypeSize
        let direction: LayoutDirection
    }

    override func loadView() {
        view = list
        list.backgroundColor = .clear
        list.alwaysBounceVertical = true
        list.contentInsetAdjustmentBehavior = .never
        list.keyboardDismissMode = .interactive
        list.selfSizingInvalidation = .disabled
        list.dataSource = self
        list.delegate = self
        list.register(MessageCell.self, forCellWithReuseIdentifier: "message")
        list.addSubview(olderStatus)
        NSLayoutConstraint.activate([
            olderStatus.topAnchor.constraint(equalTo: list.frameLayoutGuide.topAnchor, constant: 8),
            olderStatus.centerXAnchor.constraint(equalTo: list.frameLayoutGuide.centerXAnchor),
            olderStatus.leadingAnchor.constraint(greaterThanOrEqualTo: list.frameLayoutGuide.leadingAnchor, constant: 12),
            olderStatus.trailingAnchor.constraint(lessThanOrEqualTo: list.frameLayoutGuide.trailingAnchor, constant: -12)
        ])
        addChild(sizing)
        sizing.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !updating else { return }
        let heightChanged = viewportHeight != list.bounds.height
        viewportHeight = list.bounds.height
        reconcile()
        if heightChanged && followingLatest && !isScrolling {
            scrollToLatest()
        }
    }

    func update(rows: [ConversationRow], request: ConversationScrollRequest?, reduceMotion: Bool,
                locale: Locale, typeSize: DynamicTypeSize, direction: LayoutDirection,
                imageSize: @escaping (OutgoingMessage) -> CGSize?, reachedLatest: @escaping () -> Void,
                hasEarlierMessages: Bool, loadEarlier: @escaping () -> Void,
                makeRow: @escaping (ConversationRow, CGSize?) -> AnyView) {
        source = rows
        self.request = request
        self.reduceMotion = reduceMotion
        self.imageSize = imageSize
        self.reachedLatest = reachedLatest
        self.hasEarlierMessages = hasEarlierMessages
        self.loadEarlier = loadEarlier
        self.makeRow = makeRow
        let environment = SizingEnvironment(locale: locale, typeSize: typeSize, direction: direction)
        if sizingEnvironment != environment {
            prefetchTask?.cancel()
            prefetchIDs = []
            sizingEnvironment = environment
            measuredWidth = 0
        }
        guard isViewLoaded else { return }
        if isScrolling { premeasureOlderPage() } else { reconcile() }
    }

    private var isScrolling: Bool {
        list.isTracking || list.isDragging || list.isDecelerating
    }

    private var bottom: CGFloat {
        max(0, list.contentSize.height - list.bounds.height)
    }

    private func scrollToLatest() {
        list.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
    }

    private func firstVisibleAnchor() -> (id: UUID, displacement: CGFloat)? {
        guard let index = list.indexPathsForVisibleItems.map(\.item).min(),
              displayed.indices.contains(index),
              let frame = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return nil }
        return (displayed[index].id, frame.minY - list.contentOffset.y)
    }

    private func reconcile() {
        guard !updating, !isScrolling, makeRow != nil, list.bounds.width > 0, list.bounds.height > 0 else { return }
        updating = true
        var appending = false
        defer {
            if !appending {
                updating = false
                premeasureOlderPage()
            }
        }

        let anchor = firstVisibleAnchor()
        let request = request.flatMap { $0.id == completedRequest ? nil : $0 }
        let first = displayed.first.flatMap { row in source.firstIndex { $0.id == row.id } }
        let latestPageStart = max(0, source.count - Self.pageSize)
        var start = min(first ?? latestPageStart, latestPageStart)
        if let request, case .message(let id) = request.destination,
           let index = source.firstIndex(where: { $0.id == id }) {
            start = min(start, max(0, index - 4))
        }
        let newRows = Array(source[start...])
        let mostRecentChanged = displayed.last?.id != newRows.last?.id
        let geometryChanged = abs(list.bounds.width - measuredWidth) > 0.5

        if geometryChanged {
            measuredWidth = list.bounds.width
            heights.removeAll()
            measuredRows.removeAll()
            pendingHeights.removeAll()
            prefetchTask?.cancel()
            prefetchIDs = []
        }

        let previous = Dictionary(uniqueKeysWithValues: displayed.map { ($0.id, $0) })
        for row in newRows where !hasMeasurement(for: row) { measure(row) }
        for (id, height) in pendingHeights where heights[id] != nil {
            heights[id] = height
        }
        pendingHeights.removeAll()

        let newHeights = newRows.map { heights[$0.id] ?? 1 }
        let structureChanged = !newRows.elementsEqual(displayed, by: { $0.id == $1.id })
        let layoutChanged = layout.heights != newHeights || geometryChanged
        let oldCount = displayed.count
        if request == nil, !geometryChanged, oldCount > 0, oldCount < newRows.count,
           newRows.prefix(oldCount).elementsEqual(displayed, by: { $0.id == $1.id }) {
            appending = true
            append(newRows, heights: newHeights, previous: previous, anchor: anchor)
            return
        }
        displayed = newRows
        if structureChanged || layoutChanged {
            UIView.performWithoutAnimation {
                if layoutChanged { layout.setHeights(newHeights) }
                if structureChanged { list.reloadData() }
                list.layoutIfNeeded()
                if request == nil, followingLatest || (mostRecentChanged && newRows.last?.message.incoming != true) {
                    followingLatest = true
                    scrollToLatest()
                } else if let anchor, let index = newRows.firstIndex(where: { $0.id == anchor.id }),
                          let frame = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
                    let y = min(bottom, max(0, frame.minY - anchor.displacement))
                    list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                }
            }
        }
        if !structureChanged {
            for cell in list.visibleCells {
                guard let index = list.indexPath(for: cell)?.item, displayed.indices.contains(index) else { continue }
                let row = displayed[index]
                if geometryChanged || previous[row.id] != row { configure(cell, row: row) }
            }
        }
        if let request {
            wantsOlderPage = false
            completedRequest = request.id
            switch request.destination {
            case .latest:
                followingLatest = true
                scrollToLatest()
            case .message(let id):
                if let index = displayed.firstIndex(where: { $0.id == id }) {
                    followingLatest = false
                    list.scrollToItem(at: IndexPath(item: index, section: 0), at: .centeredVertically,
                                      animated: !reduceMotion && !structureChanged)
                }
            }
        }
    }

    private func append(_ rows: [ConversationRow], heights: [CGFloat],
                        previous: [UUID: ConversationRow], anchor: (id: UUID, displacement: CGFloat)?) {
        let added = (displayed.count..<rows.count).map { IndexPath(item: $0, section: 0) }
        UIView.performWithoutAnimation {
            list.performBatchUpdates {
                displayed = rows
                layout.setHeights(heights)
                list.insertItems(at: added)
            } completion: { [weak self] _ in
                guard let self else { return }
                for cell in self.list.visibleCells {
                    guard let index = self.list.indexPath(for: cell)?.item, self.displayed.indices.contains(index) else { continue }
                    let row = self.displayed[index]
                    if let oldRow = previous[row.id], oldRow != row { self.configure(cell, row: row) }
                }
                if !self.isScrolling, self.followingLatest || rows.last?.message.incoming != true {
                    self.followingLatest = true
                    self.scrollToLatest()
                } else if !self.isScrolling, let anchor, let index = rows.firstIndex(where: { $0.id == anchor.id }),
                          let frame = self.layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
                    let y = min(self.bottom, max(0, frame.minY - anchor.displacement))
                    self.list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                }
                self.updating = false
                if self.isScrolling { self.premeasureOlderPage() }
                else { self.reconcile() }
            }
        }
    }

    private func hasMeasurement(for row: ConversationRow) -> Bool {
        heights[row.id] != nil && measuredRows[row.id]?.hasSameHeight(as: row) == true
    }

    private func measure(_ row: ConversationRow) {
        guard let makeRow else { return }
        if imageSizes[row.id] == nil { imageSizes[row.id] = imageSize?(row.message) }
        sizing.rootView = makeRow(row, imageSizes[row.id])
        let proposedSize = CGSize(width: measuredWidth, height: .greatestFiniteMagnitude)
        heights[row.id] = max(1, ceil(sizing.sizeThatFits(in: proposedSize).height))
        measuredRows[row.id] = row
    }

    private var isNearOlderPage: Bool {
        let threshold = min(260, max(120, list.bounds.height * 0.4))
        return list.contentOffset.y <= threshold
    }

    private func showOlderStatus(_ visible: Bool) {
        guard visible == olderStatus.isHidden else { return }
        olderStatus.isHidden = !visible
        if visible {
            let title = AppLanguage.text("正在加载更早的消息…")
            olderLabel.text = title
            olderStatus.accessibilityLabel = title
            list.bringSubviewToFront(olderStatus)
            olderIndicator.startAnimating()
        } else {
            olderIndicator.stopAnimating()
        }
    }

    private func premeasureOlderPage() {
        guard !updating else { return }
        guard measuredWidth > 0, let first = displayed.first,
              let index = source.firstIndex(where: { $0.id == first.id }) else {
            showOlderStatus(false)
            return
        }
        if hasEarlierMessages, index <= Self.insertionSize, !earlierRequestScheduled {
            earlierRequestScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.earlierRequestScheduled = false
                guard self.hasEarlierMessages, let first = self.displayed.first,
                      self.source.prefix(Self.insertionSize + 1).contains(where: { $0.id == first.id }) else { return }
                self.loadEarlier?()
            }
        }
        guard index > 0 else {
            showOlderStatus(wantsOlderPage && hasEarlierMessages && isNearOlderPage)
            return
        }

        let next = source[max(0, index - Self.insertionSize)..<index]
        let missing = next.filter { !hasMeasurement(for: $0) }
        if missing.isEmpty, wantsOlderPage, isNearOlderPage {
            prepend(next)
            return
        }

        showOlderStatus(wantsOlderPage && isNearOlderPage)
        guard !missing.isEmpty else { return }
        let ids = next.map(\.id)
        guard ids != prefetchIDs else { return }
        prefetchTask?.cancel()
        prefetchIDs = ids
        let width = measuredWidth
        prefetchTask = Task { @MainActor [weak self] in
            for row in missing.reversed() {
                try? await Task.sleep(for: .milliseconds(4))
                guard !Task.isCancelled, let self, self.measuredWidth == width else { return }
                if !self.hasMeasurement(for: row) { self.measure(row) }
            }
            guard !Task.isCancelled, let self else { return }
            self.prefetchIDs = []
            self.premeasureOlderPage()
        }
    }

    private func prepend(_ page: ArraySlice<ConversationRow>) {
        let prefix = page.compactMap { heights[$0.id] }
        guard prefix.count == page.count, !prefix.isEmpty else { return }
        updating = true
        showOlderStatus(false)
        let addedHeight = prefix.reduce(0, +)
        let leadingSpace = max(0, list.bounds.height - layout.heights.reduce(16, +))
        let offset = max(0, addedHeight - leadingSpace)
        let indexPaths = prefix.indices.map { IndexPath(item: $0, section: 0) }
        UIView.performWithoutAnimation {
            list.performBatchUpdates {
                displayed.insert(contentsOf: page, at: 0)
                layout.setHeights(prefix + layout.heights, movingViewportBy: offset)
                list.insertItems(at: indexPaths)
            } completion: { [weak self] _ in
                guard let self else { return }
                self.updating = false
                self.wantsOlderPage = self.isNearOlderPage
                if self.isScrolling { self.premeasureOlderPage() }
                else { self.reconcile() }
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        displayed.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "message", for: indexPath)
        configure(cell, row: displayed[indexPath.item])
        return cell
    }

    // UIKit can prepare cells offscreen before a receipt updates the visible rows.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard displayed.indices.contains(indexPath.item) else { return }
        let row = displayed[indexPath.item]
        if (cell as? MessageCell)?.configuredRow != row { configure(cell, row: row) }
    }

    private final class MessageCell: UICollectionViewCell {
        var configuredRow: ConversationRow?
    }

    private func configure(_ cell: UICollectionViewCell, row: ConversationRow) {
        guard let makeRow else { return }
        let width = measuredWidth
        if row.message.attachment?.isImage == true, imageSizes[row.id] == nil {
            imageSizes[row.id] = imageSize?(row.message)
        }
        (cell as? MessageCell)?.configuredRow = row
        cell.contentView.clipsToBounds = true
        cell.contentConfiguration = UIHostingConfiguration {
            makeRow(row, imageSizes[row.id])
                .onGeometryChange(for: CGFloat.self) { geometry in
                    ceil(geometry.size.height)
                } action: { [weak self, weak cell] height in
                    guard let self, let cell, self.measuredWidth == width,
                          let index = self.list.indexPath(for: cell)?.item,
                          self.displayed.indices.contains(index), self.displayed[index].id == row.id,
                          let previous = self.heights[row.id], height > 0, abs(previous - height) > 0.5 else { return }
                    self.pendingHeights[row.id] = height
                    DispatchQueue.main.async { [weak self] in self?.reconcile() }
                }
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        followingLatest = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !updating, isScrolling else { return }
        let hasOlderRows = !displayed.isEmpty && (displayed.count < source.count || hasEarlierMessages)
        wantsOlderPage = hasOlderRows && isNearOlderPage
        showOlderStatus(wantsOlderPage)
        if wantsOlderPage, !measurementScheduled {
            measurementScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.measurementScheduled = false
                self.premeasureOlderPage()
            }
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleSettledScroll() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleSettledScroll()
    }

    private func scheduleSettledScroll() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isScrolling else { return }
            self.scrollSettled()
        }
    }

    private func scrollSettled() {
        followingLatest = bottom - list.contentOffset.y <= 12
        if followingLatest {
            DispatchQueue.main.async { [weak self] in self?.reachedLatest?() }
        }
        wantsOlderPage = !followingLatest && isNearOlderPage
        reconcile()
    }
}
