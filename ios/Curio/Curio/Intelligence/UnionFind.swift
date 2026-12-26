import Foundation

/// Disjoint-set used by clustering. Generalizes the inline union-find in
/// `SemanticOrganizer.clusterLeftoversSameDim`.
struct UnionFind: Sendable {
    private var parent: [Int]

    init(count: Int) {
        parent = Array(0..<max(count, 0))
    }

    mutating func find(_ x: Int) -> Int {
        guard parent.indices.contains(x) else { return x }
        var root = x
        while parent[root] != root {
            parent[root] = parent[parent[root]]
            root = parent[root]
        }
        return root
    }

    mutating func union(_ a: Int, _ b: Int) {
        let ra = find(a)
        let rb = find(b)
        if ra != rb { parent[rb] = ra }
    }

    mutating func groups(minimumSize: Int = 1) -> [[Int]] {
        var buckets: [Int: [Int]] = [:]
        for index in parent.indices {
            buckets[find(index), default: []].append(index)
        }
        return buckets.values.filter { $0.count >= minimumSize }
    }
}
