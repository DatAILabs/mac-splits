import Darwin
import Foundation

/// Reads where the main thread is while it is stuck, so a stall can be named by the function it is in. The thread is
/// stopped for a few microseconds, only raw addresses are copied while it is stopped (nothing that allocates or takes a
/// lock, or the thread that was stopped might hold what is needed), and the names are looked up after it is running again.
final class StackSampler {
    private static let maxFrames = 96
    /// Pointer authentication puts a signature in the high bits of a return address; user addresses fit in 36 bits here.
    private static let addressMask: UInt = 0x0000_000F_FFFF_FFFF
    /// The innermost frames always shown, and how many of Splits' own frames are added beyond them. A stall inside
    /// AppKit is usually 30 frames deep, and what Splits asked for is at the bottom of it.
    static let namedFrames = 8
    private static let ownFrames = 4
    /// A stall in the menu bar item's own update is shown this deep: 196 of the 439 recorded from 27 to 30 November 2026
    /// came with no change of the icon in the 2 s before, and what set the update off is further out than the frames
    /// usually shown.
    static let statusItemFrames = 20
    private static let statusItemMark = "StatusItem"

    private let thread: mach_port_t
    private let stackLow: UInt
    private let stackHigh: UInt
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: StackSampler.maxFrames)

    /// Must be created on the thread to be sampled.
    init() {
        thread = mach_thread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stackHigh = top
        stackLow = top - UInt(pthread_get_stacksize_np(pthread_self()))
    }

    deinit { frames.deallocate() }

    /// A short call chain, innermost first, or nil where it cannot be read. Called from another thread.
    func sample() -> String? {
        #if arch(arm64)
        var count = 0
        guard thread_suspend(thread) == KERN_SUCCESS else { return nil }
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        let status = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(thread, ARM_THREAD_STATE64, $0, &size) }
        }
        if status == KERN_SUCCESS {
            frames[0] = UInt(state.__pc) & Self.addressMask
            count = 1
            var frame = UInt(state.__fp) & Self.addressMask
            while count < Self.maxFrames, frame >= stackLow, frame + 16 <= stackHigh, frame % 16 == 0,
                  let record = UnsafePointer<UInt>(bitPattern: frame) {
                frames[count] = record[1] & Self.addressMask
                count += 1
                let next = record[0] & Self.addressMask
                if next <= frame { break }
                frame = next
            }
        }
        thread_resume(thread)
        guard count > 0 else { return nil }
        let names = (0..<count).map { Self.name(of: frames[$0]) }.reduce(into: [String]()) { names, name in
            if names.last != name { names.append(name) }
        }
        return Self.shorten(names)
        #else
        return nil
        #endif
    }

    /// The chain as written to the recording: the innermost frames, then the call Splits made and Splits' own frames.
    static func shorten(_ names: [String]) -> String {
        let named = names.prefix(namedFrames).contains { $0.contains(statusItemMark) } ? statusItemFrames : namedFrames
        let head = Array(names.prefix(named))
        guard let innermostOwn = names.indices.dropFirst(named).first(where: { names[$0].hasPrefix("Splits`") }) else {
            return head.joined(separator: " < ")
        }
        // The call Splits made, which is what the main thread was doing on its behalf: without it a stall inside a system
        // call read as "update", whichever of the several window-server calls in it was the one waiting.
        let called = innermostOwn - 1 >= named ? [names[innermostOwn - 1]] : []
        let gap = innermostOwn - 1 > named ? ["..."] : []
        let own = names[innermostOwn...].filter { $0.hasPrefix("Splits`") }.prefix(ownFrames)
        return (head + gap + called + own).joined(separator: " < ")
    }

    private static func name(of address: UInt) -> String {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0 else { return "?" }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        guard let symbol = info.dli_sname else { return image }
        var name = String(cString: symbol)
        if name.hasPrefix("$s"), let demangled = demangle(name) { name = demangled }
        return "\(image)`\(String(name.prefix(60)))"
    }

    private static func demangle(_ mangled: String) -> String? {
        guard let result = swift_demangle(mangled, UInt(mangled.utf8.count), nil, nil, 0) else { return nil }
        defer { free(result) }
        return String(cString: result)
    }
}

@_silgen_name("swift_demangle")
private func swift_demangle(
    _ mangled: UnsafePointer<CChar>?, _ length: UInt, _ output: UnsafeMutablePointer<CChar>?,
    _ outputLength: UnsafeMutablePointer<UInt>?, _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?
