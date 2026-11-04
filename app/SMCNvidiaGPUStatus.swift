// SMCNvidiaGPUStatus — menu bar readout for SMCNvidiaGPU.kext + smcnvgpud.
//
// Everything comes from the sysctls the kext publishes (kern.nvgpu*): power, fan, temperature, clocks,
// utilisation, VRAM, P-State, PCIe link, throttle reasons, ECC/BAR1 when the firmware fills them, and the
// VBIOS version when kern.nvgpuvbios_override is set.
//
// Build:   app/build.sh      → app/build/SMCNvidiaGPUStatus.app
// Install: sudo app/install.sh (copies to /Applications and starts it at login)

import Cocoa
import Metal

// ---------------------------------------------------------------- Metal

/// What the GPU's Metal feature set is called, the way System Information words it.
///
/// There is no "Metal version" API: Metal 4 and Metal 3 are GPU families (MTLGPUFamily raw values 5002 and
/// 5001). Probing them by raw value keeps this buildable against the macOS 12 deployment target, where the
/// Swift enum cases themselves are unavailable.
enum MetalInfo {
    static let version: String? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        func supports(_ rawValue: Int) -> Bool {
            guard let family = MTLGPUFamily(rawValue: rawValue) else { return false }
            return device.supportsFamily(family)
        }
        if supports(5002) { return "Metal 4" }
        if supports(5001) { return "Metal 3" }
        if device.supportsFamily(.mac2) { return "Metal 2" }
        return nil
    }()

    /// The bare number ("4"), for the copy-all dump.
    static var number: String? {
        version.map { $0.replacingOccurrences(of: "Metal ", with: "") }
    }
}

// ---------------------------------------------------------------- CUDA

/// The CUDA line System Information prints under "Metal Support", verbatim.
///
/// The wording is Apple's, and it changes between releases ("12.9（兼容接口）" today), so this does not build
/// the string itself: it runs `system_profiler SPDisplaysDataType`, finds the CUDA row and keeps whatever sits
/// to the right of the colon. No CUDA row means no CUDA driver, and the menu row disappears with it.
enum CUDAInfo {
    private static let queue = DispatchQueue(label: "org.nullmoth.SMCNvidiaGPUStatus.cuda")
    private static let lock = NSLock()
    private static var cached: String?
    private static var loadedAt = Date.distantPast
    private static var loading = false

    /// Called on the main queue whenever a probe finishes, so the menu and title can pick the value up.
    static var didChange: (() -> Void)?

    /// The cached value. Anything older than five minutes starts a background refresh and is returned as is.
    static func current() -> String? {
        lock.lock()
        let value = cached
        let stale = Date().timeIntervalSince(loadedAt) > 300
        lock.unlock()
        if stale { refresh() }
        return value
    }

    static func refresh() {
        lock.lock()
        if loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        queue.async {
            let value = systemValue() ?? libraryValue()
            lock.lock()
            cached = value
            loadedAt = Date()
            loading = false
            lock.unlock()
            DispatchQueue.main.async { didChange?() }
        }
    }

    /// What System Information says, character for character.
    private static func systemValue() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPDisplaysDataType"]
        task.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.lowercased().contains("cuda") {
            for separator in [":", "："] {
                guard let range = line.range(of: separator) else { continue }
                let value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    // MARK: device attributes

    struct Device {
        let index: Int
        let name: String
        let major: Int
        let minor: Int
        let sm: Int
        let totalMiB: Int
        let maxThreadsPerBlock: Int
        let warpSize: Int
        let sharedMemPerBlock: Int
        let ecc: Bool

        /// Blackwell parts carry 128 CUDA cores per SM; derived so it follows whatever the driver reports.
        var cores: Int { sm * 128 }
    }

    /// Every device the CUDA driver reports, in enumeration order. The menu grows a per-device block
    /// when this holds more than one entry, so a second card needs no new code, only testing.
    static let devices: [Device] = loadDevices()

    /// The card the rest of the menu describes today (single-GPU UI).
    static var device: Device? { devices.first }

    private static func loadDevices() -> [Device] {
        let candidates = [
            NSHomeDirectory() + "/Library/Application Support/GeekAudio/NVK-CUDA-SDK/current/bin/libcuda.dylib",
            "/usr/local/cuda/lib/libcuda.dylib",
            "/usr/local/cuda/lib64/libcuda.dylib",
            "libcuda.dylib",
        ]
        typealias InitFn = @convention(c) (UInt32) -> Int32
        typealias GetCountFn = @convention(c) (UnsafeMutablePointer<Int32>) -> Int32
        typealias GetDeviceFn = @convention(c) (UnsafeMutablePointer<Int32>, Int32) -> Int32
        typealias GetAttrFn = @convention(c) (UnsafeMutablePointer<Int32>, Int32, Int32) -> Int32
        typealias GetNameFn = @convention(c) (UnsafeMutablePointer<CChar>, Int32, Int32) -> Int32

        for path in candidates {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
                  let initSym = dlsym(handle, "cuInit"),
                  let getDeviceSym = dlsym(handle, "cuDeviceGet"),
                  let getAttrSym = dlsym(handle, "cuDeviceGetAttribute"),
                  let getNameSym = dlsym(handle, "cuDeviceGetName") else { continue }

            _ = unsafeBitCast(initSym, to: InitFn.self)(0)
            var count: Int32 = 0
            if let countSym = dlsym(handle, "cuDeviceGetCount") {
                _ = unsafeBitCast(countSym, to: GetCountFn.self)(&count)
            }
            if count <= 0 { count = 1 }
            let getDevice = unsafeBitCast(getDeviceSym, to: GetDeviceFn.self)
            let getAttr = unsafeBitCast(getAttrSym, to: GetAttrFn.self)
            let getName = unsafeBitCast(getNameSym, to: GetNameFn.self)

            var found: [Device] = []
            for index in 0..<min(Int(count), 8) {
                var dev: Int32 = 0
                guard getDevice(&dev, Int32(index)) == 0 else { continue }
                func attr(_ which: Int32) -> Int {
                    var value: Int32 = 0
                    return getAttr(&value, which, dev) == 0 ? Int(value) : 0
                }
                let major = attr(75)   // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR
                let minor = attr(76)   // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR
                let sm = attr(16)      // CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT
                let threads = attr(1)  // CU_DEVICE_ATTRIBUTE_MAX_THREADS_PER_BLOCK
                let warp = attr(10)    // CU_DEVICE_ATTRIBUTE_WARP_SIZE
                let shared = attr(8)   // CU_DEVICE_ATTRIBUTE_SHARED_MEMORY_PER_BLOCK
                let ecc = attr(35)     // CU_DEVICE_ATTRIBUTE_ECC_ENABLED
                guard major > 0, sm > 0 else { continue }

                var totalBytes = 0
                if let totalSym = dlsym(handle, "cuDeviceTotalMem_v2") {
                    typealias TotalMemFn = @convention(c) (UnsafeMutablePointer<Int>, Int32) -> Int32
                    var bytes = 0
                    if unsafeBitCast(totalSym, to: TotalMemFn.self)(&bytes, dev) == 0 { totalBytes = bytes }
                }

                var nameBuffer = [CChar](repeating: 0, count: 256)
                var name = ""
                if getName(&nameBuffer, 256, dev) == 0 {
                    name = String(cString: nameBuffer)
                }
                found.append(Device(index: index, name: name,
                                    major: major, minor: minor, sm: sm,
                                    totalMiB: totalBytes / (1024 * 1024),
                                    maxThreadsPerBlock: threads,
                                    warpSize: warp,
                                    sharedMemPerBlock: shared,
                                    ecc: ecc != 0))
            }
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Used only when the profiler cannot answer: ask the CUDA driver for its version (12090 is 12.9).
    private static func libraryValue() -> String? {
        let candidates = [
            NSHomeDirectory() + "/Library/Application Support/GeekAudio/NVK-CUDA-SDK/current/bin/libcuda.dylib",
            "/usr/local/cuda/lib/libcuda.dylib",
            "/usr/local/cuda/lib64/libcuda.dylib",
            "libcuda.dylib",
        ]
        typealias VersionFn = @convention(c) (UnsafeMutablePointer<Int32>) -> Int32
        for path in candidates {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { continue }
            guard let symbol = dlsym(handle, "cuDriverGetVersion") else { continue }
            var raw: Int32 = 0
            if unsafeBitCast(symbol, to: VersionFn.self)(&raw) == 0, raw >= 1000 {
                return "\(raw / 1000).\((raw % 1000) / 10)"
            }
        }
        return nil
    }
}

// ---------------------------------------------------------------- sysctls

private func sysctlInt(_ name: String) -> Int? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
    if size == 4 {
        var v: Int32 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    if size == 8 {
        var v: Int64 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    return nil
}

private func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size + 1)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    let s = String(cString: buf)
    return s.isEmpty ? nil : s
}

private struct Snapshot {
    var loaded = false
    var temp = 0, vramTemp = 0, powerMW = 0, instMW = 0, tgpMW = 0, limitMW = 0
    var fanRPM = 0, fanCount = 0, fanMax = 3500
    var fans: [Int] = []
    var systemFans: [SMCFan] = []      // fallback for laptop GPUs that expose no fan of their own
    var gpcMHz = 0, dramMHz = 0, nvdMHz = 0
    var util = 0, fb = 0, enc = 0, dec = 0
    var jpg = 0, ofa = 0
    var limitReqMW = 0
    var procUtil = 0, procPid = 0           // busiest GPU client, from RUSD procUtil
    var procList: [(pid: Int, raw: Int)] = []    // top clients, busiest first (raw = pct*100)
    var vramUsedMB = 0, vramTotalMB = 0
    var pstate = 0
    var tgpPresent = false, tgpState = 0, tgpEnable = 0, tgpAC = -1
    var pcieGen = 0, pcieWidth = 0
    var throttle = -1
    var eccCorr = 0, eccUncorr = 0
    var bar1Total = 0, bar1Free = 0
    var vbios: String?
    var state = ""
    var live = 0, poll = 0, layout = 0
}

private func readSnapshot() -> Snapshot {
    var s = Snapshot()
    guard let temp = sysctlInt("kern.nvgputemp") else { return s }
    s.loaded = true
    s.temp = temp
    s.vramTemp = sysctlInt("kern.nvgpuvramtemp") ?? 0
    s.powerMW = sysctlInt("kern.nvgpupower") ?? 0
    s.instMW = sysctlInt("kern.nvgpuinstpower") ?? 0
    s.tgpMW = sysctlInt("kern.nvgputgp") ?? 0
    s.limitMW = sysctlInt("kern.nvgpupwrlimit") ?? 0
    s.limitReqMW = sysctlInt("kern.nvgpupwrlimit_req") ?? 0
    s.fanRPM = sysctlInt("kern.nvgpufan") ?? 0
    s.fanCount = sysctlInt("kern.nvgpufancount") ?? 0
    s.fanMax = sysctlInt("kern.nvgpufanmax") ?? 3500
    /* Every slot the card reports gets a row, including one that is momentarily stopped (0 RPM), so a
     * three-fan card always shows three fans instead of hiding the idle one. The high-water mark is
     * remembered across launches because the firmware only reports fans that are actually turning. */
    let fanCountKey = "fanSlotsSeen"
    let rememberedSlots = UserDefaults.standard.integer(forKey: fanCountKey)
    if s.fanCount > rememberedSlots {
        UserDefaults.standard.set(s.fanCount, forKey: fanCountKey)
    }
    let slots = max(s.fanCount, rememberedSlots, 1)
    for i in 0..<min(slots, 8) {
        if let v = sysctlInt("kern.nvgpufan\(i)") { s.fans.append(v) }
    }
    if s.fans.allSatisfy({ $0 == 0 }) {
        s.fanRPM = s.fans.max() ?? 0
    }
    if s.fans.isEmpty && s.fanRPM > 0 { s.fans = [s.fanRPM] }
    /* Only when the card reports no fan of its own (laptops usually hand the cooler to the EC): fall back to
     * the system fans. A desktop card whose fans are simply stopped keeps showing its own two fans as
     * "stopped" — other case fans must not appear there. */
    /* Fall back only for a card that has never reported a fan of its own. A desktop card whose fans are
     * stopped reports count 0 on that tick, which used to flip the whole fan section over to the case fans;
     * the remembered high-water mark rules that out once the card has spun its fans even once. */
    let forceSystemFans = ProcessInfo.processInfo.environment["SMCNVIDIA_FORCE_SYSTEM_FANS"] == "1"
    let cardHasOwnFans = rememberedSlots > 0 || s.fanCount > 0
    /* Three signals decide whether the system fans are relevant: the card model (desktop parts never fall
     * back), a battery (a real laptop), and whether this card ever reported a fan of its own. */
    let form = GPUForm.classify(model: GPUIdentity.current()?.name)
    let laptop = Machine.hasBattery
    let allowSystemFans = (form == .laptop) || (form == .unknown && laptop)
    if forceSystemFans || (s.fanCount == 0 && !cardHasOwnFans && allowSystemFans) {
        s.systemFans = SMCReader.shared.systemFans()
        if forceSystemFans { s.fans = [] }
    }
    if s.fans.isEmpty, let first = s.systemFans.first, s.fanRPM == 0 {
        s.fanRPM = first.rpm
    }
    s.gpcMHz = sysctlInt("kern.nvggpcclk") ?? 0
    s.dramMHz = sysctlInt("kern.nvgdramclk") ?? 0
    s.nvdMHz = sysctlInt("kern.nvgnvdclk") ?? 0
    s.util = (sysctlInt("kern.nvgutil") ?? 0) / 100
    s.procUtil = sysctlInt("kern.nvgpuprocutil") ?? 0
    s.procPid = sysctlInt("kern.nvgpuprocpid") ?? 0
    s.procList = []
    for i in 0..<5 {
        let pid = sysctlInt("kern.nvgpuprocpid\(i)") ?? 0
        let raw = sysctlInt("kern.nvgpuprocraw\(i)") ?? (sysctlInt("kern.nvgpuprocutil\(i)") ?? 0) * 100
        if pid > 0 && raw > 0 { s.procList.append((pid, raw)) }
    }
    s.fb = (sysctlInt("kern.nvgutilfb") ?? 0) / 100
    s.enc = (sysctlInt("kern.nvgutilenc") ?? 0) / 100
    s.dec = (sysctlInt("kern.nvgutildec") ?? 0) / 100
    s.jpg = (sysctlInt("kern.nvgutiljpg") ?? 0) / 100
    s.ofa = (sysctlInt("kern.nvgutilofa") ?? 0) / 100
    s.vramUsedMB = sysctlInt("kern.nvgvramused") ?? 0
    s.vramTotalMB = sysctlInt("kern.nvgvramtotal") ?? 0
    s.pstate = sysctlInt("kern.nvgpstate") ?? 0
    if let st = sysctlInt("debug.nvrm_tgp_state") {
        s.tgpPresent = true
        s.tgpState = st
        s.tgpEnable = sysctlInt("debug.nvrm_tgp_enable") ?? 0
        s.tgpAC = sysctlInt("debug.nvrm_tgp_ac") ?? -1
    }
    s.pcieGen = sysctlInt("kern.nvgpupciegen") ?? 0
    s.pcieWidth = sysctlInt("kern.nvgpupciewidth") ?? 0
    s.throttle = sysctlInt("kern.nvgputhrottle") ?? -1
    s.eccCorr = sysctlInt("kern.nvgpuecccorr") ?? 0
    s.eccUncorr = sysctlInt("kern.nvgpueccuncorr") ?? 0
    s.bar1Total = sysctlInt("kern.nvgpubar1total") ?? 0
    s.bar1Free = sysctlInt("kern.nvgpubar1free") ?? 0
    s.vbios = sysctlString("kern.nvgpuvbios")
    s.state = sysctlString("kern.nvgpustate") ?? ""
    s.live = sysctlInt("kern.nvgpulive") ?? 0
    s.poll = sysctlInt("kern.nvgpupoll") ?? 0
    s.layout = sysctlInt("kern.nvgpulayout") ?? 0
    return s
}

private func watts(_ mw: Int) -> String { String(format: "%.1f W", Double(mw) / 1000.0) }

private func throttleNames() -> [String] { [L("空载", "閒置", "idle"), L("应用限频", "應用限頻", "app clock limit"), L("软件功耗墙", "軟體功耗牆", "SW power cap"), L("硬件降频", "硬體降頻", "HW slowdown"), L("同步加速", "同步加速", "sync boost"),
                             L("软件温度墙", "軟體溫度牆", "SW thermal"), L("硬件温度墙", "硬體溫度牆", "HW thermal"), L("电源刹车", "電源剎車", "power brake"), L("显示时钟", "顯示時鐘", "display clock"), L("板级限制", "板級限制", "board limit"), L("可靠性", "可靠性", "reliability")] }

/// Bit 10 (RELIABILITY) is set permanently by this firmware — idle and under load alike — and the GPU_IDLE
/// bit never appears, so it is a static guard flag rather than a live reason. Only the power/thermal/brake
/// bits mean the card is actually being limited right now.
private let throttleRealBits = (1 << 2) | (1 << 3) | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 9)

private func throttleText(_ mask: Int) -> String {
    if mask < 0 { return "—" }
    if mask == 0 { return L("无（满频）", "無（滿頻）", "none (full clocks)") }
    var parts: [String] = []
    let names = throttleNames()
    for i in 0..<names.count where mask & (1 << i) != 0 { parts.append(names[i]) }
    if mask & throttleRealBits == 0 {
        return L("无（", "無（", "none (") + parts.joined(separator: "·") + L("常态标记）", "常態標記）", " flag)")
    }
    return parts.joined(separator: " · ")
}

private func isThrottling(_ mask: Int) -> Bool {
    mask >= 0 && (mask & throttleRealBits) != 0
}

/// Green below 60 C, amber up to 75 C, red above — the same thresholds NVIDIA tools use for "hot".
/// Follows System Settings → General → Language & Region → Temperature.
/// `.GlobalPreferences` carries the explicit choice; without one the locale decides.
enum TempUnit {
    static var isFahrenheit: Bool {
        if let explicit = UserDefaults(suiteName: ".GlobalPreferences")?.string(forKey: "AppleTemperatureUnit") {
            return explicit.lowercased() == "fahrenheit"
        }
        if #available(macOS 13.0, *), Locale.current.measurementSystem == .us { return true }
        let fahrenheitRegions: Set<String> = ["US", "LR", "MM", "BS", "BZ", "KY", "PW"]
        if #available(macOS 13.0, *), let region = Locale.current.region?.identifier {
            return fahrenheitRegions.contains(region)
        }
        return fahrenheitRegions.contains((Locale.current.identifier as NSString).pathExtension.uppercased())
    }

    /// Converts a Celsius reading to whatever the system prefers.
    static func value(_ celsius: Int) -> Int {
        isFahrenheit ? Int((Double(celsius) * 9 / 5 + 32).rounded()) : celsius
    }

    /// Just the degree mark for the menu bar, a full unit for the menu.
    static var mark: String { isFahrenheit ? "°F" : "°C" }
    static var shortMark: String { "°" }
}

private func tempColor(_ t: Int) -> NSColor {
    if t >= 75 { return .systemRed }
    if t >= 60 { return .systemOrange }
    return .systemGreen
}

/* GDDR7 idles around 60 C and sits near 80 C under a bandwidth load, so the core thresholds would paint it
 * orange all day. Same three states as the core, shifted up: green while normal, orange once it is running
 * hotter than a memory load should take it, red in throttling territory. */
private func vramTempColor(_ t: Int) -> NSColor {
    if t >= 92 { return .systemRed }
    if t >= 80 { return .systemOrange }
    return .systemGreen
}

private func loadColor(_ fraction: Double) -> NSColor {
    if fraction >= 0.85 { return .systemRed }
    if fraction >= 0.6 { return .systemOrange }
    return .systemBlue
}

// ---------------------------------------------------------------- views

private final class BarView: NSView {
    var fraction: Double = 0
    var color: NSColor = .systemBlue

    override func draw(_ dirtyRect: NSRect) {
        let h: CGFloat = 6
        let y = (bounds.height - h) / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: bounds.width, height: h),
                     xRadius: h / 2, yRadius: h / 2).fill()
        let w = max(h, bounds.width * CGFloat(min(1, max(0, fraction))))
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: w, height: h),
                     xRadius: h / 2, yRadius: h / 2).fill()
    }
}

/// Shared rotor state for one fan. The angular speed *eases* towards the target instead of snapping, so
/// spin-up and spin-down look silky, and the phase survives menu rebuilds.
private final class FanRotor {
    var angle: CGFloat = 0
    var revPerSec: Double = 0
    var targetRevPerSec: Double = 0

    /// Exponential ease with a ~0.35 s time constant: quick enough to feel responsive, smooth enough that
    /// a fan stepping from 1100 to 2200 RPM accelerates visibly instead of jumping.
    func step(dt: Double) {
        let k = 1.0 - exp(-dt / 0.35)
        revPerSec += (targetRevPerSec - revPerSec) * k
        if abs(targetRevPerSec - revPerSec) < 0.002 { revPerSec = targetRevPerSec }
        angle += CGFloat(revPerSec * dt * 2.0 * Double.pi)
        let turn = CGFloat(2.0 * Double.pi)
        if angle > turn { angle -= turn }
    }
}

/// Global animation preference: literal rotor speed, or the smooth proportional one.
private enum FanSettings {
    static var useTrueSpeed = false
}


/// Draw one seven-blade rotor into `box`. Used by the menu rows and by the menu bar item, so both spin the
/// same shape at the same speed. Colour comes from the caller (template images are tinted by AppKit).
func drawFanGlyph(in box: NSRect, angle: CGFloat, blades: Int = 7) {
    let c = NSPoint(x: box.midX, y: box.midY)
    let R = min(box.width, box.height) / 2 - 0.5
    guard R > 1 else { return }
    let hub = R * 0.33
    let base = angle
    let pitch = CGFloat.pi * 2.0 / CGFloat(blades)

    func polar(_ c: NSPoint, _ r: CGFloat, _ a: CGFloat) -> NSPoint {
        NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
    }

    let rIn = hub, rOut = R * 0.965
    let width = pitch * 0.52
    let sweep = pitch * 0.30
    let sCurve = pitch * 0.16
    func edge(_ s: CGFloat) -> CGFloat {
        sweep * s - sCurve * CGFloat(sin(Double(s) * Double.pi * 1.1))
    }
    for i in 0..<blades {
        let a0 = base + CGFloat(i) * pitch
        let steps = 22
        let p = NSBezierPath()
        for k in 0...steps {
            let s = CGFloat(k) / CGFloat(steps)
            let r = rIn + (rOut - rIn) * s
            let pt = polar(c, r, a0 - width / 2 + edge(s))
            if k == 0 { p.move(to: pt) } else { p.line(to: pt) }
        }
        for k in 0...6 {
            let a = a0 - width / 2 + edge(1) + width * CGFloat(k) / 6
            p.line(to: polar(c, rOut, a))
        }
        for k in stride(from: steps, through: 0, by: -1) {
            let s = CGFloat(k) / CGFloat(steps)
            let r = rIn + (rOut - rIn) * s
            p.line(to: polar(c, r, a0 + width / 2 + edge(s)))
        }
        p.close()
        p.fill()
    }

    let ring = NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: R * 2, height: R * 2))
    ring.appendOval(in: NSRect(x: c.x - R * 0.93, y: c.y - R * 0.93, width: R * 1.86, height: R * 1.86))
    ring.windingRule = .evenOdd
    ring.fill()
    NSBezierPath(ovalIn: NSRect(x: c.x - hub, y: c.y - hub, width: hub * 2, height: hub * 2)).fill()
}

/// Fan icon: seven black blades traced from the 5080 FE rotor (narrow at the hub, flaring outwards, long
/// tip hugging the rim), a solid black hub, transparent gaps and no strokes or other colours.
private final class SmallFanView: NSView {
    var rotor: FanRotor?
    private let bladeCount = 7

    override var isFlipped: Bool { false }

    private func polar(_ c: NSPoint, _ r: CGFloat, _ a: CGFloat) -> NSPoint {
        NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
    }

    override func draw(_ dirtyRect: NSRect) {
        /* Follow the menu's own appearance, the same way the surrounding rows do: near-white on a dark menu,
         * near-black on a light one. Hard-coding black made the rotors vanish in dark mode. */
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        NSColor(white: dark ? 0.92 : 0.05, alpha: 1.0).setFill()
        drawFanGlyph(in: bounds, angle: rotor?.angle ?? 0, blades: bladeCount)
    }
}

/// Icon that can breathe / blink / show tiny animated bars, driven by the same 30 Hz menu timer.
private final class LiveIconView: NSView {
    enum Effect {
        case none
        case pulse(amp: Double, hz: Double)      // scale breathing (hot / high load)
        case blink(hz: Double)                   // alpha blink (actual throttling)
        case bars(value: Double, color: NSColor) // mini bar chart (utilisation)
    }

    var symbol = "circle"
    var tint: NSColor = .secondaryLabelColor
    var effect: Effect = .none
    private static let epoch = CACurrentMediaTime()
    private var t: Double { CACurrentMediaTime() - LiveIconView.epoch }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let time = t
        switch effect {
        case .bars(let value, let color):
            /* keep a visible floor so the bars breathe even at 10-20 % load */
            let base = CGFloat(min(1, max(0.22, value)))
            let shape: [CGFloat] = [0.55, 1.0, 0.75]
            for (i, h) in shape.enumerated() {
                let shimmer = 0.72 + 0.28 * sin(time * 5.0 + Double(i) * 1.9)
                let frac = max(0.12, min(1.0, base * h * shimmer))
                let bw: CGFloat = 3.5
                let x = bounds.minX + CGFloat(i) * (bw + 1.5)
                let bh = max(2, bounds.height * frac)
                ctx.setFillColor(color.cgColor)
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: bw, height: bh),
                             xRadius: 1.2, yRadius: 1.2).fill()
            }
        default:
            var alpha: CGFloat = 1
            var scale: CGFloat = 1
            if case .pulse(let amp, let hz) = effect {
                scale = 1 + CGFloat(amp) * CGFloat(sin(time * hz * 2 * Double.pi))
            }
            if case .blink(let hz) = effect {
                alpha = 0.30 + 0.70 * CGFloat(0.5 + 0.5 * sin(time * hz * 2 * Double.pi))
            }
            let cfg = NSImage.SymbolConfiguration(paletteColors: [tint.withAlphaComponent(alpha)])
            guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                  let img = base.withSymbolConfiguration(cfg) else { return }
            /* SF Symbols have their own aspect ratio (a thermometer is tall and narrow); fit inside the
             * square instead of stretching it. */
            let maxSide = min(bounds.width, bounds.height) * scale
            let ratio = img.size.height > 0 ? img.size.width / img.size.height : 1
            var w = maxSide, h = maxSide
            if ratio > 1 { h = maxSide / ratio } else if ratio > 0 { w = maxSide * ratio }
            img.draw(in: NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h))
        }
    }
}

// ---------------------------------------------------------------- localization

enum AppLanguage: String {
    case system, zh, zhHant, en

    /// Resolve "follow the system" into a concrete language code.
    static var effective: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: "language") ?? AppLanguage.system.rawValue
        switch AppLanguage(rawValue: raw) ?? .system {
        case .zh: return .zh
        case .zhHant: return .zhHant
        case .en: return .en
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            guard preferred.hasPrefix("zh") else { return .en }
            let traditional = preferred.contains("Hant") || preferred.contains("TW")
                || preferred.contains("HK") || preferred.contains("MO")
            return traditional ? .zhHant : .zh
        }
    }
}

/// Localised literal: simplified Chinese, traditional Chinese, English.
func L(_ zh: String, _ hant: String, _ en: String) -> String {
    switch AppLanguage.effective {
    case .zh: return zh
    case .zhHant: return hant
    case .en, .system: return en
    }
}

// ---------------------------------------------------------------- menu bar glyph

/// Fine-line chip glyph for the menu bar. A vector template image, so AppKit
/// re-renders it at the display's scale (crisp on Retina) and inks it with the
/// bar's own colour for light, dark and tinted menu bars alike.
// ---------------------------------------------------------------- app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var last = Snapshot()
    private var barRotors: [Int: FanRotor] = [:]   /* menu bar rotors, one per fan */
    private var barTextWidth: CGFloat = 0          /* frozen so numbers changing never resize the item */
    private var barTimer: Timer?

    private let menuWidth: CGFloat = 396
    /* The CUDA submenu is deliberately narrower than the main menu: it is a detail view, not a list. */
    private let cudaMenuWidth: CGFloat = 260
    private let rowHeight: CGFloat = 22

    private let showTempKey = "showTemp", showPowerKey = "showPower"
    private let showClocksKey = "showClocks"
    private let showVRAMKey = "showVRAM"
    private let showFanKey = "showFan", showUtilKey = "showUtil"
    private let trueFanSpeedKey = "fanTrueSpeed"

    private var dataMenu: NSMenu!
    private var optionsMenu: NSMenu!
    private var liveViews: [NSView] = []
    private var suppressLiveRegistration = false   /* building a throwaway menu for a value sync */
    private var rotors: [Int: FanRotor] = [:]
    private var lastTick: CFTimeInterval = 0
    private var animTimer: Timer?
    private var menuOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.repairIfNeeded()      /* keep the agent pointing at this copy after an update or a move */
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleClick(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        /* True rotor speed is the default now; the menu toggle can still switch to the damped one. */
        if UserDefaults.standard.object(forKey: trueFanSpeedKey) == nil {
            FanSettings.useTrueSpeed = true
        } else {
            FanSettings.useTrueSpeed = UserDefaults.standard.bool(forKey: trueFanSpeedKey)
        }
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        /* The CUDA row mirrors System Information; the probe is slow enough to run off the main thread. */
        CUDAInfo.didChange = { [weak self] in self?.refresh() }
        CUDAInfo.refresh()
        /* The device probe initialises CUDA (~100 ms on the first call); keep it off the main thread. */
        DispatchQueue.global(qos: .utility).async { _ = CUDAInfo.device }
        refresh()      /* updateTitle() draws icon, both text lines and the chart into one template image */
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer!, forMode: .common)
        /* Rotor animation rate; `defaults write … barFPS 0` disables it (used to measure the CPU cost). */
        let fps = (UserDefaults.standard.object(forKey: "barFPS") as? NSNumber)?.doubleValue ?? 30
        if fps > 0 {
            barTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / fps, repeats: true) { [weak self] _ in
                guard let self else { return }
                /* Nothing to animate unless the rotors are actually on screen. */
                guard self.on(self.showFanKey, default: self.defaultFor(self.showFanKey)), !self.last.fans.isEmpty else { return }
                for rotor in self.barRotors.values { rotor.step(dt: 1.0 / fps) }
                self.updateTitle()
            }
        }
        barTimer.map { RunLoop.main.add($0, forMode: .common) }
    }

    private func refresh() {
        last = readSnapshot()
        updateTitle()
        if menuOpen {
            syncOpenMenuValues()        /* keep the open menu's numbers live without rebuilding it */
            return
        }
        dataMenu = buildDataMenu()
        optionsMenu = buildOptionsMenu()
    }

    /// Rebuild the data menu off-screen and copy the fresh values into the menu that is currently open.
    /// The layout is identical (same rows, same order), so matching by position is enough.
    private func syncOpenMenuValues() {
        guard let open = dataMenu else { return }
        suppressLiveRegistration = true
        let fresh = buildDataMenu()
        suppressLiveRegistration = false
        guard fresh.items.count == open.items.count else { return }
        for (old, new) in zip(open.items, fresh.items) {
            guard let oldView = old.view, let newView = new.view,
                  oldView.subviews.count == newView.subviews.count else { continue }
            for (a, b) in zip(oldView.subviews, newView.subviews) {
                if let ta = a as? NSTextField, let tb = b as? NSTextField {
                    if ta.stringValue != tb.stringValue { ta.stringValue = tb.stringValue }
                    if ta.textColor != tb.textColor { ta.textColor = tb.textColor }
                } else if let ba = a as? BarView, let bb = b as? BarView {
                    ba.fraction = bb.fraction
                    ba.color = bb.color
                    ba.needsDisplay = true
                } else if let ia = a as? LiveIconView, let ib = b as? LiveIconView {
                    ia.effect = ib.effect
                    ia.tint = ib.tint
                    ia.needsDisplay = true
                }
            }
        }
    }

    // ---- menu delegate: animate the fans only while the menu is on screen

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        animTimer?.invalidate()
        lastTick = CACurrentMediaTime()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            let dt = min(0.1, now - self.lastTick)
            self.lastTick = now
            for rotor in self.rotors.values { rotor.step(dt: dt) }
            for v in self.liveViews { v.needsDisplay = true }
        }
        RunLoop.main.add(animTimer!, forMode: .common)
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        animTimer?.invalidate()
        animTimer = nil
    }

    /// Left click shows readings only; right click (or ctrl-click) shows the actions.
    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let right = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false)
        if right {
            optionsMenu = buildOptionsMenu()
            optionsMenu.delegate = self
            statusItem.menu = optionsMenu
        } else {
            dataMenu = buildDataMenu()
            dataMenu.delegate = self
            statusItem.menu = dataMenu
        }
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // ---- status bar text

    /// Single source of truth for the menu-bar display defaults. The menu checkmarks and the renderer both
    /// read this, so they can never disagree (the fan rotors are the one item that is off by default).
    private func defaultFor(_ key: String) -> Bool {
        switch key {
        case showFanKey: return false
        default: return true
        }
    }

    private func on(_ key: String, default def: Bool) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil { return def }
        return UserDefaults.standard.bool(forKey: key)
    }

    private func updateTitle() {
        guard let button = statusItem.button else { return }
        if !last.loaded {
            button.title = " " + L("未加载", "未載入", "not loaded")
            button.image = nil
            button.contentTintColor = nil
            return
        }

        /* Everything — icon, both text lines and the chart — is drawn into one template image so AppKit
         * tints it exactly like a system status item (the wallpaper decides the ink, not us). */
        let image = menuBarImage()
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly
        statusItem.length = image.size.width

        if last.temp >= 75 {
            button.contentTintColor = .systemRed
        } else if last.temp >= 60 {
            button.contentTintColor = .systemOrange
        } else {
            button.contentTintColor = nil
        }
    }

    /// N spinning rotors (one per detected fan) plus two compact text lines. Drawn into a template image so
    /// AppKit tints it like any system status item.
    private func menuBarImage() -> NSImage {
        let iconSide: CGFloat = 16      // same size as the rotor drawn in the menu rows
        let iconGap: CGFloat = 2
        let line1Font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let line2Font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)

        func width(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }

        /* Fixed slots: each field reserves the width of its widest plausible value, so a reading going
         * 9 → 10 or 99 → 100 never changes the item's width. */
        struct Slot { let text: String; let width: CGFloat; let font: NSFont }
        var topSlots: [Slot] = []
        var bottomSlots: [Slot] = []

        if on(showTempKey, default: defaultFor(showTempKey)) {
            topSlots.append(Slot(text: "\(TempUnit.value(last.temp))°", width: width("88°", line1Font), font: line1Font))
        }
        if on(showUtilKey, default: defaultFor(showUtilKey)) {
            topSlots.append(Slot(text: "\(last.util)%", width: width("888%", line1Font), font: line1Font))
        }
        if on(showVRAMKey, default: defaultFor(showVRAMKey)), last.vramUsedMB > 0 {
            let usedGB = Double(last.vramUsedMB) / 1024.0
            let usedText = usedGB < 10 ? String(format: "%.1f", usedGB) : String(format: "%.0f", usedGB)
            topSlots.append(Slot(text: "\(usedText)G", width: width("8.8G", line1Font), font: line1Font))
        }
        if on(showClocksKey, default: defaultFor(showClocksKey)) {
            bottomSlots.append(Slot(text: "\(last.gpcMHz)MHz", width: width("9999MHz", line2Font), font: line2Font))
        }
        if on(showPowerKey, default: defaultFor(showPowerKey)) {
            bottomSlots.append(Slot(text: "\(last.powerMW / 1000)W", width: width("999W", line2Font), font: line2Font))
        }

        if topSlots.isEmpty && bottomSlots.isEmpty {
            topSlots = [Slot(text: "\(TempUnit.value(last.temp))°", width: width("88°", line1Font), font: line1Font)]
        }
        if topSlots.isEmpty { topSlots = bottomSlots; bottomSlots = [] }

        func slotsWidth(_ slots: [Slot]) -> CGFloat {
            slotGap * CGFloat(max(0, slots.count - 1)) + slots.reduce(0) { $0 + $1.width }
        }
        /* Compact gaps inside each line. The only column that is forced to line up is the last one, so the
         * power on line two starts exactly under the VRAM on line one. The item width is frozen once, so
         * digits changing never resize it. */
        let slotGap: CGFloat = 2.5

        func lineWidth(_ slots: [Slot]) -> CGFloat {
            slotGap * CGFloat(max(0, slots.count - 1)) + slots.reduce(0) { $0 + $1.width }
        }

        // x offset of the last field's column, taken from the wider line.
        let topLastX = lineWidth(topSlots) - (topSlots.last?.width ?? 0)
        let bottomLastX = bottomSlots.isEmpty ? 0 : lineWidth(bottomSlots) - (bottomSlots.last?.width ?? 0)
        let lastColumnX = max(topLastX, bottomLastX)
        let lastColumnWidth = max(topSlots.last?.width ?? 0, bottomSlots.last?.width ?? 0)

        if barTextWidth == 0 {
            barTextWidth = ceil(lastColumnX + lastColumnWidth) + 6
        }
        let textWidth = barTextWidth

        /* One rotor per detected fan (capped at four so the item cannot grow unbounded). */
        let fanSpeeds = last.fans
        let shownFans = on(showFanKey, default: defaultFor(showFanKey)) ? min(fanSpeeds.count, 4) : 0
        for i in 0..<shownFans {
            let rotor = barRotors[i] ?? FanRotor()
            barRotors[i] = rotor
            let real = Double(max(0, fanSpeeds[i])) / 60.0
            rotor.targetRevPerSec = FanSettings.useTrueSpeed ? real : min(2.5, real / 10.0)
        }

        let fansWidth = shownFans > 0
            ? CGFloat(shownFans) * iconSide + CGFloat(shownFans - 1) * iconGap + 3
            : 0
        let width = 1 + fansWidth + textWidth + 1
        let height: CGFloat = 22

        let rotorAngles: [CGFloat] = (0..<shownFans).map { barRotors[$0]?.angle ?? 0 }
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            NSColor.black.setFill()
            var x: CGFloat = 1
            for i in 0..<shownFans {
                let angle = i < rotorAngles.count ? rotorAngles[i] : 0
                drawFanGlyph(in: NSRect(x: x, y: (height - iconSide) / 2, width: iconSide, height: iconSide),
                             angle: angle)
                x += iconSide + iconGap
            }

            func drawLine(_ slots: [Slot], baselineY: CGFloat) {
                guard !slots.isEmpty else { return }
                var cursor = 1 + fansWidth
                for (i, slot) in slots.enumerated() {
                    var x = cursor
                    /* the last field of either line sits at the shared last-column offset */
                    if i == slots.count - 1 {
                        x = 1 + fansWidth + lastColumnX
                    }
                    (slot.text as NSString).draw(at: NSPoint(x: x, y: baselineY),
                                                 withAttributes: [.font: slot.font])
                    cursor += slot.width + slotGap
                }
            }

            /* Centre the two text rows optically: digits have no descenders, so the block height is the two
             * cap heights plus one gap, and that block — not the full font line boxes — is what gets centred. */
            let cap1 = line1Font.capHeight
            let cap2 = line2Font.capHeight
            let lineGap: CGFloat = 1.6
            let blockHeight = bottomSlots.isEmpty ? cap1 : cap1 + lineGap + cap2
            let blockBottom = ((height - blockHeight) / 2).rounded()
            let baseline1 = blockBottom + cap2 + lineGap       // line one's cap bottom, above line two's cap top
            let baseline2 = blockBottom
            let descent1 = abs(line1Font.descender)
            let descent2 = abs(line2Font.descender)
            drawLine(topSlots, baselineY: baseline1 - descent1)
            if !bottomSlots.isEmpty {
                drawLine(bottomSlots, baselineY: baseline2 - descent2)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // ---- building blocks

    /// Card name plus VRAM on the first line, PCIe link (and a merge of the throttle reason) on the second.
    private func gpuHeaderRow() -> NSMenuItem {
        let width = menuWidth, height: CGFloat = 40
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let gpu = GPUIdentity.current()
        let gpuName = gpu?.name ?? "NVIDIA GPU"
        /* VRAM from the kext when it has it, otherwise the card's own VRAM,totalMB property. */
        let vramMB = last.vramTotalMB > 0 ? last.vramTotalMB : (gpu?.vramMB ?? 0)
        let nameText = vramMB > 0
            ? "\(gpuName) \(Int((Double(vramMB) / 1024.0).rounded()))GB"
            : gpuName
        let name = NSTextField(labelWithString: nameText)
        name.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        name.textColor = .labelColor
        name.frame = NSRect(x: 16, y: 20, width: width - 32, height: 17)
        name.lineBreakMode = .byTruncatingTail

        let detail = pcieText()
        let slot = NSTextField(labelWithString: detail)
        slot.font = NSFont.systemFont(ofSize: 11)
        slot.textColor = .secondaryLabelColor
        slot.frame = NSRect(x: 16, y: 4, width: width - 32, height: 15)
        slot.lineBreakMode = .byTruncatingTail

        v.addSubview(name)
        v.addSubview(slot)
        let item = NSMenuItem()
        item.view = v
        return item
    }

    /// Same three fields System Information lists for a GPU: bus, link speed in GT/s and lane width.
    private func pcieText() -> String {
        var parts: [String] = []
        if last.pcieGen > 0 {
            let bus: String
            switch GPUIdentity.current()?.bus {
            case .thunderbolt: bus = L("雷雳", "雷靂", "Thunderbolt")
            default:           bus = "PCIe"
            }
            parts.append(L("总线 ", "匯流排 ", "Bus ") + bus)
            parts.append(L("链接速度 ", "連結速度 ", "Link speed ") + gtsText(for: last.pcieGen))
        }
        if last.pcieWidth > 0 {
            parts.append(L("PCIe Lane 宽度 x", "PCIe Lane 寬度 x", "PCIe lane width x") + "\(last.pcieWidth)")
        }
        return parts.joined(separator: " · ")
    }

    /// GT/s per lane for a PCIe generation, the way System Information writes it (8.0 GT/s, 32.0 GT/s, …).
    private func gtsText(for generation: Int) -> String {
        let table: [Int: Double] = [1: 2.5, 2: 5.0, 3: 8.0, 4: 16.0, 5: 32.0, 6: 64.0]
        guard let rate = table[generation] else { return "?\(generation) GT/s" }
        return rate == rate.rounded() ? String(format: "%.1f GT/s", rate) : String(format: "%.1f GT/s", rate)
    }

    private func sectionHeader(_ text: String) -> NSMenuItem {
        let width = menuWidth, height: CGFloat = 20
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        l.frame = NSRect(x: 14, y: 3, width: width - 28, height: height - 5)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    /// A group that belongs to the section above it (the process list under GPU utilisation). Same type as a
    /// section header, but padded on top so the two levels read differently.
    private func subHeader(_ text: String) -> NSMenuItem {
        let width = menuWidth, height: CGFloat = 24
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        l.frame = NSRect(x: 14, y: 2, width: width - 28, height: 14)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    /// Offers the bundled nvidia-smi command once. "Ignore" silences it until the installed driver
/// or the CUDA version changes, at which point the offer comes back on its own.
enum NvidiaSmiPrompt {
    private static let key = "nvidiaSmiPromptIgnoredFor"

    static var driverVersion: String {
        let raw = (try? String(contentsOfFile: "/Library/NullMoth/driver-version", encoding: .utf8)) ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Driver + CUDA version. Either one changing invalidates a previous "ignore".
    static var signature: String {
        "\(driverVersion)|\(CUDAInfo.current() ?? "")"
    }

    static var shouldOffer: Bool {
        guard !NvidiaSmiTool.isInstalled else { return false }
        return UserDefaults.standard.string(forKey: key) != signature
    }

    static func ignore() {
        UserDefaults.standard.set(signature, forKey: key)
    }
}

/// The main menu keeps one CUDA line (the version); everything else the driver can answer lives in
    /// this submenu, so the top-level list stays short.
    private func cudaItem(version: String) -> NSMenuItem {
        let item = row(L("CUDA", "CUDA", "CUDA"), version, chevron: true)
        item.isEnabled = true
        item.submenu = cudaMenu()
        return item
    }

    private func cudaMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let devices = CUDAInfo.devices
        guard !devices.isEmpty else { return m }
        let w = cudaMenuWidth

        if devices.count == 1 {
            addCUDADevice(devices[0], to: m, width: w, header: nil)
        } else {
            /* Multi-GPU layout: one block per device, each introduced by its own header row. Nothing here
             * assumes a single card, so a second GPU only needs testing, not new code. */
            for (i, d) in devices.enumerated() {
                addCUDADevice(d, to: m, width: w, header: "GPU \(i) · \(splitCUDA(d.name).model)")
                if i != devices.count - 1 { m.addItem(.separator()) }
            }
        }
        return m
    }

    /// "NVIDIA GeForce RTX 5080 (NVK GB203-A)" is wider than the submenu, so the backend tag travels
    /// separately instead of being cut off.
    private func splitCUDA(_ name: String) -> (model: String, backend: String) {
        guard let open = name.range(of: " ("), name.hasSuffix(")") else { return (name, "") }
        return (String(name[..<open.lowerBound]),
                String(name[open.upperBound..<name.index(before: name.endIndex)]))
    }

    private func addCUDADevice(_ d: CUDAInfo.Device, to m: NSMenu, width: CGFloat, header: String?) {
        let parts = splitCUDA(d.name)
        m.addItem(cudaNameRow(header ?? parts.model, width: width))
        if !parts.backend.isEmpty {
            m.addItem(row(L("后端", "後端", "Backend"), parts.backend, rowWidth: width))
        }
        m.addItem(row(L("计算能力", "計算能力", "Compute capability"), "\(d.major).\(d.minor)", rowWidth: width))
        m.addItem(row(L("SM 数", "SM 數", "SMs"), "\(d.sm)", rowWidth: width))
        m.addItem(row(L("CUDA 核心", "CUDA 核心", "CUDA cores"), grouped(d.cores), rowWidth: width))
        m.addItem(row(L("显存总量", "顯存總量", "Memory"), "\(grouped(d.totalMiB)) MiB", rowWidth: width))
        m.addItem(row(L("每块线程", "每區塊執行緒", "Threads/block"), grouped(d.maxThreadsPerBlock), rowWidth: width))
        m.addItem(row(L("Warp", "Warp", "Warp"), "\(d.warpSize)", rowWidth: width))
        m.addItem(row(L("共享内存", "共享記憶體", "Shared memory"), "\(d.sharedMemPerBlock / 1024) KiB", rowWidth: width))
        m.addItem(row(L("ECC", "ECC", "ECC"), d.ecc ? L("开启", "開啟", "on") : L("关闭", "關閉", "off"), rowWidth: width))
    }

    private func cudaNameRow(_ name: String, width: CGFloat) -> NSMenuItem {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: rowHeight))
        let l = NSTextField(labelWithString: name)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .tertiaryLabelColor
        l.lineBreakMode = .byTruncatingTail
        l.frame = NSRect(x: 14, y: 3, width: width - 28, height: rowHeight - 6)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    private func grouped(_ value: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private func row(_ label: String, _ value: String,
                     color: NSColor = .labelColor,
                     symbol: String? = nil,
                     labelColor: NSColor = .secondaryLabelColor,
                     labelWeight: NSFont.Weight = .regular,
                     icon: NSImage? = nil,
                     iconTint: NSColor = .secondaryLabelColor,
                     effect: LiveIconView.Effect = .none,
                     bar: (fraction: Double, color: NSColor)? = nil,
                     detail: String? = nil,
                     chevron: Bool = false,
                     rowWidth: CGFloat? = nil) -> NSMenuItem {
        let width = rowWidth ?? menuWidth, height = rowHeight
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        var labelX: CGFloat = 14
        if let icon {
            let iv = NSImageView(frame: NSRect(x: 12, y: (height - 16) / 2, width: 16, height: 16))
            iv.image = icon
            iv.imageScaling = .scaleProportionallyUpOrDown
            v.addSubview(iv)
            labelX = 34
        } else if let name = symbol {
            let iv = LiveIconView(frame: NSRect(x: 12, y: (height - 15) / 2, width: 16, height: 15))
            iv.symbol = name
            iv.tint = iconTint
            iv.effect = effect
            v.addSubview(iv)
            if !suppressLiveRegistration { liveViews.append(iv) }
            labelX = 34
        }

        let l = NSTextField(labelWithString: label)
        l.font = NSFont.systemFont(ofSize: 12, weight: labelWeight)
        l.textColor = labelColor
        l.lineBreakMode = .byTruncatingTail
        l.frame = NSRect(x: labelX, y: 3, width: 150, height: height - 6)
        v.addSubview(l)

        /* The value column keeps one right edge whether or not the row carries a bar, so numbers line up down
         * the whole menu; a bar is tucked in to the left of its number instead of pushing it out. */
        let barWidth: CGFloat = 44
        let valueRight: CGFloat = width - (chevron ? 30 : 14)
        if chevron, let arrow = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            let iv = NSImageView(frame: NSRect(x: width - 24, y: (height - 12) / 2, width: 12, height: 12))
            iv.image = arrow
            iv.contentTintColor = .tertiaryLabelColor
            iv.imageScaling = .scaleProportionallyUpOrDown
            v.addSubview(iv)
        }
        /* An optional secondary string (the process name) sits between the label and the value and gives up
         * space to the number instead of pushing it around. */
        if let detail, !detail.isEmpty {
            let d = NSTextField(labelWithString: detail)
            d.font = NSFont.systemFont(ofSize: 12)
            d.textColor = .tertiaryLabelColor
            d.lineBreakMode = .byTruncatingMiddle
            let x = labelX + 76
            d.frame = NSRect(x: x, y: 3, width: max(40, valueRight - 62 - x), height: height - 6)
            v.addSubview(d)
        }
        let r = NSTextField(labelWithString: value)
        r.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        r.textColor = color
        r.alignment = .right
        r.frame = NSRect(x: labelX + 118, y: 3, width: max(60, valueRight - labelX - 118), height: height - 6)
        v.addSubview(r)

        if let b = bar {
            let valueW = r.intrinsicContentSize.width
            let x = max(labelX + 120, valueRight - valueW - 8 - barWidth)
            let bv = BarView(frame: NSRect(x: x, y: 0, width: barWidth, height: height))
            bv.fraction = b.fraction
            bv.color = b.color
            v.addSubview(bv)
        }

        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    /// Compact row: one small spinning fan per row with the live reading. The row is only 34 pt tall, so a
    /// single fan and a pair both look balanced.
    private func fanRow(index: Int, rpm: Int, label: String? = nil, showPercent: Bool = true) -> NSMenuItem {
        let width = menuWidth
        let height: CGFloat = 28
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let rotor = rotors[index] ?? FanRotor()
        rotors[index] = rotor
        let real = Double(rpm) / 60.0
        rotor.targetRevPerSec = FanSettings.useTrueSpeed ? real : min(2.5, real / 10.0)

        let fan = SmallFanView(frame: NSRect(x: 12, y: (height - 16) / 2, width: 16, height: 16))
        fan.rotor = rotor
        v.addSubview(fan)
        liveViews.append(fan)

        let l = NSTextField(labelWithString: label ?? (L("风扇", "風扇", "Fan") + " \(index + 1)"))
        l.font = NSFont.systemFont(ofSize: 12)
        l.textColor = .secondaryLabelColor
        l.frame = NSRect(x: 36, y: 6, width: 90, height: 16)
        v.addSubview(l)

        let pct = last.fanMax > 0 ? Int((Double(rpm) / Double(last.fanMax) * 100).rounded()) : 0
        let rpmText = rpm > 0 ? "\(rpm) " + L("转/分", "轉/分", "RPM") : L("停转", "停轉", "Stopped")
        let r = NSTextField(labelWithString: rpm > 0 && showPercent ? rpmText + " · \(pct)%" : rpmText)
        r.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        r.textColor = rpm > 0 ? .labelColor : .tertiaryLabelColor
        r.alignment = .right
        r.frame = NSRect(x: 130, y: 6, width: width - 144, height: 16)
        v.addSubview(r)

        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ sel: Selector, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        if let s = symbol, let img = NSImage(systemSymbolName: s, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        return item
    }

    private func toggleItem(_ title: String, key: String, default def: Bool? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(toggleTitleOption(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = key
        item.state = on(key, default: def ?? defaultFor(key)) ? .on : .off
        return item
    }

    // ---- menu

    /// Red for really busy clients, orange for warm ones, secondary for the rest.
    private func procColor(_ percent: Double) -> NSColor {
        if percent >= 80 { return .systemRed }
        if percent >= 50 { return .systemOrange }
        return .secondaryLabelColor
    }

    private func buildDataMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if !suppressLiveRegistration { liveViews.removeAll() }

        if !last.loaded {
            menu.addItem(sectionHeader(L("状态", "狀態", "Status")))
            menu.addItem(row("SMCNvidiaGPU.kext", L("未加载", "未載入", "not loaded"), color: .systemRed, symbol: "exclamationmark.triangle"))
            menu.addItem(.separator())
            menu.addItem(row(L("右键", "右鍵", "Right click"), L("更多选项", "更多選項", "More options"), color: .tertiaryLabelColor, symbol: "cursorarrow.click.2"))
            return menu
        }

        menu.addItem(gpuHeaderRow())
        if let metal = MetalInfo.version {
            menu.addItem(row(L("Metal 支持", "Metal 支援", "Metal support"), metal))
        }
        if let cuda = CUDAInfo.current() {
            let extra = CUDAInfo.devices.count > 1 ? "  ·  \(CUDAInfo.devices.count) GPUs" : ""
            menu.addItem(cudaItem(version: cuda + extra))
        }
        if NvidiaSmiPrompt.shouldOffer {
            menu.addItem(.separator())
            menu.addItem(sectionHeader(L("nvidia-smi 未安装", "nvidia-smi 未安裝", "nvidia-smi is not installed")))
            menu.addItem(action(L("安装 nvidia-smi 命令", "安裝 nvidia-smi 命令", "Install nvidia-smi command"),
                                #selector(toggleNvidiaSmi), symbol: "terminal"))
            menu.addItem(action(L("忽略此提示", "忽略此提示", "Ignore this"),
                                #selector(ignoreNvidiaSmiPrompt), symbol: "xmark.circle"))
        }
        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("功耗与温度", "功耗與溫度", "Power & temperature")))
        menu.addItem(row(L("核心温度", "核心溫度", "Core temperature"), "\(TempUnit.value(last.temp)) \(TempUnit.mark)", color: tempColor(last.temp), symbol: "thermometer.medium",
                         iconTint: tempColor(last.temp),
                         effect: last.temp >= 75 ? .pulse(amp: 0.18, hz: 1.2) : .none))
        if last.vramTemp > 0 {
            menu.addItem(row(L("显存温度", "顯存溫度", "VRAM temperature"), "\(TempUnit.value(last.vramTemp)) \(TempUnit.mark)",
                             color: vramTempColor(last.vramTemp), symbol: "thermometer.medium",
                             iconTint: vramTempColor(last.vramTemp)))
        }
        let powerFrac = last.limitMW > 0 ? Double(last.powerMW) / Double(last.limitMW) : 0
        menu.addItem(row(L("功耗（平均）", "功耗（平均）", "Average power"), watts(last.powerMW), symbol: "bolt.fill",
                         iconTint: powerFrac > 0.85 ? .systemRed : (powerFrac > 0.6 ? .systemOrange : .systemYellow),
                         effect: powerFrac > 0.5 ? .pulse(amp: 0.10, hz: 2.2) : .none,
                         bar: last.limitMW > 0 ? (powerFrac, loadColor(powerFrac)) : nil))
        if last.instMW > 0 { menu.addItem(row(L("功耗（瞬时）", "功耗（瞬時）", "Instant power"), watts(last.instMW), symbol: "bolt")) }
        if last.tgpMW > 0 { menu.addItem(row("TGP", watts(last.tgpMW), symbol: "gauge.with.dots.needle.33percent")) }
        if last.limitMW > 0 {
            let text = last.limitReqMW > 0 && last.limitReqMW != last.limitMW
                ? "\(watts(last.limitMW))  ←  \(watts(last.limitReqMW))"
                : watts(last.limitMW)
            menu.addItem(row(L("功率上限", "功率上限", "Power limit"), text, symbol: "speedometer"))
        }
        if last.tgpPresent {
            let v: String
            if last.tgpEnable == 0 { v = L("不跟随电源", "不跟隨電源", "fixed") }
            else if last.tgpAC < 0 { v = L("跟随电源 · 未知", "跟隨電源 · 未知", "follows source · unknown") }
            else if last.tgpAC > 0 { v = L("跟随电源 · 交流", "跟隨電源 · 交流", "follows source · mains") }
            else { v = L("跟随电源 · 电池", "跟隨電源 · 電池", "follows source · battery") }
            menu.addItem(row(L("电源预算", "電源預算", "Power budget"), v, symbol: "powerplug"))
        }

        menu.addItem(.separator())
        if last.fans.isEmpty && !last.systemFans.isEmpty {
            menu.addItem(sectionHeader(L("风扇（系统）", "風扇（系統）", "Fans (system)")))
            for (i, fan) in last.systemFans.enumerated() {
                menu.addItem(fanRow(index: i, rpm: fan.rpm, label: fan.name, showPercent: false))
            }
        } else {
            menu.addItem(sectionHeader(L("风扇", "風扇", "Fan")))
            if last.fans.isEmpty {
                menu.addItem(row(L("风扇", "風扇", "Fan"), L("停转（Zero RPM）", "停轉（Zero RPM）", "Stopped (Zero RPM)"), color: .secondaryLabelColor, symbol: "fanblades.slash"))
            }
            for (i, rpm) in last.fans.enumerated() {
                menu.addItem(fanRow(index: i, rpm: rpm))
            }
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("负载", "負載", "Load")))
        menu.addItem(row(L("GPU 利用率", "GPU 使用率", "GPU utilization"), "\(last.util) %", symbol: "chart.bar.fill",
                         effect: .bars(value: Double(last.util) / 100.0, color: loadColor(Double(last.util) / 100.0)),
                         bar: (Double(last.util) / 100.0, loadColor(Double(last.util) / 100.0))))
        if !last.procList.isEmpty {
            menu.addItem(subHeader(L("占用最高的进程", "佔用最高的進程", "Top GPU processes")))
            for entry in last.procList.prefix(5) {
                let percent = Double(entry.raw) / 100.0
                menu.addItem(row(GPUProcess.name(for: entry.pid),
                                 String(format: "%.1f %%", percent),
                                 color: procColor(percent),
                                 labelColor: .labelColor,
                                 labelWeight: .medium,
                                 icon: GPUProcess.icon(for: entry.pid)))
            }
        }
        menu.addItem(row(L("引擎", "引擎", "Engines"), L("FB\(last.fb)%  编\(last.enc)%  解\(last.dec)%   JPG\(last.jpg)%   OFA\(last.ofa)%", "FB\(last.fb)%  編\(last.enc)%  解\(last.dec)%   JPG\(last.jpg)%   OFA\(last.ofa)%", "FB \(last.fb)%  enc \(last.enc)%  dec \(last.dec)%   jpg \(last.jpg)%   ofa \(last.ofa)%"), symbol: "square.stack.3d.up"))

        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("频率与显存", "頻率與顯存", "Clocks & VRAM")))
        menu.addItem(row(L("核心频率", "核心頻率", "Core clock"), "\(last.gpcMHz) MHz", symbol: "cpu"))
        menu.addItem(row(L("显存频率", "顯存頻率", "Memory clock"), "\(last.dramMHz) MHz", symbol: "memorychip"))
        if last.nvdMHz > 0 { menu.addItem(row(L("NVD 频率", "NVD 頻率", "NVD clock"), "\(last.nvdMHz) MHz", symbol: "waveform.path")) }
        if last.vramTotalMB > 0 {
            let f = Double(last.vramUsedMB) / Double(last.vramTotalMB)
            menu.addItem(row(L("显存占用", "顯存佔用", "VRAM used"), "\(last.vramUsedMB) / \(last.vramTotalMB) MB", symbol: "internaldrive",
                             bar: (f, loadColor(f))))
        }
        menu.addItem(row("P-State", "P\(last.pstate)", symbol: "leaf"))

        menu.addItem(.separator())
        if last.throttle >= 0 {
            let throttling = isThrottling(last.throttle)
            menu.addItem(sectionHeader(L("限制", "限制", "Limits")))
            menu.addItem(row(L("降频原因", "降頻原因", "Throttle reason"), throttleText(last.throttle),
                             color: throttling ? .systemOrange : .labelColor,
                             symbol: throttling ? "exclamationmark.triangle" : "checkmark.circle",
                             iconTint: throttling ? .systemOrange : .secondaryLabelColor,
                             effect: throttling ? .blink(hz: 1.0) : .none))
        }

        if last.vbios != nil || last.eccCorr > 0 || last.eccUncorr > 0 || last.bar1Total > 0 {
            menu.addItem(.separator())
            menu.addItem(sectionHeader(L("其它", "其它", "Other")))
            if let v = last.vbios { menu.addItem(row("VBIOS", v, symbol: "doc.text")) }
            if last.eccCorr > 0 || last.eccUncorr > 0 {
                menu.addItem(row("ECC", L("校正 \(last.eccCorr) · 未校正 \(last.eccUncorr)", "校正 \(last.eccCorr) · 未校正 \(last.eccUncorr)", "corrected \(last.eccCorr) · uncorrected \(last.eccUncorr)"), symbol: "checkmark.shield"))
            }
            if last.bar1Total > 0 {
                menu.addItem(row(L("BAR1 窗口", "BAR1 窗口", "BAR1 window"), "\(last.bar1Free) / \(last.bar1Total) MB", symbol: "rectangle.split.3x1"))
            }
        }

        return menu
    }

    /// Right-click menu: everything that changes state or leaves the app.
    private func buildOptionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if last.loaded {
            menu.addItem(sectionHeader(L("操作", "操作", "Actions")))
            menu.addItem(action(L("复制全部", "複製全部", "Copy all"), #selector(copyAll), symbol: "doc.on.doc"))
            menu.addItem(action(L("立即刷新", "立即重新整理", "Refresh now"), #selector(refreshNow), symbol: "arrow.clockwise"))
            menu.addItem(action(NvidiaSmiTool.isInstalled
                                ? L("卸载 nvidia-smi 命令", "卸載 nvidia-smi 命令", "Uninstall nvidia-smi command")
                                : L("安装 nvidia-smi 命令", "安裝 nvidia-smi 命令", "Install nvidia-smi command"),
                                #selector(toggleNvidiaSmi), symbol: NvidiaSmiTool.isInstalled ? "trash" : "terminal"))
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("设置", "設定", "Settings")))
        let enabledNow = LoginItem.isEnabled
        let loginItem = NSMenuItem(title: enabledNow ? L("开机自启动", "開機自動啟動", "Start at login") : L("开机自启动（已关闭）", "開機自動啟動（已關閉）", "Start at login (off)"),
                                   action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.image = NSImage(systemSymbolName: "power.circle", accessibilityDescription: nil)
        loginItem.state = enabledNow ? .on : .off
        menu.addItem(loginItem)

        let titleMenu = NSMenu()
        titleMenu.addItem(toggleItem(L("温度", "溫度", "Temperature"), key: showTempKey))
        titleMenu.addItem(toggleItem(L("功耗", "功耗", "Power"), key: showPowerKey))
        titleMenu.addItem(toggleItem(L("风扇", "風扇", "Fan"), key: showFanKey))
        titleMenu.addItem(toggleItem(L("频率", "頻率", "Clocks"), key: showClocksKey))
        titleMenu.addItem(toggleItem(L("显存", "顯存", "VRAM"), key: showVRAMKey))
        titleMenu.addItem(toggleItem(L("利用率", "使用率", "Utilization"), key: showUtilKey))
        let langMenu = NSMenu()
        let stored = UserDefaults.standard.string(forKey: "language") ?? AppLanguage.system.rawValue
        for (title, value) in [("跟随系统 / 跟隨系統 / System", AppLanguage.system.rawValue),
                               ("简体中文", AppLanguage.zh.rawValue),
                               ("繁體中文", AppLanguage.zhHant.rawValue),
                               ("English", AppLanguage.en.rawValue)] {
            let item = NSMenuItem(title: title, action: #selector(setLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = stored == value ? .on : .off
            langMenu.addItem(item)
        }
        let langItem = NSMenuItem(title: L("语言", "語言", "Language"), action: nil, keyEquivalent: "")
        langItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        langItem.submenu = langMenu
        menu.addItem(langItem)

        let titleItem = NSMenuItem(title: L("菜单栏显示", "選單列顯示", "Menu bar"), action: nil, keyEquivalent: "")
        titleItem.image = NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil)
        titleItem.submenu = titleMenu
        menu.addItem(titleItem)

        if last.loaded {
            menu.addItem(.separator())
            menu.addItem(sectionHeader(L("状态", "狀態", "Status")))
            menu.addItem(row(L("驱动数据", "驅動數據", "Driver data"), "live \(last.live) · poll \(last.poll) · layout \(last.layout)",
                             color: .tertiaryLabelColor, symbol: "waveform.path.ecg",
                             effect: last.live == 1 ? .pulse(amp: 0.20, hz: 0.7) : .none))
        }

        menu.addItem(.separator())
        menu.addItem(action(L("退出", "結束", "Quit"), #selector(quit), symbol: "power"))
        return menu
    }

    // ---- actions

    // ---- autostart (the LaunchAgent installed by app/install.sh; enabled/disabled per user domain)

    @objc private func toggleFanSpeedMode(_ sender: NSMenuItem) {
        FanSettings.useTrueSpeed.toggle()
        UserDefaults.standard.set(FanSettings.useTrueSpeed, forKey: trueFanSpeedKey)
        sender.state = FanSettings.useTrueSpeed ? .on : .off
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        if LoginItem.isEnabled {
            LoginItem.disable()
        } else if !LoginItem.enable() {
            /* Creating the agent can fail when LaunchAgents is not writable; say so instead of lying. */
            let alert = NSAlert()
            alert.messageText = L("无法设置开机自启动", "無法設定開機自動啟動", "Could not enable start at login")
            alert.informativeText = plistURLMessage()
            alert.runModal()
        }
        let enabled = LoginItem.isEnabled
        sender.state = enabled ? .on : .off
        sender.title = enabled ? L("开机自启动", "開機自動啟動", "Start at login")
                              : L("开机自启动（已关闭）", "開機自動啟動（已關閉）", "Start at login (off)")
    }

    private func plistURLMessage() -> String {
        L("请确认 \(LoginItem.plistURL.path) 可写。", "請確認 \(LoginItem.plistURL.path) 可寫。",
          "Please check that \(LoginItem.plistURL.path) is writable.")
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
    @objc private func ignoreNvidiaSmiPrompt() {
        NvidiaSmiPrompt.ignore()
    }

    @objc private func toggleNvidiaSmi() {
        let ok = NvidiaSmiTool.isInstalled ? NvidiaSmiTool.uninstall() : NvidiaSmiTool.install()
        if !ok {
            let alert = NSAlert()
            alert.messageText = L("无法更改 nvidia-smi 命令", "無法變更 nvidia-smi 命令", "Could not change the nvidia-smi command")
            alert.informativeText = NvidiaSmiTool.bundledPath == nil
                ? L("App 包里找不到这个命令。", "App 包裡找不到這個命令。", "The command is missing from the app bundle.")
                : L("需要管理员权限，取消则没有改动。", "需要管理員權限，取消則沒有改動。", "Administrator rights are required; nothing changed.")
            alert.runModal()
        }
    }

    @objc private func refreshNow() { refresh() }

    @objc private func setLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: "language")
        dataMenu = buildDataMenu()
        optionsMenu = buildOptionsMenu()
        updateTitle()
    }

    @objc private func toggleTitleOption(_ sender: NSMenuItem) {
        barTextWidth = 0
        guard let key = sender.representedObject as? String else { return }
        let now = !on(key, default: defaultFor(key))
        UserDefaults.standard.set(now, forKey: key)
        sender.state = now ? .on : .off
        updateTitle()
    }

    @objc private func copyAll() {
        var lines: [String] = ["SMCNvidiaGPU"]
        if last.vramTemp > 0 { lines.append(L("显存温度: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)", "顯存溫度: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)", "VRAM temperature: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)")) }
        lines.append(L("核心温度: \(TempUnit.value(last.temp)) \(TempUnit.mark)", "核心溫度: \(TempUnit.value(last.temp)) \(TempUnit.mark)", "Core temperature: \(TempUnit.value(last.temp)) \(TempUnit.mark)"))
        lines.append(L("功耗(平均): \(watts(last.powerMW))", "功耗(平均): \(watts(last.powerMW))", "Average power: \(watts(last.powerMW))"))
        if last.instMW > 0 { lines.append(L("功耗(瞬时): \(watts(last.instMW))", "功耗(瞬時): \(watts(last.instMW))", "Instant power: \(watts(last.instMW))")) }
        if last.tgpMW > 0 { lines.append("TGP: \(watts(last.tgpMW))") }
        if last.limitMW > 0 {
            let text = last.limitReqMW > 0 && last.limitReqMW != last.limitMW ? "\(watts(last.limitMW)) (请求 \(watts(last.limitReqMW)))" : watts(last.limitMW)
            lines.append(L("功率上限: \(text)", "功率上限: \(text)", "Power limit: \(text)"))
        }
        if last.tgpPresent {
            let v: String
            if last.tgpEnable == 0 { v = "fixed" }
            else if last.tgpAC < 0 { v = "unknown" } else if last.tgpAC > 0 { v = "mains" } else { v = "battery" }
            lines.append(L("电源预算: \(v)", "電源預算: \(v)", "Power budget: \(v)"))
        }
        for (i, rpm) in last.fans.enumerated() { lines.append(L("风扇 ", "風扇 ", "Fan ") + "\(i + 1): \(rpm) RPM") }
        for fan in last.systemFans { lines.append("\(fan.name): \(fan.rpm) RPM") }
        if last.procPid > 0 {
            lines.append(L("GPU 进程: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %",
                           "GPU 進程: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %",
                           "GPU process: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %"))
        }
        lines.append(L("GPU 利用率: \(last.util) %", "GPU 使用率: \(last.util) %", "GPU utilization: \(last.util) %"))
        lines.append(L("引擎: FB\(last.fb)% 编\(last.enc)% 解\(last.dec)% JPG\(last.jpg)% OFA\(last.ofa)%", "引擎: FB\(last.fb)% 編\(last.enc)% 解\(last.dec)% JPG\(last.jpg)% OFA\(last.ofa)%", "Engines: FB \(last.fb)% enc \(last.enc)% dec \(last.dec)% jpg \(last.jpg)% ofa \(last.ofa)%"))
        lines.append(L("核心频率: \(last.gpcMHz) MHz", "核心頻率: \(last.gpcMHz) MHz", "Core clock: \(last.gpcMHz) MHz"))
        lines.append(L("显存频率: \(last.dramMHz) MHz", "顯存頻率: \(last.dramMHz) MHz", "Memory clock: \(last.dramMHz) MHz"))
        if last.vramTotalMB > 0 { lines.append(L("显存: \(last.vramUsedMB)/\(last.vramTotalMB) MB", "顯存: \(last.vramUsedMB)/\(last.vramTotalMB) MB", "VRAM: \(last.vramUsedMB)/\(last.vramTotalMB) MB")) }
        lines.append("P-State: P\(last.pstate)")
        if last.pcieGen > 0 || last.pcieWidth > 0 {
            lines.append("PCIe: " + (last.pcieGen > 0 ? "Gen\(last.pcieGen)" : "")
                         + (last.pcieWidth > 0 ? " x\(last.pcieWidth)" : ""))
        }
        if let metal = MetalInfo.number { lines.append("Metal: " + metal) }
        if let cuda = CUDAInfo.current() { lines.append("CUDA: " + cuda) }
        if let device = CUDAInfo.device {
            lines.append("CUDA compute: \(device.major).\(device.minor), \(device.sm) SMs")
        }
        lines.append(L("降频原因: ", "降頻原因: ", "Throttle reason: ") + throttleText(last.throttle))
        if let v = last.vbios { lines.append("VBIOS: \(v)") }
        lines.append(L("状态: ", "狀態: ", "Status: ") + last.state)

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

func runApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
