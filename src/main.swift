import AppKit
import CoreAudio
import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Constants (Realtek ALC235 / 0x10ec0235 on Intel NUC8i5BEK)

private let targetVendorID: UInt64 = 0x10ec0235
private let targetCoef45: UInt64 = 0xd489   // CTIA 4-pole headset ground switch (also works for 3-pole TRS)
private let targetCoef1B: UInt64 = 0x0c2b   // CTIA mic/ground switch
private let targetCoef5703: UInt64 = 0x8ea6 // ALC255/235 extended amp/ground register
private let targetPin19Ctrl: UInt64 = 0x24  // External mic IN_EN + VREF_80
private let targetPin21EAPD: UInt64 = 0x02  // Headphone EAPD enable

private let workerQueue = DispatchQueue(label: "com.local.nuc8-alc235-fix.worker")

private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    return f
}()

private func log(_ msg: String) {
    let line = "[\(isoFormatter.string(from: Date()))] \(msg)\n"
    fputs(line, stdout)
    fflush(stdout)
}

// MARK: - Direct IOKit ALCUserClientProvider HDA Verb Interface

private func sendVerb(_ connect: io_connect_t, nid: UInt64, verb: UInt64, param: UInt64) -> UInt64? {
    // Match AppleALC alc-verb/main.c: convert Unix-style 4-bit verbs (0x400, 0x500, 0xc00, 0xf00)
    // to Intel-style 4-bit verbs (0x4, 0x5, 0xc, 0xf) so IOHDACodecDevice::executeVerb does not
    // truncate 16-bit payloads (such as 0xd489) to 8 bits.
    let encodedVerb: UInt64 = (verb & 0xff) != 0 ? verb : (verb >> 8)
    var input: [UInt64] = [nid, encodedVerb, param]
    var output: UInt64 = 0
    var outputCount: UInt32 = 1
    let kr = IOConnectCallScalarMethod(connect, 0, &input, 3, &output, &outputCount)
    guard kr == KERN_SUCCESS else { return nil }
    return output
}

private func readCoef(_ connect: io_connect_t, nid: UInt64, index: UInt64) -> UInt64? {
    guard sendVerb(connect, nid: nid, verb: 0x500, param: index) != nil else { return nil }
    return sendVerb(connect, nid: nid, verb: 0xc00, param: 0x00)
}

private func writeCoef(_ connect: io_connect_t, nid: UInt64, index: UInt64, value: UInt64) -> Bool {
    guard sendVerb(connect, nid: nid, verb: 0x500, param: index) != nil else { return false }
    return sendVerb(connect, nid: nid, verb: 0x400, param: value) != nil
}

/// Finds the exact ALCUserClientProvider matching Realtek ALC235 (0x10ec0235)
/// so we never accidentally write to Intel DisplayPort/HDMI audio (0x8086280b).
private func withALC235Connection<T>(_ body: (io_connect_t) -> T) -> T? {
    var iterator: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("ALCUserClientProvider"), &iterator)
    guard kr == KERN_SUCCESS else {
        log("ERROR: IOServiceGetMatchingServices(ALCUserClientProvider) failed: \(kr)")
        return nil
    }
    defer { IOObjectRelease(iterator) }

    while true {
        let service = IOIteratorNext(iterator)
        if service == 0 { break }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connect) == KERN_SUCCESS, connect != 0 else {
            continue
        }

        if let vendor = sendVerb(connect, nid: 0x00, verb: 0xf00, param: 0x00), vendor == targetVendorID {
            defer { IOServiceClose(connect) }
            return body(connect)
        }
        IOServiceClose(connect)
    }

    log("WARN: ALC235 (0x10ec0235) ALCUserClientProvider not found. Is alcverbs=1 enabled?")
    return nil
}

private func hex4(_ v: UInt64?) -> String {
    guard let v = v else { return "nil" }
    return String(format: "0x%04llx", v)
}

private func printStatus() {
    _ = withALC235Connection { conn in
        let c45 = readCoef(conn, nid: 0x20, index: 0x45)
        let c46 = readCoef(conn, nid: 0x20, index: 0x46)
        let c1b = readCoef(conn, nid: 0x20, index: 0x1b)
        let c57 = readCoef(conn, nid: 0x57, index: 0x03)
        let p19 = sendVerb(conn, nid: 0x19, verb: 0xf07, param: 0x00)
        let p21 = sendVerb(conn, nid: 0x21, verb: 0xf07, param: 0x00)
        let e21 = sendVerb(conn, nid: 0x21, verb: 0xf0c, param: 0x00)
        let sense21 = sendVerb(conn, nid: 0x21, verb: 0xf09, param: 0x00)
        log("STATUS 0x20[0x45]=\(hex4(c45)) 0x20[0x46]=\(hex4(c46)) 0x20[0x1b]=\(hex4(c1b)) 0x57[0x03]=\(hex4(c57)) 0x19_ctrl=\(hex4(p19)) 0x21_ctrl=\(hex4(p21)) 0x21_eapd=\(hex4(e21)) 0x21_sense=\(String(format: "0x%08llx", sense21 ?? 0))")
    }
}

private func applyCTIAFix(_ conn: io_connect_t) {
    // Re-latch combo-jack CTIA mode (0x1b reset bit + 0x45 CTIA + 0x1b + 0x57:03 + 0x19 VREF80 + 0x21 EAPD).
    // Keeping 0x19 PinCtrl at 0x24 (IN_EN | VREF_80) is required on ALC235 so COEF 0x20[0x46] retains CTIA active (0x0070).
    _ = writeCoef(conn, nid: 0x20, index: 0x1b, value: 0x880b)
    _ = writeCoef(conn, nid: 0x20, index: 0x45, value: targetCoef45)
    _ = writeCoef(conn, nid: 0x20, index: 0x1b, value: targetCoef1B)
    _ = writeCoef(conn, nid: 0x57, index: 0x03, value: targetCoef5703)
    _ = sendVerb(conn, nid: 0x19, verb: 0x707, param: targetPin19Ctrl)
    _ = sendVerb(conn, nid: 0x21, verb: 0x70c, param: targetPin21EAPD)
}

private func ensureCTIAMode(reason: String, verbose: Bool = false) {
    workerQueue.async {
        _ = withALC235Connection { conn in
            let c45 = readCoef(conn, nid: 0x20, index: 0x45)
            let c46 = readCoef(conn, nid: 0x20, index: 0x46)
            let c1b = readCoef(conn, nid: 0x20, index: 0x1b)
            let c57 = readCoef(conn, nid: 0x57, index: 0x03)
            let p19 = sendVerb(conn, nid: 0x19, verb: 0xf07, param: 0x00)
            let e21 = sendVerb(conn, nid: 0x21, verb: 0xf0c, param: 0x00)

            let needsFix = (c45 != targetCoef45) || (c1b != targetCoef1B) || (c57 != targetCoef5703) || (p19 != targetPin19Ctrl) || (e21 != targetPin21EAPD)
            if !needsFix {
                if verbose {
                    log("[\(reason)] OK (already 0x45=\(hex4(c45)), 0x46=\(hex4(c46)), 0x1b=\(hex4(c1b)), 0x57:03=\(hex4(c57)), 0x19=\(hex4(p19)), 0x21_eapd=\(hex4(e21)))")
                }
                return
            }

            applyCTIAFix(conn)

            let new45 = readCoef(conn, nid: 0x20, index: 0x45)
            let new46 = readCoef(conn, nid: 0x20, index: 0x46)
            let new1b = readCoef(conn, nid: 0x20, index: 0x1b)
            let new57 = readCoef(conn, nid: 0x57, index: 0x03)
            let new19 = sendVerb(conn, nid: 0x19, verb: 0xf07, param: 0x00)
            log("[\(reason)] FIXED ALC235: 0x45 \(hex4(c45))->\(hex4(new45)), 0x46 \(hex4(c46))->\(hex4(new46)), 0x1b \(hex4(c1b))->\(hex4(new1b)), 0x57:03 \(hex4(c57))->\(hex4(new57)), 0x19 \(hex4(p19))->\(hex4(new19))")
        }
    }
}

private func scheduleChecks(reason: String, delays: [TimeInterval]) {
    for d in delays {
        workerQueue.asyncAfter(deadline: .now() + d) {
            ensureCTIAMode(reason: "\(reason)+\(d)s")
        }
    }
}

// MARK: - CoreAudio Built-in Headphone Monitor

private final class AudioMonitor {
    private var attachedDeviceID: AudioDeviceID = 0
    private var dataSourceBlock: AudioObjectPropertyListenerBlock?
    private var runningBlock: AudioObjectPropertyListenerBlock?
    private var devicesBlock: AudioObjectPropertyListenerBlock?

    func start() {
        attachBuiltInHeadphone()

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.attachBuiltInHeadphone()
            scheduleChecks(reason: "audio-devices-changed", delays: [0.3, 1.2])
        }
        devicesBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, workerQueue, block)
    }

    private func findBuiltInHeadphoneDevice() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return nil
        }

        for id in ids {
            var uidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uid: CFString?
            var uidSize = UInt32(MemoryLayout<CFString?>.size)
            let status = withUnsafeMutablePointer(to: &uid) { ptr in
                AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, ptr)
            }
            if status == noErr, let uidStr = uid as String?, uidStr.hasPrefix("AppleHDAEngineOutput:") {
                return id
            }
        }
        return nil
    }

    private func attachBuiltInHeadphone() {
        guard let devID = findBuiltInHeadphoneDevice() else { return }
        if devID == attachedDeviceID { return }

        detachCurrent()
        attachedDeviceID = devID
        log("Attached CoreAudio listener to built-in AppleHDAEngineOutput (deviceID=\(devID))")

        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let dsBlock: AudioObjectPropertyListenerBlock = { _, _ in
            scheduleChecks(reason: "jack-datasource", delays: [0.2, 1.0])
        }
        dataSourceBlock = dsBlock
        AudioObjectAddPropertyListenerBlock(devID, &dsAddr, workerQueue, dsBlock)

        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let runBlock: AudioObjectPropertyListenerBlock = { _, _ in
            var isRunning: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &isRunning) == noErr, isRunning != 0 {
                scheduleChecks(reason: "audio-running", delays: [0.05, 0.5])
            }
        }
        runningBlock = runBlock
        AudioObjectAddPropertyListenerBlock(devID, &runAddr, workerQueue, runBlock)
    }

    private func detachCurrent() {
        guard attachedDeviceID != 0 else { return }
        if let dsBlock = dataSourceBlock {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(attachedDeviceID, &dsAddr, workerQueue, dsBlock)
        }
        if let runBlock = runningBlock {
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(attachedDeviceID, &runAddr, workerQueue, runBlock)
        }
        attachedDeviceID = 0
    }
}

// MARK: - Power & Display Wake Monitor (IOKit + NSWorkspace)

private var rootPowerPort: io_connect_t = 0

private let powerCallback: IOServiceInterestCallback = { _, _, messageType, messageArgument in
    switch messageType {
    case 0xe0000280: // kIOMessageCanSystemSleep
        IOAllowPowerChange(rootPowerPort, Int(bitPattern: messageArgument))
    case 0xe0000270: // kIOMessageSystemWillSleep
        IOAllowPowerChange(rootPowerPort, Int(bitPattern: messageArgument))
    case 0xe0000300: // kIOMessageSystemHasPoweredOn
        scheduleChecks(reason: "iokit-wake", delays: [0.5, 2.0, 5.0])
    default:
        break
    }
}

private final class WakeObserver: NSObject {
    @objc func onSystemWake(_ note: Notification) {
        scheduleChecks(reason: "workspace-wake", delays: [0.5, 2.0, 5.0])
    }

    @objc func onScreensWake(_ note: Notification) {
        scheduleChecks(reason: "screen-wake", delays: [0.5, 2.0, 5.0])
    }

    @objc func onSessionActive(_ note: Notification) {
        scheduleChecks(reason: "session-active", delays: [0.5, 2.0])
    }

    @objc func onScreenUnlocked(_ note: Notification) {
        scheduleChecks(reason: "screen-unlocked", delays: [0.5, 2.0])
    }
}

// MARK: - Entry Point

let args = CommandLine.arguments
if args.contains("--status") {
    printStatus()
    exit(0)
}
if args.contains("--once") {
    let sem = DispatchSemaphore(value: 0)
    workerQueue.async {
        _ = withALC235Connection { conn in
            let c45 = readCoef(conn, nid: 0x20, index: 0x45)
            let c1b = readCoef(conn, nid: 0x20, index: 0x1b)
            let c57 = readCoef(conn, nid: 0x57, index: 0x03)
            let p19 = sendVerb(conn, nid: 0x19, verb: 0xf07, param: 0x00)
            let e21 = sendVerb(conn, nid: 0x21, verb: 0xf0c, param: 0x00)
            if c45 != targetCoef45 || c1b != targetCoef1B || c57 != targetCoef5703 || p19 != targetPin19Ctrl || e21 != targetPin21EAPD {
                applyCTIAFix(conn)
                log("[once] FIXED ALC235")
            } else {
                log("[once] Already OK")
            }
        }
        sem.signal()
    }
    sem.wait()
    printStatus()
    exit(0)
}

log("nuc8-alc235-fix daemon started (pid=\(getpid()))")

// 1. Initial check at startup
ensureCTIAMode(reason: "startup", verbose: true)
scheduleChecks(reason: "startup-late", delays: [2.0])

// 2. CoreAudio listener (built-in headphone jack plug/unplug + idle audio wake)
private let audioMonitor = AudioMonitor()
audioMonitor.start()

// 3. NSWorkspace + DistributedNotificationCenter (system wake, display wake, unlock)
private let wakeObserver = WakeObserver()
let wsNC = NSWorkspace.shared.notificationCenter
wsNC.addObserver(wakeObserver, selector: #selector(WakeObserver.onSystemWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
wsNC.addObserver(wakeObserver, selector: #selector(WakeObserver.onScreensWake(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
wsNC.addObserver(wakeObserver, selector: #selector(WakeObserver.onSessionActive(_:)), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

DistributedNotificationCenter.default().addObserver(
    wakeObserver,
    selector: #selector(WakeObserver.onScreenUnlocked(_:)),
    name: Notification.Name("com.apple.screenIsUnlocked"),
    object: nil
)

// 4. IOKit root power domain wake notification (belt-and-suspenders)
var notifyPortRef: IONotificationPortRef?
var notifierObject: io_object_t = 0
rootPowerPort = IORegisterForSystemPower(nil, &notifyPortRef, powerCallback, &notifierObject)
if rootPowerPort != 0, let portRef = notifyPortRef {
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(portRef).takeUnretainedValue(), .commonModes)
}

RunLoop.main.run()
