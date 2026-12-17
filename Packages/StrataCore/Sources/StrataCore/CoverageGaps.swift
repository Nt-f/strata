import Foundation

/// Holes in a scan's top-down coverage: on a grid of `cell`-metre squares, columns with no LiDAR points
/// that are enclosed by scanned columns (not connected to the outside of the scanned area). These are
/// the spots a walk-around missed: behind furniture, a corner, under a table.
public enum CoverageGaps {
    public struct Gap: Equatable, Sendable {
        /// Centre (x, z) in metres, world frame.
        public var center: (Double, Double)
        public var area: Double
        /// Cell centres (x, z) of the gap.
        public var cells: [(Double, Double)]
        public static func == (a: Gap, b: Gap) -> Bool {
            a.center == b.center && a.area == b.area && a.cells.count == b.cells.count
        }
    }

    /// - Parameters:
    ///   - xz: point positions (x, z) in metres.
    ///   - cell: grid size; 0.25 m finds person-sized misses without flagging sparse LiDAR spots.
    ///   - minCells: smaller holes are ignored (single empty cells are usually just sparse sampling).
    ///   - minPerCell: points a cell needs to count as scanned.
    public static func find(xz: [(Double, Double)], cell: Double = 0.25, minCells: Int = 2, minPerCell: Int = 2,
                            maxCells: Int = 400 * 400) -> [Gap] {
        guard !xz.isEmpty, cell > 0 else { return [] }
        var lo = (Double.infinity, Double.infinity), hi = (-Double.infinity, -Double.infinity)
        for p in xz {
            lo = (min(lo.0, p.0), min(lo.1, p.1)); hi = (max(hi.0, p.0), max(hi.1, p.1))
        }
        // one empty ring around the scan so the outside is connected
        let nx = Int(((hi.0 - lo.0) / cell).rounded(.down)) + 4
        let nz = Int(((hi.1 - lo.1) / cell).rounded(.down)) + 4
        guard nx * nz <= maxCells else { return [] }
        // grid aligned to multiples of `cell` in world coordinates, so cell centres passed in by callers
        // that already bin (LiveMesh) fall in the middle of a cell, never on an edge
        let ox = ((lo.0 / cell).rounded(.down) - 1) * cell, oz = ((lo.1 / cell).rounded(.down) - 1) * cell
        var count = [Int](repeating: 0, count: nx * nz)
        for p in xz {
            let i = Int((p.0 - ox) / cell), k = Int((p.1 - oz) / cell)
            if i >= 0, i < nx, k >= 0, k < nz { count[k * nx + i] += 1 }
        }
        let seen = count.map { $0 >= minPerCell }
        // outside = empty cells reachable from the border
        var outside = [Bool](repeating: false, count: nx * nz)
        var stack: [Int] = []
        func push(_ i: Int, _ k: Int) {
            guard i >= 0, i < nx, k >= 0, k < nz else { return }
            let j = k * nx + i
            if !seen[j] && !outside[j] { outside[j] = true; stack.append(j) }
        }
        for i in 0..<nx { push(i, 0); push(i, nz - 1) }
        for k in 0..<nz { push(0, k); push(nx - 1, k) }
        while let j = stack.popLast() {
            let i = j % nx, k = j / nx
            push(i + 1, k); push(i - 1, k); push(i, k + 1); push(i, k - 1)
        }
        // enclosed empty cells, grouped (4-connected)
        var done = [Bool](repeating: false, count: nx * nz)
        var gaps: [Gap] = []
        for j0 in 0..<(nx * nz) where !seen[j0] && !outside[j0] && !done[j0] {
            var cells: [(Double, Double)] = []
            var st = [j0]
            done[j0] = true
            while let j = st.popLast() {
                let i = j % nx, k = j / nx
                cells.append((ox + (Double(i) + 0.5) * cell, oz + (Double(k) + 0.5) * cell))
                for (a, b) in [(i + 1, k), (i - 1, k), (i, k + 1), (i, k - 1)] where a >= 0 && a < nx && b >= 0 && b < nz {
                    let n = b * nx + a
                    if !seen[n] && !outside[n] && !done[n] { done[n] = true; st.append(n) }
                }
            }
            guard cells.count >= minCells else { continue }
            let cx = cells.reduce(0) { $0 + $1.0 } / Double(cells.count)
            let cz = cells.reduce(0) { $0 + $1.1 } / Double(cells.count)
            gaps.append(Gap(center: (cx, cz), area: Double(cells.count) * cell * cell, cells: cells))
        }
        return gaps.sorted { $0.area > $1.area }
    }
}
