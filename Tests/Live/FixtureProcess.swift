#if SWITCH_LIVE_TESTS
import Darwin
import Foundation

/// Compare Chrome's actual launch argument with a directory already opened by
/// the trial. Process arguments and environment bytes are never logged or saved.
enum FixtureProcess {
    static func usesProfile(pid: pid_t, directory: Int32) -> Bool {
        var expected = stat()
        guard fstat(directory, &expected) == 0, expected.st_uid == getuid(),
              expected.st_mode & 0o777 == 0o700 else { return false }
        var maximum: Int32 = 0
        var size = MemoryLayout.size(ofValue: maximum)
        guard sysctlbyname("kern.argmax", &maximum, &size, nil, 0) == 0,
              (4096...4_194_304).contains(maximum) else { return false }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(maximum), alignment: MemoryLayout<Int32>.alignment)
        defer {
            memset_s(memory, Int(maximum), 0, Int(maximum))
            memory.deallocate()
        }
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = Int(maximum)
        guard sysctl(&mib, 3, memory, &length, nil, 0) == 0,
              length > MemoryLayout<Int32>.size, length <= Int(maximum) else { return false }
        let argc = memory.load(as: Int32.self)
        guard (2...4096).contains(argc) else { return false }
        let bytes = UnsafeRawBufferPointer(start: memory, count: length)
        var position = MemoryLayout<Int32>.size
        guard let executableEnd = bytes[position...].firstIndex(of: 0) else { return false }
        position = executableEnd
        while position < length, bytes[position] == 0 { position += 1 }
        let flag = Array("--user-data-dir=".utf8)
        var matches = 0
        for index in 0..<argc {
            guard position < length, let end = bytes[position...].firstIndex(of: 0) else { return false }
            let argument = bytes[position..<end]
            if argument.starts(with: flag) {
                // The fixture puts its explicit profile first. Never fall back
                // to the default profile, or accept a later override.
                guard index == 1, matches == 0, let path = String(bytes: argument.dropFirst(flag.count), encoding: .utf8),
                      path.hasPrefix("/") else { return false }
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { return false }
                var actual = stat()
                let same = fstat(fd, &actual) == 0 && expected.st_dev == actual.st_dev && expected.st_ino == actual.st_ino
                close(fd)
                guard same else { return false }
                matches += 1
            } else if argument.starts(with: "-user-data-dir".utf8) || argument.starts(with: "--user-data-dir".utf8) {
                return false
            }
            position = end + 1
        }
        return matches == 1
    }
}
#endif
