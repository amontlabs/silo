// avf-runner: boots the same Ubuntu disk under Apple's Virtualization framework, for the
// head-to-head against libkrun. VZLinuxBootLoader with the same kernel, initrd and command line,
// a virtio-blk root disk (synchronization full), virtio-rng, a virtio console to a file, vsock,
// and VZVirtioTraditionalMemoryBalloonDeviceConfiguration. No network device.
//
//   avf-runner --kernel Image --initrd initrd --disk disk.raw --ssh-sock ssh.sock --ctl-sock ctl.sock
//              [--console console.log] [--cpus 8] [--mem 8192]
//
// ssh.sock: each connection is bridged to the guest's vsock port 22.
// ctl.sock: one line per connection: "balloon MIB" sets the balloon's target (the memory the
// guest keeps), "stop" asks the guest to stop (requestStop), "ping".
import Foundation
import Virtualization

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(2) }

var opts: [String: String] = ["--cpus": "8", "--mem": "8192"]
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() { guard let v = it.next() else { fail("\(a) needs a value") }; opts[a] = v }
func need(_ k: String) -> String { if let v = opts[k] { return v }; fail("\(k) is required") }

let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: need("--kernel")))
boot.initialRamdiskURL = URL(fileURLWithPath: need("--initrd"))
boot.commandLine = opts["--cmdline"] ?? "root=LABEL=cloudimg-rootfs ro console=hvc0"

let config = VZVirtualMachineConfiguration()
config.bootLoader = boot
config.cpuCount = Int(need("--cpus"))!
config.memorySize = UInt64(need("--mem"))! << 20
let disk = try! VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: need("--disk")), readOnly: false,
                                                   cachingMode: .automatic, synchronizationMode: .full)
config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
let consolePath = opts["--console"] ?? "/dev/null"
FileManager.default.createFile(atPath: consolePath, contents: nil)
let console = VZVirtioConsoleDeviceSerialPortConfiguration()
console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil,
                                                      fileHandleForWriting: FileHandle(forWritingAtPath: consolePath)!)
config.serialPorts = [console]
do { try config.validate() } catch { fail("config: \(error)") }

let vm = VZVirtualMachine(configuration: config, queue: .main)

func listenUnix(_ path: String) -> Int32 {
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in _ = path.utf8CString.withUnsafeBytes { memcpy(p.baseAddress!, $0.baseAddress!, min($0.count, p.count - 1)) } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    if ok != 0 || listen(fd, 16) != 0 { fail("cannot listen on \(path)") }
    return fd
}

/// Copies bytes from one descriptor to the other until either side closes.
func pump(_ from: Int32, _ to: Int32, done: @escaping () -> Void) {
    Thread.detachNewThread {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(from, &buf, buf.count)
            if n <= 0 { break }
            var off = 0
            while off < n { let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }; if w <= 0 { break }; off += w }
            if off < n { break }
        }
        shutdown(to, SHUT_WR)
        done()
    }
}

func serveSSH(_ lfd: Int32) {
    Thread.detachNewThread {
        while true {
            let c = accept(lfd, nil, nil)
            if c < 0 { continue }
            DispatchQueue.main.async {
                guard let dev = vm.socketDevices.first as? VZVirtioSocketDevice else { close(c); return }
                dev.connect(toPort: 22) { result in
                    switch result {
                    case .failure: close(c)
                    case .success(let conn):
                        let g = conn.fileDescriptor
                        var left = 2
                        let lock = NSLock()
                        let finish = { lock.lock(); left -= 1; let last = left == 0; lock.unlock(); if last { close(c); withExtendedLifetime(conn) { conn.close() } } }
                        pump(c, g, done: finish)
                        pump(g, c, done: finish)
                    }
                }
            }
        }
    }
}

func serveControl(_ lfd: Int32) {
    Thread.detachNewThread {
        while true {
            let c = accept(lfd, nil, nil)
            if c < 0 { continue }
            var buf = [UInt8](repeating: 0, count: 256)
            let n = read(c, &buf, buf.count)
            let line = String(decoding: buf[0..<max(n, 0)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = line.split(separator: " ")
            let sem = DispatchSemaphore(value: 0)
            var answer = "ok"
            DispatchQueue.main.async {
                switch parts.first {
                case "balloon":
                    if parts.count == 2, let mib = UInt64(parts[1]), let b = vm.memoryBalloonDevices.first as? VZVirtioTraditionalMemoryBalloonDevice {
                        b.targetVirtualMachineMemorySize = mib << 20
                    } else { answer = "bad" }
                case "stop":
                    do { try vm.requestStop() } catch { answer = "error \(error)" }
                case "ping": break
                default: answer = "unknown"
                }
                sem.signal()
            }
            sem.wait()
            _ = (answer + "\n").withCString { write(c, $0, strlen($0)) }
            close(c)
        }
    }
}

class Delegate: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) { FileHandle.standardError.write("avf-runner: guest stopped\n".data(using: .utf8)!); exit(0) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { fail("avf-runner: stopped with error \(error)") }
}
let delegate = Delegate()
vm.delegate = delegate
serveSSH(listenUnix(need("--ssh-sock")))
serveControl(listenUnix(need("--ctl-sock")))
vm.start { r in
    if case .failure(let e) = r { fail("start: \(e)") }
    FileHandle.standardError.write("avf-runner: started\n".data(using: .utf8)!)
}
dispatchMain()
