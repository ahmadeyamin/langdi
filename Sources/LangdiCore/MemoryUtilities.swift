import Darwin
import Foundation

public enum MemoryUtilities {
    /// Returns freed malloc pages back to macOS immediately so Activity Monitor
    /// and `phys_footprint` reflect unloaded models right away.
    public static func reclaimFreedMemory() {
        malloc_zone_pressure_relief(nil, 0)
    }

    /// Returns the process's physical memory footprint in MiB (matches Activity Monitor).
    public static func currentFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}
