import Cocoa
import IOKit
import ServiceManagement
import CoreLocation

// MARK: - DDC (Apple Silicon, IOAVService)

typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
typealias IOFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

final class DDC {
    private let q = DispatchQueue(label: "ddc")
    private let lock = NSLock()
    private var pending: Int?
    private var services: [CFTypeRef] = []
    private let create: CreateFn?
    private let write: IOFn?
    private let read: IOFn?

    init() {
        let h = dlopen(nil, RTLD_NOW)
        create = dlsym(h, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateFn.self) }
        write = dlsym(h, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: IOFn.self) }
        read = dlsym(h, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: IOFn.self) }
        refresh()
    }

    func refresh() {
        guard let create = create else { return }
        var found: [CFTypeRef] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return }
        while case let s = IOIteratorNext(it), s != 0 {
            let loc = IORegistryEntrySearchCFProperty(s, kIOServicePlane, "Location" as CFString,
                                                      kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)) as? String
            if loc == "External", let svc = create(kCFAllocatorDefault, s)?.takeRetainedValue() { found.append(svc) }
            IOObjectRelease(s)
        }
        IOObjectRelease(it)
        q.sync { services = found }
    }

    var count: Int { q.sync { services.count } }

    private func checksum(_ b: [UInt8]) -> UInt8 { b.reduce(0x6E ^ 0x51) { $0 ^ $1 } }

    func set(_ v: Int) {
        lock.lock(); pending = max(0, min(100, v)); lock.unlock()
        q.async { [self] in
            lock.lock(); let p = pending; pending = nil; lock.unlock()
            guard let v = p, let write = write else { return }
            var b: [UInt8] = [0x84, 0x03, 0x10, UInt8(v >> 8), UInt8(v & 0xFF)]
            b.append(checksum(b))
            for s in services {
                for _ in 0..<2 {
                    _ = b.withUnsafeMutableBytes { write(s, 0x37, 0x51, $0.baseAddress!, 6) }
                    usleep(12_000)
                }
            }
        }
    }

    func current() -> Int? {
        q.sync {
            guard let s = services.first, let write = write, let read = read else { return nil }
            var req: [UInt8] = [0x82, 0x01, 0x10]
            req.append(checksum(req))
            _ = req.withUnsafeMutableBytes { write(s, 0x37, 0x51, $0.baseAddress!, 4) }
            usleep(60_000)
            var r = [UInt8](repeating: 0, count: 12)
            let rc = r.withUnsafeMutableBytes { read(s, 0x37, 0x51, $0.baseAddress!, 12) }
            guard rc == KERN_SUCCESS else { return nil }
            let cur = Int(r[8]) << 8 | Int(r[9])
            return cur <= 100 ? cur : nil
        }
    }
}

// MARK: - Color temperature (gamma formula, all displays)

final class Color {
    var current = 6500.0
    var timer: DispatchSourceTimer?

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
        if k >= 6500 { CGDisplayRestoreColorSyncSettings(); return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let (r, g, b) = rgb(k)
        for i in 0..<Int(n) { CGSetDisplayTransferByFormula(ids[i], 0, r, 1, 0, g, 1, 0, b, 1) }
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

// startMin / endMin: minutes since midnight, or -1 = sun event
var dayLevel: Int { get { def("day", 100) } set { D.set(newValue, forKey: "day") } }
var nightLevel: Int { get { def("night", 25) } set { D.set(newValue, forKey: "night") } }
var nightOn: Bool { get { D.bool(forKey: "nightOn") } set { D.set(newValue, forKey: "nightOn") } }
var scheduleOn: Bool { get { D.object(forKey: "sched") == nil ? true : D.bool(forKey: "sched") } set { D.set(newValue, forKey: "sched") } }
var startMin: Int { get { def("start", -1) } set { D.set(newValue, forKey: "start") } }
var endMin: Int { get { def("end", -1) } set { D.set(newValue, forKey: "end") } }
var nightK: Int { get { def("nightK", 1700) } set { D.set(newValue, forKey: "nightK") } }
var dayK: Int { get { def("dayK", 6500) } set { D.set(newValue, forKey: "dayK") } }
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

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let ddc = DDC()
    let color = Color()
    let loc = Loc()
    let sliderView = SliderView()
    var timer: DispatchSourceTimer?
    var level: Int { nightOn ? nightLevel : dayLevel }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.target = self
        item.button?.action = #selector(clicked)
        sliderView.slider.target = self
        sliderView.slider.action = #selector(sliderMoved)
        sliderView.cslider.target = self
        sliderView.cslider.action = #selector(colorMoved)

        if D.object(forKey: "day") == nil, let c = ddc.current() { dayLevel = max(c, 30) }
        if scheduleOn { nightOn = isNightNow() }
        apply()
        schedule()
        loc.onChange = { [self] in
            if scheduleOn { nightOn = isNightNow() }
            apply(); schedule()
        }
        loc.start()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(reload), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reload), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(reload), name: .NSSystemClockDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reapplyColor), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    @objc func reapplyColor() { color.go(to: Double(nightOn ? nightK : dayK), fade: false) }

    @objc func reload() {
        // displays may need a moment after wake/hotplug
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            ddc.refresh()
            loc.start()
            if scheduleOn { nightOn = isNightNow() }
            apply()
            schedule()
        }
    }

    func apply(fade: Bool = false) {
        ddc.set(level)
        color.go(to: Double(nightOn ? nightK : dayK), fade: fade)
        let name = nightOn ? "moon.fill" : "sun.max"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "DimMachine")
        img?.isTemplate = true
        item.button?.image = img
    }

    // MARK: schedule
    func event(_ day: Date, start: Bool) -> Date? {
        var m = start ? startMin : endMin
        if m < 0 && !hasLocation { m = start ? 19 * 60 : 7 * 60 }
        if m < 0 { return sunEvent(day: day, lat: lat, lon: lon, rise: !start) }
        return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day)
    }

    func isNightNow() -> Bool {
        let now = Date()
        guard let s = event(now, start: true), let e = event(now, start: false) else { return false }
        return now >= s || now < e
    }

    func schedule() {
        timer?.cancel(); timer = nil
        guard scheduleOn else { return }
        let now = Date()
        let day = Calendar.current.date(byAdding: .day, value: 1, to: now)!
        var evs: [(Date, Bool)] = []
        for d in [now, day] {
            if let s = event(d, start: true) { evs.append((s, true)) }
            if let e = event(d, start: false) { evs.append((e, false)) }
        }
        guard let next = evs.filter({ $0.0 > now.addingTimeInterval(1) }).min(by: { $0.0 < $1.0 }) else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(wallDeadline: .now() + next.0.timeIntervalSinceNow, leeway: .seconds(5))
        t.setEventHandler { [self] in nightOn = next.1; apply(fade: true); schedule() }
        t.resume()
        timer = t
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
        sliderView.slider.integerValue = level
        sliderView.label.stringValue = "\(level)%"
        let k = nightOn ? nightK : dayK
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
        if nightOn { nightLevel = v } else { dayLevel = v }
        sliderView.label.stringValue = "\(v)%"
        ddc.set(v)
    }

    @objc func colorMoved(_ s: NSSlider) {
        var v = Int((s.doubleValue / 50).rounded()) * 50
        if v > 6400 { v = 6500 }
        if nightOn { nightK = v } else { dayK = v }
        sliderView.clabel.stringValue = v >= 6500 ? "Off" : "\(v)K"
        color.go(to: Double(v), fade: false)
    }

    func mi(_ t: String, _ a: Selector?, on: Bool = false, tag: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
        i.target = self; i.state = on ? .on : .off; i.tag = tag
        return i
    }

    func fmt(_ m: Int) -> String {
        let h = m / 60, mm = m % 60
        return String(format: "%d:%02d %@", h % 12 == 0 ? 12 : h % 12, mm, h < 12 ? "AM" : "PM")
    }

    func optionsMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(mi(nightOn ? "Turn Night Dimming Off" : "Turn Night Dimming On", #selector(toggleNight)))
        m.addItem(.separator())
        m.addItem(mi("Auto Schedule", #selector(toggleSched), on: scheduleOn))

        let st = NSMenu()
        st.addItem(mi("Sunset", #selector(setStart(_:)), on: startMin < 0, tag: -1))
        for h in [17, 18, 19, 20, 21] { st.addItem(mi(fmt(h * 60), #selector(setStart(_:)), on: startMin == h * 60, tag: h * 60)) }
        let stI = NSMenuItem(title: "Dim at", action: nil, keyEquivalent: ""); stI.submenu = st
        m.addItem(stI)

        let en = NSMenu()
        en.addItem(mi("Sunrise", #selector(setEnd(_:)), on: endMin < 0, tag: -1))
        for t in [6 * 60, 7 * 60, 8 * 60, 9 * 60 + 30, 11 * 60] { en.addItem(mi(fmt(t), #selector(setEnd(_:)), on: endMin == t, tag: t)) }
        let enI = NSMenuItem(title: "Restore at", action: nil, keyEquivalent: ""); enI.submenu = en
        m.addItem(enI)

        let lv = NSMenu()
        for v in [5, 10, 15, 20, 25, 30, 40, 50] { lv.addItem(mi("\(v)%", #selector(setNightLevel(_:)), on: nightLevel == v, tag: v)) }
        let lvI = NSMenuItem(title: "Night brightness", action: nil, keyEquivalent: ""); lvI.submenu = lv
        m.addItem(lvI)

        let kk = NSMenu()
        for v in [6500, 3400, 2700, 2300, 1900, 1700, 1400, 1200] {
            kk.addItem(mi(v >= 6500 ? "Off" : "\(v)K", #selector(setNightK(_:)), on: nightK == v, tag: v))
        }
        let kkI = NSMenuItem(title: "Night warmth", action: nil, keyEquivalent: ""); kkI.submenu = kk
        m.addItem(kkI)

        m.addItem(.separator())
        m.addItem(mi("Launch at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        m.addItem(mi("Rescan Displays", #selector(rescan)))
        m.addItem(mi("Quit", #selector(quit)))
        return m
    }

    @objc func setNightK(_ s: NSMenuItem) { nightK = s.tag; apply() }
    @objc func toggleNight() { nightOn.toggle(); apply(fade: true) }
    @objc func toggleSched() { scheduleOn.toggle(); if scheduleOn { nightOn = isNightNow(); apply() }; schedule() }
    @objc func setStart(_ s: NSMenuItem) { startMin = s.tag; if scheduleOn { nightOn = isNightNow(); apply() }; schedule() }
    @objc func setEnd(_ s: NSMenuItem) { endMin = s.tag; if scheduleOn { nightOn = isNightNow(); apply() }; schedule() }
    @objc func setNightLevel(_ s: NSMenuItem) { nightLevel = s.tag; apply() }
    @objc func rescan() { ddc.refresh(); apply() }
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
