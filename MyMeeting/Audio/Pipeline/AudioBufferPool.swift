import Foundation

/// Float32 缓冲复用（可选）。对应 buffer_pool.rs。
actor AudioBufferPool {
    private var pool: [ContiguousArray<Float>] = []
    private let maxSize: Int
    private let bufferCapacity: Int

    init(maxSize: Int, bufferCapacity: Int) {
        self.maxSize = maxSize
        self.bufferCapacity = bufferCapacity
    }

    func getBuffer() -> ContiguousArray<Float> {
        if var buf = pool.popLast() {
            buf.removeAll(keepingCapacity: true)
            buf.reserveCapacity(bufferCapacity)
            return buf
        }
        var fresh = ContiguousArray<Float>()
        fresh.reserveCapacity(bufferCapacity)
        return fresh
    }

    func returnBuffer(_ buffer: ContiguousArray<Float>) {
        guard pool.count < maxSize else { return }
        var b = buffer
        b.removeAll(keepingCapacity: true)
        pool.append(b)
    }

    var poolSize: Int { pool.count }
    func clear() { pool.removeAll() }
}
