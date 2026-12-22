import CoreGraphics

/// One placed tile of the treemap: which input item it belongs to and the
/// rectangle it occupies. `itemIndex` indexes the `sizes` array passed to
/// [`TreemapLayout.squarify`].
struct TreemapTile {
    let itemIndex: Int
    let rect: CGRect
}

/// Squarified treemap layout (Bruls, Huizing, van Wijk), kept free of SwiftUI
/// so the check binary can test it directly.
///
/// Determinism: items are ordered by descending weight with ties broken by the
/// input index, so the same input always produces the same layout, and the
/// returned tiles are sorted by `itemIndex`. Areas are proportional to the
/// weights and sum to the bounds area within floating-point error.
enum TreemapLayout {
    /// Lay out `sizes` proportionally inside `bounds`. Items with a
    /// non-positive size receive no tile; a degenerate bounds yields none.
    static func squarify(sizes: [Double], in bounds: CGRect) -> [TreemapTile] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }

        var ordered: [(index: Int, weight: Double)] = []
        for (index, size) in sizes.enumerated() where size > 0 {
            ordered.append((index, size))
        }
        guard !ordered.isEmpty else { return [] }

        // Scale the weights so the tile areas sum to the bounds area.
        let total = ordered.reduce(0) { $0 + $1.weight }
        let boundsArea = Double(bounds.width) * Double(bounds.height)
        let scale = boundsArea / total
        // Deterministic order: descending weight, ties by input index.
        ordered.sort { lhs, rhs in
            lhs.weight != rhs.weight ? lhs.weight > rhs.weight : lhs.index < rhs.index
        }

        func scaledAreas(_ row: [(index: Int, weight: Double)]) -> [Double] {
            row.map { $0.weight * scale }
        }

        var tiles: [TreemapTile] = []
        var free = bounds
        while !ordered.isEmpty {
            guard free.width > 0, free.height > 0 else { break }
            // A row is laid against the shorter side of the free rect.
            let side = min(free.width, free.height)
            var row = [ordered.removeFirst()]
            var worst = worstRatio(row.map { $0.weight * scale }, side: side)
            // Extend the row while the worst aspect ratio keeps improving.
            while let next = ordered.first {
                let candidate = worstRatio(row.map { $0.weight * scale } + [next.weight * scale],
                                           side: side)
                guard candidate < worst else { break }
                row.append(ordered.removeFirst())
                worst = candidate
            }
            free = placeRow(row.map { ($0.index, $0.weight * scale) }, in: free, into: &tiles)
        }
        return tiles.sorted { $0.itemIndex < $1.itemIndex }
    }

    /// Worst aspect ratio a row of scaled `areas` would produce when laid in a
    /// strip spanning side `side`. Lower is more square; the layout keeps
    /// extending the row while this improves.
    private static func worstRatio(_ areas: [Double], side: Double) -> Double {
        let sum = areas.reduce(0, +)
        guard sum > 0, side > 0 else { return .infinity }
        let thickness = sum / side
        guard thickness > 0 else { return .infinity }
        var worst = 0.0
        for area in areas where area > 0 {
            let extent = area / thickness
            guard extent > 0 else { continue }
            worst = max(worst, max(thickness / extent, extent / thickness))
        }
        return worst
    }

    /// Place one row of scaled areas as a strip against the shorter side of
    /// `rect`, and return what is left of `rect` after the strip.
    private static func placeRow(_ row: [(index: Int, area: Double)],
                                 in rect: CGRect,
                                 into tiles: inout [TreemapTile]) -> CGRect {
        let rowArea = row.reduce(0) { $0 + $1.area }
        guard rowArea > 0 else { return rect }

        if rect.width >= rect.height {
            // Vertical strip on the left; the items stack top to bottom.
            let stripWidth = rowArea / rect.height
            var y = rect.minY
            for (index, area) in row {
                let height = area / stripWidth
                tiles.append(TreemapTile(itemIndex: index,
                                         rect: CGRect(x: rect.minX, y: y,
                                                      width: stripWidth, height: height)))
                y += height
            }
            return CGRect(x: rect.minX + stripWidth, y: rect.minY,
                          width: max(0, rect.width - stripWidth), height: rect.height)
        }
        // Horizontal strip on top; the items stack left to right.
        let stripHeight = rowArea / rect.width
        var x = rect.minX
        for (index, area) in row {
            let width = area / stripHeight
            tiles.append(TreemapTile(itemIndex: index,
                                     rect: CGRect(x: x, y: rect.minY,
                                                  width: width, height: stripHeight)))
            x += width
        }
        return CGRect(x: rect.minX, y: rect.minY + stripHeight,
                      width: rect.width, height: max(0, rect.height - stripHeight))
    }
}