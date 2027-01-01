import SwiftUI

extension Binding {
    /// Element bindings keyed by identity instead of array position. Use in place of
    /// `ForEach($rows) { $row in … }` whenever a row contains a text field:
    ///
    ///     ForEach($rows.identifiedElements(), id: \.wrappedValue.id) { $row in … }
    ///
    /// `ForEach($rows)` hands each row a binding to "element *i*". If the array is replaced or
    /// reshaped (another item loaded into a reused editor, a row removed by a button — which on
    /// macOS doesn't take focus) while a row's field is still editing, AppKit's end-editing commit
    /// reads and writes that stale index: it traps out of range (seen in the Teams editor,
    /// 3.0.0 build 756) or writes the pending value onto a different row. These bindings find
    /// their row by `id`, and drop a late write for a row that is no longer in the array.
    func identifiedElements<Element: Identifiable>() -> [Binding<Element>] where Value == [Element] {
        wrappedValue.enumerated().map { index, element in
            self.element(element, lastKnownIndex: index)
        }
    }

    private func element<Element: Identifiable>(
        _ element: Element,
        lastKnownIndex: Int
    ) -> Binding<Element> where Value == [Element] {
        let id = element.id
        func currentIndex(in rows: [Element]) -> Int? {
            // Fast path: the row is usually still where it was when the binding was made.
            if rows.indices.contains(lastKnownIndex), rows[lastKnownIndex].id == id {
                return lastKnownIndex
            }
            return rows.firstIndex { $0.id == id }
        }
        return Binding<Element>(
            get: {
                let rows = self.wrappedValue
                return currentIndex(in: rows).map { rows[$0] } ?? element
            },
            set: { newValue in
                guard let index = currentIndex(in: self.wrappedValue) else { return }
                self.wrappedValue[index] = newValue
            }
        )
    }
}
