import Darwin
import Foundation

/// This process's own memory, measured and — after a scan — handed back.
///
/// Herdway's shape is one large burst followed by a long quiet window: a launch parses the session cache,
/// walks the agents' stores and builds the index, then sits still for hours with a window open. malloc keeps
/// what that burst asked for. Measured on this Mac before any of this existed: `phys_footprint` 225 MB at rest
/// against 92.9 MB of live objects (`heap`), with **47.3 MB of it in six "Malloc Large (empty)" regions** —
/// dirty pages holding nothing at all — and 32 MB more reclaimable in the small zone. The high-water mark was
/// 285 MB and nothing ever brought it down, so the number in Activity Monitor described the scan rather than
/// the app that was on screen.
enum Memory {
    /// Physical footprint in bytes: the number Activity Monitor's Memory column shows and `footprint(1)`
    /// prints. Not RSS — it excludes clean file-backed pages, which is why a 111 MB mapped `Assets.car` does
    /// not appear in it.
    static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// How much the footprint has grown since an earlier reading, in bytes, and never less than zero.
    ///
    /// The reading above is unsigned and the footprint can fall between two of them: malloc returns the pages
    /// a burst was built in whenever it likes, and a `task_info` that fails reads as 0. `after - before` then
    /// traps on the underflow — which is what it did in the middle of a full test run, as *Swift runtime
    /// failure: arithmetic overflow*, taking the test host with it and turning a green suite into a crash.
    /// A measurement that went the other way is "no growth", which is a number; an overflow is not.
    static func growth(since earlier: UInt64) -> UInt64 {
        let now = physicalFootprint()
        return now > earlier ? now - earlier : 0
    }

    // There is no `releaseFreeHeap()` here, and that is a measurement rather than an omission.
    //
    // The obvious lever for an app shaped like this is `malloc_zone_pressure_relief` — the call the system
    // makes on a memory-pressure notification — asked for at the end of a scan instead of waited for. It was
    // written, shipped into a build, and reported `reclaimed=0.0 MB in 0 ms` on every scan. Checked
    // separately against a program that allocates 76 MB and frees it: malloc had already returned the pages
    // by the time `free` came back (75.8 MB → 23.4 MB), and `pressure_relief` returned 0 for every form of
    // the call — null zone, `SIZE_MAX` goal, the default zone by name, and each zone from
    // `malloc_get_all_zones` in turn. What is left in this app after a scan is not free pages malloc is
    // sitting on; it is live objects and the fragmentation around them, and neither of those is something a
    // pressure call can hand back. The fix for those is to allocate less, which is what the rest of this
    // round does.
}
