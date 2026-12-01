import SwiftUI

/// Left-aligned wrapping flow layout shared by topic shelf chips and paper tag chips.
struct FlowLayout: Layout {
    var columnSpacing: CGFloat = 4
    var rowSpacing: CGFloat = 2

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let width =
            proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? cache.reduce(0) { $0 + $1.width } + CGFloat(max(0, cache.count - 1)) * columnSpacing
        return CGSize(width: width, height: arrange(cache, width: width) { _, _ in })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        arrange(cache, width: bounds.width) { index, frame in
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    @discardableResult
    func arrange(_ sizes: [CGSize], width: CGFloat, place: (Int, CGRect) -> Void) -> CGFloat {
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let itemWidth = min(size.width, width)
            if origin.x > 0 && origin.x + itemWidth > width {
                origin.x = 0
                origin.y += rowHeight + rowSpacing
                rowHeight = 0
            }
            place(index, CGRect(origin: origin, size: CGSize(width: itemWidth, height: size.height)))
            origin.x += itemWidth + columnSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return origin.y + rowHeight
    }
}
