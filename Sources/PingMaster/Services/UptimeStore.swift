import Foundation

// Persistent hourly availability aggregation, used by the heatmap.
// For each host we keep per-hour buckets (up count / total count) and prune
// to the retention window. Stored in UserDefaults as JSON.
final class UptimeStore {
    static let shared = UptimeStore()

    struct Bucket: Codable {
        var up: Int
        var total: Int
    }

    private let key = "uptimeBuckets"
    // hostID -> [hourEpochString: Bucket]
    private var buckets: [String: [String: Bucket]] = [:]

    // Coalesced persistence: record() only mutates memory + marks dirty; a
    // background timer flushes at most once per `flushInterval`. Avoids
    // re-encoding the whole dictionary on every single ping (the old hot path).
    private let lock = NSLock()
    private var dirty = false
    private let ioQueue = DispatchQueue(label: "UptimeStore.io", qos: .utility)
    private var flushTimer: DispatchSourceTimer?
    private let flushInterval: TimeInterval = 15

    private init() {
        load()
        startFlushTimer()
    }

    private func startFlushTimer() {
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + flushInterval, repeating: flushInterval, leeway: .seconds(2))
        t.setEventHandler { [weak self] in self?.flush() }
        t.resume()
        flushTimer = t
    }

    // Epoch hour index (hours since 1970), stable across launches.
    private static func hourIndex(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970 / 3600)
    }

    func record(hostID: UUID, up: Bool, at date: Date = Date()) {
        let hid = hostID.uuidString
        let hour = String(Self.hourIndex(date))
        lock.lock()
        var host = buckets[hid] ?? [:]
        var b = host[hour] ?? Bucket(up: 0, total: 0)
        b.total += 1
        if up { b.up += 1 }
        host[hour] = b
        buckets[hid] = host
        dirty = true
        lock.unlock()
    }

    /// Heatmap grid: `days` rows (row 0 = oldest day, last = today),
    /// 24 columns (local hour 0…23). Cell = uptime fraction 0…1, or nil if
    /// no data for that hour.
    func grid(hostID: UUID, days: Int) -> [[Double?]] {
        let hid = hostID.uuidString
        lock.lock(); let host = buckets[hid] ?? [:]; lock.unlock()
        let cal = Calendar.current
        let startOfToday = cal.startOfDay(for: Date())

        var rows: [[Double?]] = []
        for dayOffset in stride(from: days - 1, through: 0, by: -1) {
            guard let dayStart = cal.date(byAdding: .day, value: -dayOffset, to: startOfToday) else {
                rows.append(Array(repeating: nil, count: 24)); continue
            }
            var row: [Double?] = []
            for hour in 0..<24 {
                guard let cellDate = cal.date(byAdding: .hour, value: hour, to: dayStart) else {
                    row.append(nil); continue
                }
                let h = String(Self.hourIndex(cellDate))
                if let b = host[h], b.total > 0 {
                    row.append(Double(b.up) / Double(b.total))
                } else {
                    row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }

    func clear(hostID: UUID) {
        lock.lock(); buckets.removeValue(forKey: hostID.uuidString); dirty = true; lock.unlock()
    }

    func clearAll() {
        lock.lock(); buckets.removeAll(); dirty = true; lock.unlock()
    }

    /// Writes the current state to disk if anything changed since the last
    /// flush. Called periodically by the timer and synchronously on app quit.
    func flush() {
        lock.lock()
        guard dirty else { lock.unlock(); return }
        let snapshot = buckets
        dirty = false
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: [String: Bucket]].self, from: data) else { return }
        buckets = decoded
    }
}
