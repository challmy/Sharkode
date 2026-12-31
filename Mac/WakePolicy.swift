import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps

enum WakeMode: String, CaseIterable, Identifiable {
    case system, online, ac, always
    var id: Self { self }
    var label: String {
        switch self { case .system: "按系统设置"; case .online: "接电息屏在线"; case .ac: "仅接电源"; case .always: "始终" }
    }
}

@MainActor final class WakePolicy: ObservableObject {
    @Published var mode: WakeMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "wakePolicy"); update() }
    }
    @Published private(set) var note = ""
    @Published private(set) var lidStatus: String?
    var canStartLidSession: Bool {
        // The clamshell policy can change when a dock is disconnected.
        lidStatus != nil && lidStatus != "当前系统已禁用睡眠"
    }
    private func readLidStatus() -> String? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        func flag(_ name: String) -> Bool? {
            IORegistryEntryCreateCFProperty(root, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
        }
        guard flag(kAppleClamshellStateKey) != nil else { return nil }
        if flag("SleepDisabled") == true { return "当前系统已禁用睡眠" }
        switch flag(kAppleClamshellCausesSleepKey) {
        case true: return "当前系统设置会在合盖时睡眠"
        case false: return "当前系统报告合盖不会触发睡眠"
        case nil: return "系统未提供合盖策略"
        }
    }
    @Published private(set) var onAC = false
    @Published private(set) var lidSession = false
    @Published private(set) var lidMessage = ""
    #if SHARKODE_LID
    @Published private(set) var screenStatus = ""
    @Published var remoteScreen = LidDesktop.enabled {
        didSet {
            LidDesktop.enabled = remoteScreen
            UserDefaults.standard.set(remoteScreen, forKey:"lidDesktop")
            update()
        }
    }
    #endif
    private var marker: String?
    private(set) var sessionMinutes = 0
    private var safetyStop = false
    func stopLidSession() {
        if let marker { try? FileManager.default.removeItem(atPath: marker) }
    }
    // Only a local button can request authorization. No remote input or
    // executable paths are used by the power guard.
    func startLidSession(battery: Bool, minutes: Int) {
        guard (battery ? [10,15,30] : [30,60,120,240,480]).contains(minutes) else { return }
        update()
        guard !lidSession, canStartLidSession else { return }
        guard onAC != battery else { lidMessage = "供电方式已变化，请重新确认"; return }
        guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
            lidMessage = "电脑温度较高，已暂停合盖不息屏"; return
        }
        sessionMinutes = minutes
        safetyStop = false
        let token = "/private/tmp/sharkode-lid-" + UUID().uuidString
        guard FileManager.default.createFile(atPath:token,contents:nil) else {
            lidMessage = "无法启动合盖不息屏"; return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        marker = token
        lidSession = true
        lidMessage = "等待系统授权，请先不要合盖"
        let script = """
        plugged() { /usr/bin/pmset -g batt | /usr/bin/grep -q 'AC Power'; }
        battery=\(battery ? 1 : 0)
        powerOK() {
            if [ "$battery" = 0 ]; then plugged; return; fi
            /usr/bin/pmset -g batt | /usr/bin/awk '
                /Battery Power/ { onBattery=1 }
                /InternalBattery/ { for(i=1;i<=NF;i++) if($i ~ /^[0-9]+%/) level=$i+0 }
                END { exit !(onBattery && level>30 && level<=100) }'
        }
        live() { [ -f \(token) ] && kill -0 \(pid) && powerOK; }
        live || exit 1
        state=$(/usr/bin/pmset -g) || exit 2
        [ -n "$state" ] || exit 2
        if echo "$state" | /usr/bin/grep -q 'SleepDisabled'; then
            echo "$state" | /usr/bin/grep -Eq '^[[:space:]]*SleepDisabled[[:space:]]+0[[:space:]]*$' || exit 2
        fi
        trap '/usr/bin/pmset disablesleep 0 || exit 3' EXIT
        trap 'exit 4' HUP INT TERM
        /usr/bin/pmset disablesleep 1 || exit 5
        duration=\(minutes * 60)
        end=$(( $(/bin/date +%s) + duration ))
        while live && [ "$(/bin/date +%s)" -lt "$end" ]; do /bin/sleep 5; done
        exit 0
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
        process.arguments = ["-e","on run argv","-e","do shell script (item 1 of argv) with administrator privileges","-e","end run",script]
        process.terminationHandler = { [weak self] task in
            let ok = task.terminationStatus == 0
            Task { @MainActor in self?.finishLidSession(ok) }
        }
        do { try process.run() } catch { finishLidSession(false) }
    }
    private func finishLidSession(_ ok: Bool) {
        stopLidSession()
        marker = nil
        lidSession = false
        update()
        if lidStatus == "当前系统已禁用睡眠" {
            lidMessage = "未确认恢复睡眠，请检查系统电源设置"
        } else if safetyStop { lidMessage = "电脑温度较高，合盖不息屏已结束" }
        else if ok { lidMessage = "合盖不息屏已结束" }
        else { lidMessage = "未开启合盖不息屏，请检查授权、供电和剩余电量" }
    }
    private var systemAssertion: IOPMAssertionID = 0
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?
    init() {
        mode = WakeMode(rawValue: UserDefaults.standard.string(forKey: "wakePolicy") ?? "") ?? .system
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }
    func update() {
        #if SHARKODE_LID
        let status = LidDesktop.refresh()
        if screenStatus != status { screenStatus = status }
        #endif
        let lid = readLidStatus()
        if lid != lidStatus { lidStatus = lid }
        var plugged = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            plugged = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == "AC Power"
        }
        if onAC != plugged { onAC = plugged }
        if lidSession {
            if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                safetyStop = true
                stopLidSession()
            }
            let message = "已开启合盖不息屏，时长 \(sessionMinutes) 分钟"
            if lid == "当前系统已禁用睡眠" && lidMessage != message { lidMessage = message }
        }
        let online = mode == .online && plugged
        if online && systemAssertion == 0 {
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Sharkode 息屏在线" as CFString, &systemAssertion)
            if result != kIOReturnSuccess { systemAssertion = 0 }
        } else if !online && systemAssertion != 0 {
            IOPMAssertionRelease(systemAssertion); systemAssertion = 0
        }
        let requested = mode == .always || (mode == .ac && plugged)
        if requested, assertion == 0 {
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                      IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                      "Sharkode 远程连接保持唤醒" as CFString, &assertion)
            if result != kIOReturnSuccess { assertion = 0 }
        } else if !requested, assertion != 0 {
            IOPMAssertionRelease(assertion); assertion = 0
        }
        let state = online ? (systemAssertion != 0 ? "允许显示器息屏，保持电脑在线" : "系统未接受唤醒请求") : requested ? (assertion != 0 ? "正在防止空闲息屏" : "系统未接受唤醒请求") : (mode == .ac || mode == .online ? "使用电池，遵循系统设置" : "遵循系统息屏设置")
        if note != state { note = state }
    }
    deinit {
        timer?.invalidate()
        if systemAssertion != 0 { IOPMAssertionRelease(systemAssertion) }
        if assertion != 0 { IOPMAssertionRelease(assertion) }
    }
}

@MainActor final class DisplayWakeOnView {
    private var lastView = -Double.infinity
    private var activity: IOPMAssertionID = 0
    func viewing() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastView = now }
        guard now - lastView > 3 else { return }
        IOPMAssertionDeclareUserActivity("Sharkode remote view" as CFString,
                                         kIOPMUserActiveLocal, &activity)
    }
}

#if SHARKODE_LID
// Only the independently distributed Mac host uses the optional virtual display.
// Keep the owner across reconnects while sharing, never beyond the sharing grant.
@MainActor enum LidDesktop {
    static var sharing = false { didSet { if !sharing { release() } } }
    static var enabled = UserDefaults.standard.bool(forKey: "lidDesktop")
    private static var owner: NSObject?
    private static var id: CGDirectDisplayID = 0
    private static var retryAfter = ContinuousClock.now
    private static var closed = false
    private static var changed = ContinuousClock.now - .seconds(30)
    private static var previous: CGDirectDisplayID = 0
    static var transitioning: Bool { enabled && sharing && (closed || changed.duration(to:.now) < .seconds(4)) }
    private static func release() {
        owner = nil
        id = 0
        retryAfter = .now
    }
    static func refresh(nativeFailed: Bool = false) -> String {
        guard sharing, enabled else { release(); return "" }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return "未能读取合盖状态" }
        defer { IOObjectRelease(service) }
        guard let shut = IORegistryEntryCreateCFProperty(service, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool else { return "未能读取合盖状态" }
        let primary = CGMainDisplayID()
        if shut != closed || primary != previous {
            changed = .now
            closed = shut
            previous = primary
        }
        guard shut else { release(); return "已待命 · 合盖后优先使用现有屏幕" }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return "正在等待显示器切换" }
        let usable = ids.prefix(Int(count)).filter { CGDisplayIsAsleep($0) == 0 && CGDisplayMirrorsDisplay($0) == 0 && !CGDisplayBounds($0).isEmpty }
        if usable.contains(where: { $0 != id && CGDisplayIsBuiltin($0) == 0 }) {
            release()
            return "正在使用外接显示器"
        }
        if owner == nil && !nativeFailed && usable.contains(primary) { return "正在使用系统主屏幕" }
        if owner != nil && usable.contains(id) { return "虚拟屏已就绪 · 1920 × 1080" }
        if .now >= retryAfter {
            owner = nil
            id = 0
            retryAfter = .now + .seconds(12)
            owner = SharkLidScreenCreate(&id)
            changed = .now
        }
        return owner == nil ? "无法创建虚拟屏，请连接外接显示器" : "正在启动虚拟屏"
    }
    static func mainScreen() -> CGDirectDisplayID {
        if sharing && enabled && closed && owner != nil && id != 0 && CGDisplayIsActive(id) > 0 { return id }
        return CGMainDisplayID()
    }
}
#endif
