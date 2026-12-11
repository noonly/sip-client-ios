import SwiftUI
import UIKit

struct ConversationRow: Equatable, Identifiable {
    let message: OutgoingMessage
    let quoteSource: OutgoingMessage?
    let quoteSender: String?
    let highlighted: Bool
    let photoFailed: Bool

    var id: UUID { message.id }

    func hasSameHeight(as other: Self) -> Bool {
        photoFailed == other.photoFailed && message.text == other.message.text && message.attachment == other.message.attachment
            && message.quote == other.message.quote && quoteSource?.attachment == other.quoteSource?.attachment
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
                          imageSize: imageSize, reachedLatest: reachedLatest) { row, size in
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
    var heights: [CGFloat] = [] {
        didSet { invalidateLayout() }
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
        list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "message")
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
                makeRow: @escaping (ConversationRow, CGSize?) -> AnyView) {
        source = rows
        self.request = request
        self.reduceMotion = reduceMotion
        self.imageSize = imageSize
        self.reachedLatest = reachedLatest
        self.makeRow = makeRow
        let environment = SizingEnvironment(locale: locale, typeSize: typeSize, direction: direction)
        if sizingEnvironment != environment {
            sizingEnvironment = environment
            measuredWidth = 0
        }
        guard isViewLoaded else { return }
        reconcile()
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

    private func reconcile(loadOlder: Bool = false) {
        guard !updating, !isScrolling, makeRow != nil, list.bounds.width > 0, list.bounds.height > 0 else { return }
        updating = true
        defer {
            updating = false
            premeasureOlderPage()
        }

        let anchor = firstVisibleAnchor()
        let request = request.flatMap { $0.id == completedRequest ? nil : $0 }
        let first = displayed.first.flatMap { row in source.firstIndex { $0.id == row.id } }
        let latestPageStart = max(0, source.count - Self.pageSize)
        var start = min(first ?? latestPageStart, latestPageStart)
        if loadOlder { start = max(0, start - Self.pageSize) }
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
        displayed = newRows
        if structureChanged || layoutChanged {
            UIView.performWithoutAnimation {
                if layoutChanged { layout.heights = newHeights }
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

    private func premeasureOlderPage() {
        guard measuredWidth > 0, let first = displayed.first,
              let index = source.firstIndex(where: { $0.id == first.id }), index > 0 else { return }
        let next = source[max(0, index - Self.pageSize)..<index]
        let missing = next.filter { !hasMeasurement(for: $0) }

        if missing.isEmpty {
            if wantsOlderPage && !isScrolling && list.contentOffset.y <= 80 {
                wantsOlderPage = false
                reconcile(loadOlder: true)
            }
            return
        }

        let ids = next.map(\.id)
        guard ids != prefetchIDs else { return }
        prefetchTask?.cancel()
        prefetchIDs = ids
        let width = measuredWidth
        prefetchTask = Task { @MainActor [weak self] in
            for (index, row) in missing.reversed().enumerated() {
                if index.isMultiple(of: 2) { try? await Task.sleep(for: .milliseconds(12)) }
                guard !Task.isCancelled, let self, self.measuredWidth == width else { return }
                if !self.hasMeasurement(for: row) { self.measure(row) }
            }
            guard !Task.isCancelled, let self else { return }
            self.prefetchIDs = []
            self.premeasureOlderPage()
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

    private func configure(_ cell: UICollectionViewCell, row: ConversationRow) {
        guard let makeRow else { return }
        let width = measuredWidth
        if row.message.attachment?.kind == .image, imageSizes[row.id] == nil {
            imageSizes[row.id] = imageSize?(row.message)
        }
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
        wantsOlderPage = list.contentOffset.y <= 80
        reconcile()
    }
}
