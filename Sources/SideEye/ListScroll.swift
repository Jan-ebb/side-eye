import SwiftUI

/// Where a list with pinned group headers scrolls when the keyboard moves its selection.
///
/// `scrollTo` with no anchor counts a row under a pinned header as visible, so moving up hid the selected
/// row beneath its group's header, the first row never brought back its header or the list's top inset,
/// and moving down kept the selection on the bottom edge. Scrolling to the neighbour beyond the new row
/// keeps that row clear of the header with the next one in view, and the ends scroll all the way.
enum ListScroll {
    static let top = "list-scroll-top"
    static let bottom = "list-scroll-bottom"

    struct Target: Equatable {
        let id: AnyHashable
        let anchor: UnitPoint?
    }

    /// `ids` are the list's rows in display order, as `scrollTo` knows them.
    static func target<ID: Hashable>(in ids: [ID], to new: ID, from old: ID?) -> Target {
        guard let index = ids.firstIndex(of: new) else { return Target(id: AnyHashable(new), anchor: nil) }
        if index == 0 { return Target(id: AnyHashable(top), anchor: .top) }
        if index == ids.count - 1 { return Target(id: AnyHashable(bottom), anchor: .bottom) }
        guard let old, let previous = ids.firstIndex(of: old), previous != index else {
            return Target(id: AnyHashable(new), anchor: nil)
        }
        return Target(id: AnyHashable(ids[index < previous ? index - 1 : index + 1]), anchor: nil)
    }

    /// Where to show `id` after the whole list changed (a new filter, grouping or first appearance): the
    /// first row brings the top of the list with it.
    static func reveal<ID: Hashable>(in ids: [ID], _ id: ID, anchor: UnitPoint) -> Target {
        ids.first == id ? Target(id: AnyHashable(top), anchor: .top) : Target(id: AnyHashable(id), anchor: anchor)
    }

    static func scroll(_ proxy: ScrollViewProxy, to target: Target) {
        proxy.scrollTo(target.id, anchor: target.anchor)
    }
}

extension View {
    /// The ends `ListScroll` scrolls to. Apply after the list's own padding, so the ends include it; as
    /// backgrounds they add no spacing to the stack.
    func listScrollEnds() -> some View {
        background(alignment: .top) { Color.clear.frame(height: 1).id(ListScroll.top) }
            .background(alignment: .bottom) { Color.clear.frame(height: 1).id(ListScroll.bottom) }
    }
}
