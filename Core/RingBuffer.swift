import Foundation

/// NSLock 同时保护存储、写指针和元素数量。返回快照后立即释放锁，不在锁内绘图。
/// @unchecked Sendable 仅用于这个有显式锁约束的类型，元素必须为 Sendable。
final class RingBuffer<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [Element?]
    private var next = 0
    private var count = 0

    init?(capacity: Int) {
        guard (1...1_000_000).contains(capacity) else { return nil }
        slots = Array(repeating: nil, count: capacity)
    }

    func append(contentsOf elements: [Element]) {
        lock.lock()
        defer { lock.unlock() }
        for element in elements.suffix(slots.count) {
            slots[next] = element
            next = (next + 1) % slots.count
            count = min(count + 1, slots.count)
        }
    }

    /// 始终按从旧到新的顺序返回。
    func snapshot(last limit: Int = .max) -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        let length = min(count, max(0, limit))
        let offset = (next - length + slots.count) % slots.count
        var result = [Element]()
        result.reserveCapacity(length)
        for index in 0..<length {
            if let element = slots[(offset + index) % slots.count] { result.append(element) }
        }
        return result
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        for offset in slots.indices { slots[offset] = nil }
        next = 0
        count = 0
    }
}
