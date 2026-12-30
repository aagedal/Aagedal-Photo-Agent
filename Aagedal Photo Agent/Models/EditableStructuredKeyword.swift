import Foundation
import Observation

/// Mutable, reference-type counterpart to `StructuredKeyword`, used by the
/// in-app tree editor. Reference semantics let the editor rebind nodes between
/// parents (indent/outdent/move) without copying whole subtrees.
@Observable
final class EditableStructuredKeyword: Identifiable {
    let id: UUID
    var name: String
    var kind: StructuredKeyword.Kind
    var title: String?
    var synonyms: [String]
    var relatedKeywords: [String]
    var children: [EditableStructuredKeyword]
    /// Tracked so indent / outdent / move-up / move-down operations can find a
    /// node's siblings without walking the whole tree. Reassigned whenever the
    /// node is moved.
    @ObservationIgnored weak var parent: EditableStructuredKeyword?

    init(
        id: UUID = UUID(),
        name: String,
        kind: StructuredKeyword.Kind,
        title: String? = nil,
        synonyms: [String] = [],
        relatedKeywords: [String] = [],
        children: [EditableStructuredKeyword] = [],
        parent: EditableStructuredKeyword? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.title = StructuredKeyword.sanitizedTitle(title)
        self.synonyms = synonyms
        self.relatedKeywords = relatedKeywords
        self.children = children
        self.parent = parent
        for child in children { child.parent = self }
    }

    /// Builds an editable tree from an immutable parsed tree. The synthetic
    /// "root" returned has `nil` parent and holds the file's top-level nodes
    /// as its children — having a single root simplifies the editor's
    /// add-sibling and indent-into-previous-sibling operations at the top level.
    static func root(from roots: [StructuredKeyword]) -> EditableStructuredKeyword {
        let synthetic = EditableStructuredKeyword(name: "", kind: .container)
        synthetic.children = roots.map { convert($0, parent: synthetic) }
        return synthetic
    }

    private static func convert(_ node: StructuredKeyword, parent: EditableStructuredKeyword) -> EditableStructuredKeyword {
        let copy = EditableStructuredKeyword(
            id: node.id,
            name: node.name,
            kind: node.kind,
            title: node.title,
            synonyms: node.synonyms,
            relatedKeywords: node.relatedKeywords,
            parent: parent
        )
        copy.children = node.children.map { convert($0, parent: copy) }
        return copy
    }

    /// Returns the immutable snapshot of this subtree's children (used when the
    /// "root" is the synthetic wrapper from `root(from:)`).
    func snapshotChildren() -> [StructuredKeyword] {
        children.map { $0.snapshot() }
    }

    /// Returns an immutable copy of this subtree.
    func snapshot() -> StructuredKeyword {
        StructuredKeyword(
            id: id,
            name: name,
            kind: kind,
            title: title,
            synonyms: synonyms,
            relatedKeywords: relatedKeywords,
            children: children.map { $0.snapshot() }
        )
    }

    /// Depth of this node from the synthetic root (synthetic root = -1, its
    /// children = 0). Useful for indenting the tree view.
    var depthFromRoot: Int {
        var depth = -1
        var current: EditableStructuredKeyword? = self
        while let c = current {
            depth += 1
            current = c.parent
        }
        return depth
    }

    var hasChildren: Bool { !children.isEmpty }
    var isContainer: Bool { kind == .container }
    var isKeyword: Bool { kind == .keyword }

    // MARK: - Moving

    /// Whether this node can be moved, with everything under it, to the end of `target`'s
    /// children. False when it is already there, when `target` is the node itself or one of its
    /// descendants (which would make a cycle), or when the node is the synthetic root.
    func canMove(into target: EditableStructuredKeyword) -> Bool {
        guard parent != nil, self !== target, parent !== target else { return false }
        var cursor: EditableStructuredKeyword? = target
        while let current = cursor {
            if current === self { return false }
            cursor = current.parent
        }
        return true
    }

    /// Moves this node, with everything under it, to the end of `target`'s children.
    @discardableResult
    func move(into target: EditableStructuredKeyword) -> Bool {
        guard canMove(into: target),
              let oldParent = parent,
              let index = oldParent.children.firstIndex(where: { $0 === self }) else { return false }
        oldParent.children.remove(at: index)
        parent = target
        target.children.append(self)
        return true
    }

    /// Names of the real (non-root) ancestors, outermost first.
    var ancestorNames: [String] {
        var names: [String] = []
        var cursor = parent
        while let current = cursor, current.parent != nil {
            names.insert(current.name, at: 0)
            cursor = current.parent
        }
        return names
    }

    /// Where `node` can go with Move to Category…, called on the synthetic root. The top level
    /// comes first, then every category, plus every keyword that already has children, in tree
    /// order. Places the node can't go (itself, its descendants, its current parent) are left out.
    func moveDestinations(for node: EditableStructuredKeyword) -> [EditableStructuredKeywordMoveDestination] {
        var destinations: [EditableStructuredKeywordMoveDestination] = []
        if node.canMove(into: self) {
            destinations.append(EditableStructuredKeywordMoveDestination(node: self, isTopLevel: true, path: []))
        }
        func walk(_ current: EditableStructuredKeyword, path: [String]) {
            for child in current.children {
                // A node's own subtree can never hold a destination for it.
                guard child !== node else { continue }
                if (child.isContainer || child.hasChildren), node.canMove(into: child) {
                    destinations.append(EditableStructuredKeywordMoveDestination(node: child, isTopLevel: false, path: path))
                }
                walk(child, path: path + [child.name])
            }
        }
        walk(self, path: [])
        return destinations
    }
}

/// One choice in the editor's Move to Category… list.
struct EditableStructuredKeywordMoveDestination: Identifiable {
    /// The node that becomes the new parent; the synthetic root for the top level.
    let node: EditableStructuredKeyword
    let isTopLevel: Bool
    /// Names of the destination's ancestors, outermost first (empty at the top level).
    let path: [String]

    var id: UUID { node.id }
    var name: String { node.name }
    /// The full path including the destination itself, e.g. `["Sport", "Fotball"]`.
    var fullPath: [String] { isTopLevel ? [] : path + [node.name] }
}
