package struct LRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Node: Sendable {
        let key: Key
        var value: Value
        var prev: Int? // toward MRU (head)
        var next: Int? // toward LRU (tail)
    }

    package let capacity: Int
    private var nodes: [Node?] = []
    private var freeIndices: [Int] = []
    private var indexByKey: [Key: Int] = [:]
    private var head: Int?
    private var tail: Int?

    package init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    package var count: Int {
        indexByKey.count
    }

    package var isEmpty: Bool {
        indexByKey.isEmpty
    }

    package var values: [Value] {
        var out: [Value] = []
        out.reserveCapacity(indexByKey.count)
        var current = head
        while let idx = current, let node = nodes[idx] {
            out.append(node.value)
            current = node.next
        }
        return out
    }

    package mutating func get(_ key: Key) -> Value? {
        guard let idx = indexByKey[key], let node = nodes[idx] else {
            return nil
        }
        moveToHead(idx)
        return node.value
    }

    package subscript(key: Key) -> Value? { peek(key) }

    package func peek(_ key: Key) -> Value? {
        guard let idx = indexByKey[key] else { return nil }
        return nodes[idx]?.value
    }

    package mutating func put(_ key: Key, _ value: Value) {
        if let existingIdx = indexByKey[key] {
            nodes[existingIdx]?.value = value
            moveToHead(existingIdx)
            return
        }
        while indexByKey.count >= capacity {
            if removeOldest() == nil {
                break
            }
        }
        let idx: Int
        if let reused = freeIndices.popLast() {
            nodes[reused] = Node(key: key, value: value, prev: nil, next: nil)
            idx = reused
        } else {
            idx = nodes.count
            nodes.append(Node(key: key, value: value, prev: nil, next: nil))
        }
        indexByKey[key] = idx
        attachAtHead(idx)
    }

    @discardableResult
    package mutating func removeValue(forKey key: Key) -> Value? {
        guard let idx = indexByKey.removeValue(forKey: key), let node = nodes[idx] else {
            return nil
        }
        unlink(idx)
        nodes[idx] = nil
        freeIndices.append(idx)
        return node.value
    }

    package mutating func remove(_ key: Key) {
        _ = removeValue(forKey: key)
    }

    @discardableResult
    package mutating func removeOldest() -> (key: Key, value: Value)? {
        guard let idx = tail, let node = nodes[idx] else {
            return nil
        }
        indexByKey.removeValue(forKey: node.key)
        unlink(idx)
        nodes[idx] = nil
        freeIndices.append(idx)
        return (node.key, node.value)
    }

    package mutating func removeAll() {
        nodes.removeAll()
        freeIndices.removeAll()
        indexByKey.removeAll()
        head = nil
        tail = nil
    }

    private mutating func unlink(_ idx: Int) {
        guard let node = nodes[idx] else { return }
        let prevIdx = node.prev
        let nextIdx = node.next
        if let p = prevIdx {
            nodes[p]?.next = nextIdx
        } else {
            head = nextIdx
        }
        if let n = nextIdx {
            nodes[n]?.prev = prevIdx
        } else {
            tail = prevIdx
        }
        nodes[idx]?.prev = nil
        nodes[idx]?.next = nil
    }

    private mutating func attachAtHead(_ idx: Int) {
        let oldHead = head
        nodes[idx]?.prev = nil
        nodes[idx]?.next = oldHead
        if let h = oldHead {
            nodes[h]?.prev = idx
        } else {
            tail = idx
        }
        head = idx
    }

    private mutating func moveToHead(_ idx: Int) {
        guard head != idx else { return }
        unlink(idx)
        attachAtHead(idx)
    }
}
