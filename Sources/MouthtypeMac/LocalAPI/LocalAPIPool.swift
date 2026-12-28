import Darwin

/// Sizes the places for strangers to the files this process may hold open. `serve` starts no other process, so nothing
/// inherits a raised limit.
enum LocalAPIOpenFiles {
    /// Kept aside for the model's files, the listener, the standard streams and sockets that are still closing.
    static let spare = 256
    static let fewestStrangers = 64

    /// Room for every place, a socket and an upload for each request with the key, and the spare.
    static func needed(strangers: Int, connections: Int) -> Int { strangers + 2 * connections + spare }

    /// The places for strangers under a soft limit of `openFiles`, up to the number `wanted`. It doesn't go below 64,
    /// unless 64 would take more than half the limit.
    static func strangers(openFiles: Int, wanted: Int, connections: Int) -> Int {
        let fits = openFiles - needed(strangers: 0, connections: connections)
        return max(min(fits, wanted), min(fewestStrangers, wanted, openFiles / 2))
    }

    /// Raises the soft limit towards `needed`, never past the hard one and never lowering it. Returns what's in force.
    static func raise(
        to needed: Int,
        read: () -> rlimit? = {
            var limit = rlimit()
            return getrlimit(RLIMIT_NOFILE, &limit) == 0 ? limit : nil
        },
        write: (rlimit) -> Bool = {
            var limit = $0
            return setrlimit(RLIMIT_NOFILE, &limit) == 0
        }
    ) -> Int {
        // 256 is what a Mac gives a command unless told otherwise.
        guard var limit = read() else { return 256 }
        let current = limit.rlim_cur
        var target = min(rlim_t(max(0, needed)), limit.rlim_max)
        // macOS can refuse a value under the hard limit, so step back towards what's in force.
        while target > current {
            limit.rlim_cur = target
            if write(limit) { return Int(target) }
            target = current + (target - current) / 2
        }
        return Int(current)
    }
}

/// Connection numbers, oldest first, so the next one to drop is found without looking at all of them. One that no longer
/// belongs goes when it reaches the front, or in a sweep.
struct LocalAPILine {
    private var numbers: [Int] = []
    private var front = 0

    /// How many are stored, whether or not they still belong.
    var stored: Int { numbers.count }

    mutating func add(_ number: Int) { numbers.append(number) }

    mutating func first(where belongs: (Int) -> Bool) -> Int? {
        while front < numbers.count {
            if belongs(numbers[front]) { return numbers[front] }
            front += 1
        }
        numbers.removeAll(keepingCapacity: true)
        front = 0
        return nil
    }

    mutating func sweep(keeping belongs: (Int) -> Bool) {
        numbers = numbers[front...].filter(belongs)
        front = 0
    }
}
