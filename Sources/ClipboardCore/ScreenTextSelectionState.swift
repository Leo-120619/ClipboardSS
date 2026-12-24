import CoreGraphics
import Foundation

public enum ScreenTextSource: String, Equatable, Sendable {
    case accessibility
    case ocr
}

public struct ScreenTextBlock: Equatable, Identifiable, Sendable {
    public let id: String
    public var text: String
    public var bounds: CGRect
    public var displayID: UInt32
    public var source: ScreenTextSource
    public var lineID: String?

    public init(
        id: String,
        text: String,
        bounds: CGRect,
        displayID: UInt32,
        source: ScreenTextSource,
        lineID: String? = nil
    ) {
        self.id = id
        self.text = text
        self.bounds = bounds
        self.displayID = displayID
        self.source = source
        self.lineID = lineID
    }

    public var center: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

public enum ScreenTextJoinMode: Sendable, Equatable {
    case lines
    case spaces
}

public struct ScreenTextSelectionState: Equatable, Sendable {
    public var blocks: [ScreenTextBlock]
    public private(set) var selectedIDs: Set<String>
    public private(set) var anchorID: String?
    public var joinMode: ScreenTextJoinMode
    /// The text area each word belongs to.
    private let regionByBlockID: [String: TextRegion]

    public init(
        blocks: [ScreenTextBlock],
        selectedIDs: Set<String> = [],
        anchorID: String? = nil,
        joinMode: ScreenTextJoinMode = .lines
    ) {
        let ordered = Self.orderedForReading(Self.deduplicated(blocks))
        self.blocks = ordered
        self.selectedIDs = selectedIDs
        self.anchorID = anchorID
        self.joinMode = joinMode
        self.regionByBlockID = Self.assignTextRegions(ordered)
    }

    public var canCopySelection: Bool {
        !selectedIDs.isEmpty
    }

    public var selectedText: String {
        joinedText(mode: joinMode)
    }

    public func joinedText(mode: ScreenTextJoinMode) -> String {
        let selectedBlocks = blocks.filter { selectedIDs.contains($0.id) }
        return Self.join(blocks: selectedBlocks, mode: mode)
    }

    public static func joinedText(blocks: [ScreenTextBlock], mode: ScreenTextJoinMode) -> String {
        join(blocks: orderedForReading(deduplicated(blocks)), mode: mode)
    }

    private static func join(blocks: [ScreenTextBlock], mode: ScreenTextJoinMode) -> String {
        guard !blocks.isEmpty else { return "" }

        switch mode {
        case .spaces:
            return blocks.map(\.text).joined(separator: " ")
        case .lines:
            var result = ""
            var previousLineID: String?
            var previousDisplayID: UInt32?
            for block in blocks {
                if let prevLine = previousLineID {
                    let sameDisplay = previousDisplayID == block.displayID
                    let sameLine = block.lineID == prevLine
                    result += (sameDisplay && sameLine) ? " " : "\n"
                }
                result += block.text
                previousLineID = block.lineID
                previousDisplayID = block.displayID
            }
            return result
        }
    }

    public mutating func toggle(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
            anchorID = id
        }
    }

    public mutating func select(_ id: String) {
        selectedIDs = [id]
        anchorID = id
    }

    public mutating func extend(to id: String) {
        guard let anchor = anchorID ?? selectedIDs.first else {
            select(id)
            return
        }
        guard let start = blocks.first(where: { $0.id == anchor }),
              let end = blocks.first(where: { $0.id == id })
        else {
            return
        }
        selectRange(from: start, toward: end.center)
    }

    public mutating func selectLine(containing id: String) {
        guard let block = blocks.first(where: { $0.id == id }) else { return }
        let lineID = block.lineID
        let lineBlocks = blocks.filter { $0.lineID == lineID && $0.displayID == block.displayID }
        selectedIDs = Set(lineBlocks.map(\.id))
        anchorID = lineBlocks.first?.id
    }

    public mutating func selectAll(displayID: UInt32) {
        let onDisplay = blocks.filter { $0.displayID == displayID }
        selectedIDs = Set(onDisplay.map(\.id))
        anchorID = onDisplay.first?.id
    }

    public mutating func clearSelection() {
        selectedIDs = []
        anchorID = nil
    }

    public mutating func selectBlocks(in selectionBounds: CGRect) {
        let bounds = selectionBounds.standardized
        let inRange = blocks.filter { bounds.contains($0.center) }
        selectedIDs = Set(inRange.map(\.id))
        anchorID = inRange.first?.id
    }

    public mutating func selectRange(from startPoint: CGPoint, to endPoint: CGPoint) {
        guard let start = closestBlock(to: startPoint, among: blocks) else { return }
        selectRange(from: start, toward: endPoint)
    }

    public mutating func extendRange(to endPoint: CGPoint) {
        guard let anchor = anchorID ?? selectedIDs.first,
              let start = blocks.first(where: { $0.id == anchor })
        else {
            return
        }
        selectRange(from: start, toward: endPoint)
    }

    /// Selects the text from `start` to the word closest to `point`, in reading order. It can run on
    /// into the text above or below, such as the next paragraph, but not into the text beside it:
    /// another column or window.
    private mutating func selectRange(from start: ScreenTextBlock, toward point: CGPoint) {
        guard let first = regionByBlockID[start.id],
              let end = closestBlock(to: point, among: blocks(inColumnOf: first)),
              let last = regionByBlockID[end.id]
        else {
            return
        }
        let area = first == last
            ? blocks(in: first)
            : blocks(inColumnOf: first).filter { regionByBlockID[$0.id]?.sharesColumn(with: last) == true }
        guard let startIndex = area.firstIndex(where: { $0.id == start.id }),
              let endIndex = area.firstIndex(where: { $0.id == end.id })
        else {
            return
        }
        selectedIDs = Set(area[min(startIndex, endIndex)...max(startIndex, endIndex)].map(\.id))
        anchorID = start.id
    }

    private func blocks(in region: TextRegion) -> [ScreenTextBlock] {
        blocks.filter { regionByBlockID[$0.id] == region }
    }

    private func blocks(inColumnOf region: TextRegion) -> [ScreenTextBlock] {
        blocks.filter { regionByBlockID[$0.id]?.sharesColumn(with: region) == true }
    }

    /// The word a drag means at `point`. Beside the text that is the end of the line at that height,
    /// even if a longer line above or below it ends closer.
    private func closestBlock(to point: CGPoint, among candidates: [ScreenTextBlock]) -> ScreenTextBlock? {
        let hit = candidates.filter { $0.bounds.contains(point) }.min { lhs, rhs in
            Self.squaredDistance(from: point, to: CGRect(origin: lhs.center, size: .zero))
                < Self.squaredDistance(from: point, to: CGRect(origin: rhs.center, size: .zero))
        }
        if let hit { return hit }

        guard let nearest = candidates.min(by: { lhs, rhs in
            Self.squaredDistance(from: point, to: lhs.bounds) < Self.squaredDistance(from: point, to: rhs.bounds)
        }), let region = regionByBlockID[nearest.id] else {
            return nil
        }
        let words = blocks(in: region)
        let lines = Dictionary(grouping: words, by: Self.lineKey).mapValues { line in
            line.reduce(CGRect.null) { $0.union($1.bounds) }
        }
        func distance(_ block: ScreenTextBlock) -> (CGFloat, CGFloat) {
            let line = lines[Self.lineKey(block)] ?? block.bounds
            // A step up or down counts like 50 to the side.
            let weighted = Self.gap(point.x, block.bounds.minX, block.bounds.maxX)
                + 50 * Self.gap(point.y, line.minY, line.maxY)
            return (weighted, Self.squaredDistance(from: point, to: block.bounds))
        }
        return words.min { distance($0) < distance($1) }
    }

    /// Up and down count three times, since a line runs sideways.
    private static func squaredDistance(from point: CGPoint, to bounds: CGRect) -> CGFloat {
        let dx = gap(point.x, bounds.minX, bounds.maxX)
        let dy = 3 * gap(point.y, bounds.minY, bounds.maxY)
        return dx * dx + dy * dy
    }

    /// How far a value is outside a range.
    private static func gap(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        max(lower - value, 0, value - upper)
    }

    public static func deduplicated(_ blocks: [ScreenTextBlock]) -> [ScreenTextBlock] {
        let sourcePreferred = blocks.sorted { lhs, rhs in
            if lhs.source != rhs.source {
                return lhs.source == .accessibility
            }
            return isPositionedBefore(lhs, rhs)
        }

        var accepted: [ScreenTextBlock] = []
        for block in sourcePreferred {
            if accepted.contains(where: { isDuplicate($0, block) }) {
                continue
            }
            accepted.append(block)
        }

        return accepted.sorted(by: isPositionedBefore)
    }

    /// Orders blocks top-to-bottom by line, then left-to-right within each line.
    /// Bounds use a top-left origin, so a smaller minY is higher on screen.
    static func orderedForReading(_ blocks: [ScreenTextBlock]) -> [ScreenTextBlock] {
        let lined = assignLineIDsIfNeeded(blocks)

        var lineTops: [String: CGFloat] = [:]
        for block in lined {
            let key = lineKey(block)
            lineTops[key] = min(lineTops[key] ?? .infinity, block.bounds.minY)
        }

        return lined.sorted { lhs, rhs in
            if lhs.displayID != rhs.displayID {
                return lhs.displayID < rhs.displayID
            }
            let lhsLine = lineKey(lhs)
            let rhsLine = lineKey(rhs)
            if lhsLine != rhsLine {
                let lhsTop = lineTops[lhsLine] ?? lhs.bounds.minY
                let rhsTop = lineTops[rhsLine] ?? rhs.bounds.minY
                if lhsTop != rhsTop {
                    return lhsTop < rhsTop
                }
                return lhsLine < rhsLine
            }
            if lhs.bounds.minX != rhs.bounds.minX {
                return lhs.bounds.minX < rhs.bounds.minX
            }
            return lhs.id < rhs.id
        }
    }

    private static func lineKey(_ block: ScreenTextBlock) -> String {
        "\(block.displayID)|\(block.lineID ?? block.id)"
    }

    /// Strict positional ordering (no tolerance) so the comparator stays transitive.
    private static func isPositionedBefore(_ lhs: ScreenTextBlock, _ rhs: ScreenTextBlock) -> Bool {
        if lhs.displayID != rhs.displayID {
            return lhs.displayID < rhs.displayID
        }
        if lhs.bounds.minY != rhs.bounds.minY {
            return lhs.bounds.minY < rhs.bounds.minY
        }
        if lhs.bounds.minX != rhs.bounds.minX {
            return lhs.bounds.minX < rhs.bounds.minX
        }
        return lhs.id < rhs.id
    }

    private static func isDuplicate(_ existing: ScreenTextBlock, _ candidate: ScreenTextBlock) -> Bool {
        guard existing.displayID == candidate.displayID else {
            return false
        }
        if existing.source != candidate.source {
            return iouOfBounds(existing.bounds, candidate.bounds) >= 0.5
        }
        // The texts last: almost no pair gets that far.
        return overlapRatio(existing.bounds, candidate.bounds) >= 0.6
            && normalized(existing.text) == normalized(candidate.text)
    }

    private static func normalized(_ text: String) -> String {
        text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func overlapRatio(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, !intersection.isEmpty else {
            return 0
        }
        let smallerArea = min(lhs.width * lhs.height, rhs.width * rhs.height)
        guard smallerArea > 0 else {
            return 0
        }
        return (intersection.width * intersection.height) / smallerArea
    }

    private static func iouOfBounds(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, !intersection.isEmpty else {
            return 0
        }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = (lhs.width * lhs.height) + (rhs.width * rhs.height) - intersectionArea
        guard unionArea > 0 else {
            return 0
        }
        return intersectionArea / unionArea
    }

    /// Clusters blocks that have no lineID into lines by vertical center. Blocks that already
    /// carry a lineID (e.g. words from the same OCR observation) keep it.
    static func assignLineIDsIfNeeded(_ blocks: [ScreenTextBlock]) -> [ScreenTextBlock] {
        guard blocks.contains(where: { $0.lineID == nil }) else {
            return blocks
        }

        var assigned = blocks
        let unassigned = blocks.indices.filter { blocks[$0].lineID == nil }
        let byDisplay = Dictionary(grouping: unassigned) { blocks[$0].displayID }

        for (displayID, indices) in byDisplay {
            let sorted = indices.sorted { lhs, rhs in
                let l = blocks[lhs].bounds
                let r = blocks[rhs].bounds
                if l.midY != r.midY {
                    return l.midY < r.midY
                }
                return l.minX < r.minX
            }

            var lineIndex = 0
            var lineMidY: CGFloat?
            var lineHeight: CGFloat = 0

            for index in sorted {
                let bounds = blocks[index].bounds
                // Same visual line when the block overlaps the running line band by >= 40%
                // of the smaller height; tolerates mixed font sizes and slight baseline drift.
                let sharesVisualLine: Bool
                if let midY = lineMidY {
                    let verticalOverlap = max(
                        0,
                        min(bounds.maxY, midY + lineHeight / 2) - max(bounds.minY, midY - lineHeight / 2)
                    )
                    let smallerHeight = min(bounds.height, lineHeight)
                    sharesVisualLine = smallerHeight > 0 && verticalOverlap / smallerHeight >= 0.4
                } else {
                    sharesVisualLine = false
                }

                if let midY = lineMidY, sharesVisualLine {
                    lineMidY = (midY + bounds.midY) / 2
                    lineHeight = (lineHeight + bounds.height) / 2
                } else {
                    lineIndex += 1
                    lineMidY = bounds.midY
                    lineHeight = bounds.height
                }
                assigned[index].lineID = "\(displayID):\(lineIndex)"
            }
        }

        return assigned
    }

    /// Text such as a column of a page or a window, made of pieces of lines that lie closely above one another.
    private struct TextRegion: Equatable, Sendable {
        let displayID: UInt32
        let bounds: CGRect

        /// Whether the two lie above one another rather than side by side.
        func sharesColumn(with other: TextRegion) -> Bool {
            displayID == other.displayID
                && (bounds == other.bounds || ScreenTextSelectionState.sharedWidth(bounds, other.bounds) >= 0.2)
        }
    }

    private struct LineFragment {
        var blocks: [ScreenTextBlock]
        var bounds: CGRect
        var displayID: UInt32
        var lineID: String
    }

    private static func assignTextRegions(_ blocks: [ScreenTextBlock]) -> [String: TextRegion] {
        let groupedLines = Dictionary(grouping: blocks) { block in
            "\(block.displayID)|\(block.lineID ?? block.id)"
        }
        var fragments: [LineFragment] = []

        for lineBlocks in groupedLines.values {
            let sorted = lineBlocks.sorted { $0.bounds.minX < $1.bounds.minX }
            var current: [ScreenTextBlock] = []
            var currentBounds = CGRect.null

            for block in sorted {
                let maximumWordGap = max(24, block.bounds.height * 1.5)
                if let previous = current.last,
                   block.bounds.minX - previous.bounds.maxX > maximumWordGap {
                    fragments.append(LineFragment(
                        blocks: current,
                        bounds: currentBounds,
                        displayID: previous.displayID,
                        lineID: previous.lineID ?? previous.id
                    ))
                    current = []
                    currentBounds = .null
                }
                current.append(block)
                currentBounds = currentBounds.union(block.bounds)
            }

            if let last = current.last {
                fragments.append(LineFragment(
                    blocks: current,
                    bounds: currentBounds,
                    displayID: last.displayID,
                    lineID: last.lineID ?? last.id
                ))
            }
        }

        fragments.sort { lhs, rhs in
            if lhs.displayID != rhs.displayID { return lhs.displayID < rhs.displayID }
            if lhs.bounds.minY != rhs.bounds.minY { return lhs.bounds.minY < rhs.bounds.minY }
            if lhs.bounds.minX != rhs.bounds.minX { return lhs.bounds.minX < rhs.bounds.minX }
            return lhs.lineID < rhs.lineID
        }

        var adjacency = Array(repeating: [Int](), count: fragments.count)
        for leftIndex in fragments.indices {
            for rightIndex in fragments.indices where rightIndex > leftIndex {
                if textFragmentsAreAdjacent(fragments[leftIndex], fragments[rightIndex]) {
                    adjacency[leftIndex].append(rightIndex)
                    adjacency[rightIndex].append(leftIndex)
                }
            }
        }

        var result: [String: TextRegion] = [:]
        var visited: Set<Int> = []

        for startIndex in fragments.indices where !visited.contains(startIndex) {
            var pending = [startIndex]
            var members: [LineFragment] = []
            visited.insert(startIndex)

            while let fragmentIndex = pending.popLast() {
                members.append(fragments[fragmentIndex])
                for neighbor in adjacency[fragmentIndex] where !visited.contains(neighbor) {
                    visited.insert(neighbor)
                    pending.append(neighbor)
                }
            }

            let region = TextRegion(
                displayID: fragments[startIndex].displayID,
                bounds: members.reduce(CGRect.null) { $0.union($1.bounds) }
            )
            for block in members.flatMap(\.blocks) {
                result[block.id] = region
            }
        }

        return result
    }

    /// How much of the narrower one's width both cover, from 0 to 1.
    private static func sharedWidth(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let narrower = min(lhs.width, rhs.width)
        guard narrower > 0 else { return 0 }
        return max(0, min(lhs.maxX, rhs.maxX) - max(lhs.minX, rhs.minX)) / narrower
    }

    private static func textFragmentsAreAdjacent(_ lhs: LineFragment, _ rhs: LineFragment) -> Bool {
        guard lhs.displayID == rhs.displayID, lhs.lineID != rhs.lineID else {
            return false
        }

        let verticalGap = max(
            0,
            max(lhs.bounds.minY, rhs.bounds.minY) - min(lhs.bounds.maxY, rhs.bounds.maxY)
        )
        let maximumLineGap = max(24, max(lhs.bounds.height, rhs.bounds.height) * 1.5)
        guard verticalGap <= maximumLineGap else {
            return false
        }

        let overlapsSubstantially = sharedWidth(lhs.bounds, rhs.bounds) >= 0.2
        let leftEdgesAlign = abs(lhs.bounds.minX - rhs.bounds.minX) <= max(
            36,
            max(lhs.bounds.height, rhs.bounds.height) * 2
        )
        return overlapsSubstantially || leftEdgesAlign
    }
}
