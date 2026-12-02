import Darwin

// ---------------------------------------------------------------------------------------------
// The process's own memory, searched for a secret's bytes
// ---------------------------------------------------------------------------------------------

/// Counts the places in this process's writable memory that hold `needle`, apart from
/// `excluding`. A secret can be left only in writable memory: the heap, a stack, a buffer.
public func copiesInOwnMemory(of needle: UnsafeRawBufferPointer, excluding: [UnsafeRawBufferPointer]) -> Int {
    let task = mach_task_self_
    var address: mach_vm_address_t = 0
    var found = 0
    let chunk = 1 << 20
    let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk + needle.count, alignment: 16)
    defer { scratch.deallocate() }
    let skip = excluding + [UnsafeRawBufferPointer(scratch)]
    func skipped(_ p: UInt) -> Bool {
        skip.contains { r in
            guard let b = r.baseAddress else { return false }
            let lo = UInt(bitPattern: b)
            return p >= lo && p < lo + UInt(r.count)
        }
    }
    while true {
        var size: mach_vm_size_t = 0
        var depth: natural_t = 1024
        var info = vm_region_submap_info_data_64_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                mach_vm_region_recurse(task, &address, &size, &depth, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { break }
        defer { address += size }
        let prot = info.protection
        guard prot & VM_PROT_READ != 0, prot & VM_PROT_WRITE != 0, info.is_submap == 0 else { continue }
        var offset: mach_vm_size_t = 0
        while offset < size {
            let want = min(mach_vm_size_t(chunk + needle.count), size - offset)
            var got: mach_vm_size_t = 0
            let rr = mach_vm_read_overwrite(
                task, address + offset, want, mach_vm_address_t(UInt(bitPattern: scratch.baseAddress!)), &got)
            if rr == KERN_SUCCESS, got >= needle.count {
                let hay = UnsafeRawBufferPointer(rebasing: scratch[0..<Int(got)])
                var i = 0
                while i + needle.count <= hay.count {
                    guard let hit = memmem(hay.baseAddress! + i, hay.count - i, needle.baseAddress!, needle.count) else { break }
                    let at = Int(bitPattern: hit) - Int(bitPattern: hay.baseAddress!)
                    let real = UInt(address + offset) + UInt(at)
                    if !skipped(real) { found += 1 }
                    i = at + 1
                }
            }
            offset += mach_vm_size_t(chunk)
        }
    }
    return found
}


/// Whether this process runs under ThreadSanitizer or AddressSanitizer. Their shadow memory makes
/// a search of every writable region take far longer than a test may, so the search is skipped.
public let underASanitizer: Bool = {
    let me = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
    return dlsym(me, "__tsan_init") != nil || dlsym(me, "__asan_init") != nil
}()
