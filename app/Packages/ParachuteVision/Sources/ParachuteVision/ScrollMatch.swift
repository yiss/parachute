/// Vertical scroll detection by row-signature sequence matching.
enum ScrollMatch {
    /// Given per-row signatures of the same column strip in the current (`cur`) and previous
    /// (`prev`) image, find `dy` with `cur[i] == prev[i + dy]` (content moved up by `dy`).
    /// Returns 0 when the strip is evidently stationary, nil when undecided.
    static func columnShift(_ cur: UnsafeBufferPointer<UInt32>, _ prev: UnsafeBufferPointer<UInt32>) -> Int? {
        let n = min(cur.count, prev.count)
        if n < 24 { return nil }
        let maxSamples = 24
        let step = max(1, n / (maxSamples * 2))
        var votes: [(dy: Int, n: Int)] = []
        votes.reserveCapacity(maxSamples)
        var total = 0, samples = 0
        var i = 1
        while i + 1 < n && samples < maxSamples {
            let v = cur[i]
            // Distinctive rows only: flat background rows match anywhere.
            if v != cur[i - 1] && v != cur[i + 1] {
                samples += 1
                var found = -1, cnt = 0
                for j in 0..<n where prev[j] == v {
                    cnt += 1; found = j
                    if cnt > 1 { break }
                }
                if cnt == 1 {
                    let dy = found - i
                    total += 1
                    if let k = votes.firstIndex(where: { $0.dy == dy }) { votes[k].n += 1 } else { votes.append((dy, 1)) }
                }
                i += step
            } else {
                i += 1
            }
        }
        guard let best = votes.max(by: { $0.n < $1.n }), best.n >= 3, best.n * 2 >= total else { return nil }
        let dy = best.dy
        if dy == 0 { return 0 }
        let (a, b) = dy > 0 ? (0, n - dy) : (-dy, n)
        if b <= a + 8 { return nil }
        var matches = 0
        for k in a..<b where cur[k] == prev[k + dy] { matches += 1 }
        return matches * 10 >= (b - a) * 8 ? dy : nil
    }
}
