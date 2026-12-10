import Cocoa
import IOKit
import ServiceManagement
import CoreLocation

// MARK: - DDC (Apple Silicon, IOAVService)

typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
typealias IOFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

struct Svc { let ref: CFTypeRef; let display: CGDirectDisplayID?; let key: String; let name: String }

final class DDC {
    private let q = DispatchQueue(label: "ddc")
    private let lock = NSLock()
    private var pending: Int?
    private var services: [Svc] = []
    private let create: CreateFn?
    private let write: IOFn?
    private let read: IOFn?
    /// External displays dimmed in software (gamma) instead of DDC. Some monitors (e.g. LG UltraFine) ignore DDC brightness.
    private(set) var softIDs: [CGDirectDisplayID] = []
    private(set) var externals: [(name: String, key: String, soft: Bool, display: CGDirectDisplayID?)] = []

    init() {
        let h = dlopen(nil, RTLD_NOW)
        create = dlsym(h, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateFn.self) }
        write = dlsym(h, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: IOFn.self) }
        read = dlsym(h, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: IOFn.self) }
        refresh()
    }

    private func path(_ s: io_registry_entry_t) -> String {
        var p = [CChar](repeating: 0, count: 512)
        IORegistryEntryGetPath(s, kIOServicePlane, &p)
        return String(cString: p)
    }

    private func dispIndex(_ p: String) -> Int {
        guard let r = p.range(of: "dispext") else { return -1 }
        return Int(p[r.upperBound...].prefix { $0.isNumber }) ?? -1
    }

    /// Maps "dispextN" registry nodes to CoreGraphics display IDs via the EDID vendor/product.
    private func displayMap() -> [Int: (CGDirectDisplayID, String)] {
        var out: [Int: (CGDirectDisplayID, String)] = [:]
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        var used = Set<CGDirectDisplayID>()
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &it) == KERN_SUCCESS else { return out }
        while case let s = IOIteratorNext(it), s != 0 {
            let p = path(s)
            if p.contains("dispext"),
               let uuid = IORegistryEntryCreateCFProperty(s, "EDID UUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               uuid.count >= 8 {
                let vendor = UInt32(uuid.prefix(4), radix: 16) ?? 0
                let model = UInt32(uuid.dropFirst(4).prefix(4), radix: 16) ?? 0
                let swapped = ((model & 0xFF) << 8) | (model >> 8)   // CoreGraphics reports the product ID byte-swapped
                for i in 0..<Int(n) where !used.contains(ids[i]) && CGDisplayVendorNumber(ids[i]) == vendor
                    && (CGDisplayModelNumber(ids[i]) == model || CGDisplayModelNumber(ids[i]) == swapped) {
                    out[dispIndex(p)] = (ids[i], String(uuid.prefix(8))); used.insert(ids[i]); break
                }
            }
            IOObjectRelease(s)
        }
        IOObjectRelease(it)
        return out
    }

    private func screenName(_ id: CGDirectDisplayID) -> String {
        for sc in NSScreen.screens {
            if let n = sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID, n == id { return sc.localizedName }
        }
        return "Display \(id)"
    }

    private func isSoft(_ s: Svc) -> Bool {
        guard s.display != nil else { return false }
        if let v = D.object(forKey: "soft." + s.key) as? Bool { return v }
        return false   // opt-in per monitor: some displays (e.g. LG UltraFine) ignore DDC brightness
    }

    func refresh() {
        guard let create = create else { return }
        let map = displayMap()
        var found: [Svc] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return }
        while case let s = IOIteratorNext(it), s != 0 {
            let loc = IORegistryEntrySearchCFProperty(s, kIOServicePlane, "Location" as CFString,
                                                      kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)) as? String
            if loc == "External", let svc = create(kCFAllocatorDefault, s)?.takeRetainedValue() {
                let m = map[dispIndex(path(s))]
                found.append(Svc(ref: svc, display: m?.0, key: m?.1 ?? "unknown", name: m.map { screenName($0.0) } ?? "External display"))
            }
            IOObjectRelease(s)
        }
        IOObjectRelease(it)
        q.sync { services = found }
        reloadSoft()
    }

    func reloadSoft() {
        let all = q.sync { services }
        softIDs = all.filter { isSoft($0) }.compactMap { $0.display }
        externals = all.map { (name: $0.name, key: $0.key, soft: isSoft($0), display: $0.display) }
    }

    func setSoft(key: String, _ on: Bool) { D.set(on, forKey: "soft." + key); reloadSoft() }

    var count: Int { q.sync { services.count } }

    private func checksum(_ b: [UInt8]) -> UInt8 { b.reduce(0x6E ^ 0x51) { $0 ^ $1 } }

    func set(_ v: Int) {
        lock.lock(); pending = max(0, min(100, v)); lock.unlock()
        q.async { [self] in
            lock.lock(); let p = pending; pending = nil; lock.unlock()
            guard let v = p, let write = write else { return }
            var b: [UInt8] = [0x84, 0x03, 0x10, UInt8(v >> 8), UInt8(v & 0xFF)]
            b.append(checksum(b))
            for s in services where !isSoft(s) {
                for _ in 0..<2 {
                    _ = b.withUnsafeMutableBytes { write(s.ref, 0x37, 0x51, $0.baseAddress!, 6) }
                    usleep(12_000)
                }
            }
        }
    }

    /// Best-effort read of the current hardware brightness (some monitors never answer reads).
    func current() -> Int? {
        q.sync {
            guard let write = write, let read = read else { return nil }
            for s in services where !isSoft(s) {
                var req: [UInt8] = [0x82, 0x01, 0x10]
                req.append(checksum(req))
                _ = req.withUnsafeMutableBytes { write(s.ref, 0x37, 0x51, $0.baseAddress!, 4) }
                usleep(100_000)
                var r = [UInt8](repeating: 0, count: 12)
                let rc = r.withUnsafeMutableBytes { read(s.ref, 0x37, 0x51, $0.baseAddress!, 12) }
                if rc == KERN_SUCCESS && r[2] == 0x02 && r[4] == 0x10 && r[7] > 0 {
                    let cur = Int(r[8]) << 8 | Int(r[9])
                    if cur <= 100 { return cur }
                }
            }
            return nil
        }
    }
}

// MARK: - Color temperature (gamma formula, all displays)

final class Color {
    var current = 6500.0
    var timer: DispatchSourceTimer?
    var trim: [CGDirectDisplayID: Double] = [:]   // per-display warmth correction in K
    var soft = Set<CGDirectDisplayID>()   // displays dimmed in software (no DDC)
    var bright: Float = 1

    func setBrightness(_ b: Int, soft ids: [CGDirectDisplayID]) {
        soft = Set(ids)
        bright = Float(pow(Double(max(5, min(100, b))) / 100, 1 / 2.2))
        show(current)
    }

    func rgb(_ k: Double) -> (Float, Float, Float) {
        let t = k / 100
        func cl(_ x: Double) -> Float { Float(min(255, max(0, x)) / 255) }
        let r = t <= 66 ? 255 : 329.698727446 * pow(t - 60, -0.1332047592)
        let g = t <= 66 ? 99.4708025861 * log(t) - 161.1195681661 : 288.1221695283 * pow(t - 60, -0.0755148492)
        let b = t >= 66 ? 255 : (t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307)
        return (cl(r), cl(g), cl(b))
    }

    func show(_ k: Double) {
        current = k
        if k >= 6500 && (soft.isEmpty || bright >= 0.999) { CGDisplayRestoreColorSyncSettings(); return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        for i in 0..<Int(n) {
            let (r, g, b) = rgb(min(6500, max(1000, k + (trim[ids[i]] ?? 0))))
            let m: Float = soft.contains(ids[i]) ? bright : 1
            CGSetDisplayTransferByFormula(ids[i], 0, r * m, 1, 0, g * m, 1, 0, b * m, 1)
        }
    }

    func go(to target: Double, fade: Bool) {
        timer?.cancel(); timer = nil
        guard fade, abs(target - current) > 1 else { show(target); return }
        let from = current, steps = 30
        var i = 0
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [self] in
            i += 1
            show(from + (target - from) * Double(i) / Double(steps))
            if i >= steps { t.cancel(); timer = nil }
        }
        t.resume()
        timer = t
    }
}

// MARK: - Location (one-shot, approximate, stored locally)

final class Loc: NSObject, CLLocationManagerDelegate {
    let mgr = CLLocationManager()
    var onChange: (() -> Void)?

    func start() {
        mgr.delegate = self
        mgr.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        if mgr.authorizationStatus == .notDetermined { mgr.requestWhenInUseAuthorization() }
        else { mgr.requestLocation() }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        if m.authorizationStatus == .authorizedAlways { m.requestLocation() }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let c = locs.last?.coordinate else { return }
        let moved = !hasLocation || abs(c.latitude - lat) > 0.5 || abs(c.longitude - lon) > 0.5
        D.set(c.latitude, forKey: "lat"); D.set(c.longitude, forKey: "lon")
        if moved { onChange?() }
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - Sun times (NOAA / Almanac algorithm)

func sunEvent(day: Date, lat: Double, lon: Double, rise: Bool) -> Date? {
    let cal = Calendar.current
    let c = cal.dateComponents([.year, .month, .day], from: day)
    let n = Double(cal.ordinality(of: .day, in: .year, for: day) ?? 1)
    func rad(_ d: Double) -> Double { d * .pi / 180 }
    func deg(_ r: Double) -> Double { r * 180 / .pi }
    func norm(_ x: Double, _ m: Double) -> Double { let r = x.truncatingRemainder(dividingBy: m); return r < 0 ? r + m : r }
    let lngHour = lon / 15
    let t = n + ((rise ? 6.0 : 18.0) - lngHour) / 24
    let M = 0.9856 * t - 3.289
    let L = norm(M + 1.916 * sin(rad(M)) + 0.020 * sin(rad(2 * M)) + 282.634, 360)
    var RA = norm(deg(atan(0.91764 * tan(rad(L)))), 360)
    RA += floor(L / 90) * 90 - floor(RA / 90) * 90
    RA /= 15
    let sinDec = 0.39782 * sin(rad(L))
    let cosDec = cos(asin(sinDec))
    let cosH = (cos(rad(90.833)) - sinDec * sin(rad(lat))) / (cosDec * cos(rad(lat)))
    if cosH > 1 || cosH < -1 { return nil }
    var H = deg(acos(cosH))
    if rise { H = 360 - H }
    H /= 15
    let T = H + RA - 0.06571 * t - 6.622
    let ut = norm(T - lngHour, 24)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    guard let base = utc.date(from: DateComponents(year: c.year, month: c.month, day: c.day)) else { return nil }
    return base.addingTimeInterval(ut * 3600)
}

// MARK: - Settings

let D = UserDefaults.standard
func def(_ k: String, _ v: Int) -> Int { D.object(forKey: k) == nil ? v : D.integer(forKey: k) }

// startMin / endMin: minutes since midnight, or -1 = sunset / sunrise
var dayLevel: Int { get { def("day", 100) } set { D.set(newValue, forKey: "day") } }
var nightLevel: Int { get { def("night", 50) } set { D.set(newValue, forKey: "night") } }
var nightOn: Bool { get { D.bool(forKey: "nightOn") } set { D.set(newValue, forKey: "nightOn") } }
var scheduleOn: Bool { get { D.object(forKey: "sched") == nil ? true : D.bool(forKey: "sched") } set { D.set(newValue, forKey: "sched") } }
var startMin: Int { get { def("start", -1) } set { D.set(newValue, forKey: "start") } }
var endMin: Int { get { def("end", -1) } set { D.set(newValue, forKey: "end") } }
var nightK: Int { get { def("nightK", 1700) } set { D.set(newValue, forKey: "nightK") } }
var dayK: Int { get { def("dayK", 6500) } set { D.set(newValue, forKey: "dayK") } }
var rampMin: Int { get { def("ramp", 45) } set { D.set(newValue, forKey: "ramp") } }
var bedOn: Bool { get { D.bool(forKey: "bedOn") } set { D.set(newValue, forKey: "bedOn") } }
var bedMin: Int { get { def("bedMin", 22 * 60) } set { D.set(newValue, forKey: "bedMin") } }
var bedLevel: Int { get { def("bedLevel", 10) } set { D.set(newValue, forKey: "bedLevel") } }
var bedK: Int { get { def("bedK", 1400) } set { D.set(newValue, forKey: "bedK") } }

// Location for sunrise/sunset: detected once at launch and after wake (approximate, stored locally only).
// Without a location, "Sunset" falls back to 7 PM and "Sunrise" to 7 AM.
var hasLocation: Bool { D.object(forKey: "lat") != nil && D.object(forKey: "lon") != nil }
var lat: Double { D.double(forKey: "lat") }
var lon: Double { D.double(forKey: "lon") }

// MARK: - App

final class SliderView: NSView {
    let slider = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
    let label = NSTextField(labelWithString: "50%")
    let cslider = NSSlider(value: 1700, minValue: 1200, maxValue: 6500, target: nil, action: nil)
    let clabel = NSTextField(labelWithString: "1700K")
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 64))
        func row(_ sym: String, _ y: CGFloat, _ s: NSSlider, _ l: NSTextField) {
            let icon = NSImageView(image: NSImage(systemSymbolName: sym, accessibilityDescription: nil)!)
            icon.frame = NSRect(x: 14, y: y + 2, width: 18, height: 18)
            s.frame = NSRect(x: 38, y: y, width: 140, height: 22)
            s.isContinuous = true
            l.frame = NSRect(x: 182, y: y + 2, width: 54, height: 18)
            l.alignment = .right
            l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            addSubview(icon); addSubview(s); addSubview(l)
        }
        row("sun.min", 36, slider, label)
        row("flame", 6, cslider, clabel)
    }
    required init?(coder: NSCoder) { fatalError() }
}

struct Target { var b: Int; var k: Double; var night: Bool; var bed: Bool; var animating: Bool; var paused: Bool }

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let ddc = DDC()
    let color = Color()
    let loc = Loc()
    let sliderView = SliderView()
    var ticker: DispatchSourceTimer?
    var override: Double?          // manual on/off until the next scheduled event
    var overrideUntil: Date?
    var pausedUntil: Date?
    var lastB = -1
    var lastK = -1.0
    var cur = Target(b: 100, k: 6500, night: false, bed: false, animating: false, paused: false)
    let cal = Calendar.current

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.target = self
        item.button?.action = #selector(clicked)
        sliderView.slider.target = self
        sliderView.slider.action = #selector(sliderMoved)
        sliderView.cslider.target = self
        sliderView.cslider.action = #selector(colorMoved)

        if D.object(forKey: "day") == nil { dayLevel = max(ddc.current() ?? 100, 50) }
        apply(force: true)
        loc.onChange = { [self] in apply(force: true) }
        loc.start()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(reload), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        nc.addObserver(self, selector: #selector(reload), name: .NSSystemClockDidChange, object: nil)
        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(self, selector: #selector(reload), name: NSWorkspace.didWakeNotification, object: nil)
        wc.addObserver(self, selector: #selector(reapplyColor), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    @objc func reapplyColor() { lastK = -1; apply() }

    @objc func reload() {
        // displays may need a moment after wake/hotplug
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            ddc.refresh()
            loc.start()
            apply(force: true)
        }
    }

    // MARK: schedule math
    func event(_ day: Date, start: Bool) -> Date? {
        var m = start ? startMin : endMin
        if m < 0 && !hasLocation { m = start ? 19 * 60 : 7 * 60 }
        if m < 0 { return sunEvent(day: day, lat: lat, lon: lon, rise: !start) }
        return cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day)
    }

    func events(_ now: Date) -> [(Date, Bool)] {
        var out: [(Date, Bool)] = []
        for off in -1...1 {
            let d = cal.date(byAdding: .day, value: off, to: now)!
            if let s = event(d, start: true) { out.append((s, true)) }
            if let e = event(d, start: false) { out.append((e, false)) }
        }
        return out.sorted { $0.0 < $1.0 }
    }

    func ramp(_ s: TimeInterval) -> Double {
        let r = Double(rampMin) * 60
        return r <= 0 ? (s >= 0 ? 1 : 0) : min(1, max(0, s / r))
    }
    func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

    func bedDate(_ now: Date) -> Date {
        var b = cal.date(bySettingHour: bedMin / 60, minute: bedMin % 60, second: 0, of: now)!
        if b > now { b = cal.date(byAdding: .day, value: -1, to: b)! }
        return b
    }

    func target(_ now: Date) -> Target {
        let evs = events(now)
        let last = evs.last { $0.0 <= now }
        let lastStart = evs.last { $0.1 && $0.0 <= now }?.0
        var p = 0.0
        var paused = false
        if let pu = pausedUntil, now < pu { paused = true }
        else if let o = override { p = o }
        else if scheduleOn { if let l = last { let r = ramp(now.timeIntervalSince(l.0)); p = l.1 ? r : 1 - r } }
        else { p = nightOn ? 1 : 0 }

        var q = 0.0
        if !paused && bedOn && p > 0 && scheduleOn, let l = last, let ls = lastStart {
            let inNight = l.1 || now.timeIntervalSince(l.0) < Double(rampMin) * 60
            let b = bedDate(now)
            if inNight && b >= ls { q = ramp(now.timeIntervalSince(b)) }
        }
        let nb = lerp(Double(nightLevel), Double(bedLevel), q)
        let nk = lerp(Double(nightK), Double(bedK), q)
        let b = lerp(Double(dayLevel), nb, p)
        let k = lerp(Double(dayK), nk, p)
        let anim = !paused && override == nil && ((p > 0 && p < 1) || (q > 0 && q < 1))
        return Target(b: Int(b.rounded()), k: k, night: p >= 0.5 && !paused, bed: q >= 0.5 && !paused, animating: anim, paused: paused)
    }

    func apply(fade: Bool = false, force: Bool = false) {
        if force { lastB = -1; lastK = -1 }
        let t = target(Date())
        cur = t
        loadTrim()
        if t.b != lastB { ddc.set(t.b); color.setBrightness(t.b, soft: ddc.softIDs); lastB = t.b }
        var k = (t.k / 50).rounded() * 50
        if k > 6400 { k = 6500 }
        if fade || k != lastK { color.go(to: k, fade: fade); lastK = k }
        let name = t.paused ? "pause.circle" : (t.night ? "moon.fill" : "sun.max")
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "DimMachine")
        img?.isTemplate = true
        item.button?.image = img
        scheduleTick(t)
    }

    func loadTrim() {
        var t: [CGDirectDisplayID: Double] = [:]
        for e in ddc.externals { if let d = e.display { t[d] = Double(def("trim." + e.key, 0)) } }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        for i in 0..<Int(n) where CGDisplayIsBuiltin(ids[i]) != 0 { t[ids[i]] = Double(def("trim.builtin", 0)) }
        color.trim = t
    }

    // One timer, set only for the next moment something changes. No polling.
    func scheduleTick(_ t: Target) {
        ticker?.cancel(); ticker = nil
        let now = Date()
        var c: [Date] = []
        if t.animating { c.append(now.addingTimeInterval(60)) }
        if scheduleOn {
            if let n = events(now).first(where: { $0.0 > now.addingTimeInterval(1) }) { c.append(n.0) }
            if bedOn {
                var b = cal.date(bySettingHour: bedMin / 60, minute: bedMin % 60, second: 0, of: now)!
                if b <= now { b = cal.date(byAdding: .day, value: 1, to: b)! }
                c.append(b)
            }
        }
        if let pu = pausedUntil, pu > now { c.append(pu) }
        if override != nil, let ou = overrideUntil, ou > now { c.append(ou) }
        guard let d = c.min() else { return }
        let s = DispatchSource.makeTimerSource(queue: .main)
        s.schedule(wallDeadline: .now() + max(1, d.timeIntervalSinceNow + 1), leeway: .seconds(2))
        s.setEventHandler { [self] in tick() }
        s.resume()
        ticker = s
    }

    func tick() {
        let now = Date()
        if let pu = pausedUntil, now >= pu { pausedUntil = nil }
        if override != nil, let ou = overrideUntil, now >= ou { override = nil; overrideUntil = nil }
        apply()
    }

    // MARK: UI
    @objc func clicked() {
        guard let ev = NSApp.currentEvent else { return }
        let right = ev.type == .rightMouseUp || ev.modifierFlags.contains(.control)
        let m = right ? optionsMenu() : sliderMenu()
        m.delegate = self
        item.menu = m
        item.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) { item.menu = nil }

    func sliderMenu() -> NSMenu {
        let m = NSMenu()
        let t = target(Date()); cur = t
        sliderView.slider.integerValue = t.b
        sliderView.label.stringValue = "\(t.b)%"
        var k = Int((t.k / 50).rounded()) * 50
        if k > 6400 { k = 6500 }
        sliderView.cslider.integerValue = k
        sliderView.clabel.stringValue = k >= 6500 ? "Off" : "\(k)K"
        let i = NSMenuItem(); i.view = sliderView
        m.addItem(i)
        if ddc.count == 0 {
            let e = NSMenuItem(title: "No external display found", action: nil, keyEquivalent: ""); e.isEnabled = false
            m.addItem(e)
        }
        return m
    }

    @objc func sliderMoved(_ s: NSSlider) {
        let v = s.integerValue
        if cur.bed { bedLevel = v } else if cur.night { nightLevel = v } else { dayLevel = v }
        sliderView.label.stringValue = "\(v)%"
        ddc.set(v); color.setBrightness(v, soft: ddc.softIDs); lastB = v
    }

    @objc func colorMoved(_ s: NSSlider) {
        var v = Int((s.doubleValue / 50).rounded()) * 50
        if v > 6400 { v = 6500 }
        if cur.bed { bedK = v } else if cur.night { nightK = v } else { dayK = v }
        sliderView.clabel.stringValue = v >= 6500 ? "Off" : "\(v)K"
        color.go(to: Double(v), fade: false); lastK = Double(v)
    }

    func mi(_ t: String, _ a: Selector?, on: Bool = false, tag: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
        i.target = self; i.state = on ? .on : .off; i.tag = tag
        return i
    }

    func sub(_ title: String, _ m: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = m; return i
    }

    func fmt(_ m: Int) -> String {
        let h = m / 60, mm = m % 60
        return String(format: "%d:%02d %@", h % 12 == 0 ? 12 : h % 12, mm, h < 12 ? "AM" : "PM")
    }

    func optionsMenu() -> NSMenu {
        let m = NSMenu()
        let t = target(Date()); cur = t
        m.addItem(mi(t.night ? "Turn Night Dimming Off" : "Turn Night Dimming On", #selector(toggleNight)))
        m.addItem(mi(t.paused ? "Resume" : "Pause for 1 Hour", #selector(togglePause)))
        m.addItem(.separator())
        m.addItem(mi("Auto Schedule", #selector(toggleSched), on: scheduleOn))

        let st = NSMenu()
        st.addItem(mi("Sunset", #selector(setStart(_:)), on: startMin < 0, tag: -1))
        for h in [17, 18, 19, 20, 21] { st.addItem(mi(fmt(h * 60), #selector(setStart(_:)), on: startMin == h * 60, tag: h * 60)) }
        m.addItem(sub("Dim at", st))

        let en = NSMenu()
        en.addItem(mi("Sunrise", #selector(setEnd(_:)), on: endMin < 0, tag: -1))
        for v in [6 * 60, 7 * 60, 8 * 60, 9 * 60 + 30, 11 * 60] { en.addItem(mi(fmt(v), #selector(setEnd(_:)), on: endMin == v, tag: v)) }
        m.addItem(sub("Restore at", en))

        let rm = NSMenu()
        for v in [0, 15, 30, 45, 60, 90] { rm.addItem(mi(v == 0 ? "Instant" : "\(v) min", #selector(setRamp(_:)), on: rampMin == v, tag: v)) }
        m.addItem(sub("Fade duration", rm))

        let lv = NSMenu()
        for v in [5, 10, 15, 20, 25, 30, 40, 50] { lv.addItem(mi("\(v)%", #selector(setNightLevel(_:)), on: nightLevel == v, tag: v)) }
        m.addItem(sub("Night brightness", lv))

        let kk = NSMenu()
        for v in [6500, 3400, 2700, 2300, 1900, 1700, 1400, 1200] {
            kk.addItem(mi(v >= 6500 ? "Off" : "\(v)K", #selector(setNightK(_:)), on: nightK == v, tag: v))
        }
        m.addItem(sub("Night warmth", kk))

        let mw = NSMenu()
        var devs: [(String, String)] = [("Built-in display", "builtin")]
        devs += ddc.externals.map { ($0.name, $0.key) }
        for (name, key) in devs {
            let om = NSMenu()
            for off in [-600, -400, -200, 0, 200, 400, 600] {
                let label = off == 0 ? "Default" : (off < 0 ? "Warmer \(-off)K" : "Cooler \(off)K")
                let it = mi(label, #selector(setTrim(_:)), on: def("trim." + key, 0) == off)
                it.representedObject = [key, off] as [Any]
                om.addItem(it)
            }
            mw.addItem(sub(name, om))
        }
        m.addItem(sub("Match warmth", mw))

        let bd = NSMenu()
        bd.addItem(mi("Enabled", #selector(toggleBed), on: bedOn))
        let bt = NSMenu()
        for v in [21 * 60, 22 * 60, 23 * 60, 0] { bt.addItem(mi(fmt(v), #selector(setBedMin(_:)), on: bedMin == v, tag: v)) }
        bd.addItem(sub("Starts at", bt))
        let bl = NSMenu()
        for v in [3, 5, 10, 15, 20] { bl.addItem(mi("\(v)%", #selector(setBedLevel(_:)), on: bedLevel == v, tag: v)) }
        bd.addItem(sub("Brightness", bl))
        let bk = NSMenu()
        for v in [1700, 1400, 1200] { bk.addItem(mi("\(v)K", #selector(setBedK(_:)), on: bedK == v, tag: v)) }
        bd.addItem(sub("Warmth", bk))
        m.addItem(sub("Bedtime step", bd))

        if !ddc.externals.isEmpty {
            let sd = NSMenu()
            for (i, e) in ddc.externals.enumerated() { sd.addItem(mi(e.name, #selector(toggleSoft(_:)), on: e.soft, tag: i)) }
            m.addItem(sub("Software dimming", sd))
        }

        m.addItem(.separator())
        m.addItem(mi("Launch at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        m.addItem(mi("Rescan Displays", #selector(rescan)))
        m.addItem(mi("Quit", #selector(quit)))
        return m
    }

    @objc func toggleNight() {
        let want = !cur.night
        nightOn = want
        override = want ? 1 : 0
        overrideUntil = scheduleOn ? events(Date()).first(where: { $0.0 > Date().addingTimeInterval(1) })?.0 : nil
        pausedUntil = nil
        apply(fade: true)
    }
    @objc func togglePause() {
        pausedUntil = cur.paused ? nil : Date().addingTimeInterval(3600)
        apply(fade: true)
    }
    @objc func toggleSched() { scheduleOn.toggle(); override = nil; overrideUntil = nil; apply() }
    @objc func setStart(_ s: NSMenuItem) { startMin = s.tag; override = nil; apply() }
    @objc func setEnd(_ s: NSMenuItem) { endMin = s.tag; override = nil; apply() }
    @objc func setRamp(_ s: NSMenuItem) { rampMin = s.tag; apply() }
    @objc func setNightLevel(_ s: NSMenuItem) { nightLevel = s.tag; apply() }
    @objc func setNightK(_ s: NSMenuItem) { nightK = s.tag; apply() }
    @objc func toggleBed() { bedOn.toggle(); apply() }
    @objc func setBedMin(_ s: NSMenuItem) { bedMin = s.tag; apply() }
    @objc func setBedLevel(_ s: NSMenuItem) { bedLevel = s.tag; apply() }
    @objc func setBedK(_ s: NSMenuItem) { bedK = s.tag; apply() }
    @objc func setTrim(_ s: NSMenuItem) {
        guard let a = s.representedObject as? [Any], let key = a[0] as? String, let off = a[1] as? Int else { return }
        D.set(off, forKey: "trim." + key)
        lastK = -1
        apply()
    }
    @objc func toggleSoft(_ s: NSMenuItem) {
        let e = ddc.externals[s.tag]
        ddc.setSoft(key: e.key, !e.soft)
        apply(force: true)
    }
    @objc func rescan() { ddc.refresh(); apply(force: true) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {}
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
