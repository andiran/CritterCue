import AppKit
import ServiceManagement

// MARK: - Language

enum Language: String, CaseIterable {
    case taiwan = "zh-Hant-TW", english = "en"
    var name: String { self == .english ? "English" : "繁體中文（台灣）" }

    /// The user's choice; otherwise Chinese systems get Traditional Chinese and all others English.
    static func preferred(saved: String?, system: [String]) -> Language {
        saved.flatMap(Language.init) ?? (system.first?.hasPrefix("zh") == true ? .taiwan : .english)
    }
    static var current = preferred(saved: UserDefaults.standard.string(forKey: "interfaceLanguage"), system: Locale.preferredLanguages) {
        didSet { UserDefaults.standard.set(current.rawValue, forKey: "interfaceLanguage") }
    }
}

/// The text for the current language.
func tr(_ taiwan: String, _ english: String) -> String { Language.current == .english ? english : taiwan }

// MARK: - Session status

struct Session {
    let id: String
    var state: String
    let tool, project: String
    let updated, turnStart: Double
    var active: Bool { ["thinking", "working", "compacting"].contains(state) }
    var rank: Int { state == "waiting" ? 0 : state == "error" ? 1 : active ? 2 : state == "done" ? 3 : 4 }

    var label: String {
        switch state {
        case "waiting": return tr("需要你回覆", "Needs you")
        case "error": return tr("發生錯誤", "Error")
        case "done": return tr("完成了！", "Done!")
        case "compacting": return tr("整理對話中", "Compacting")
        case "thinking": return tr("思考中", "Thinking")
        default: return toolLabel
        }
    }
    private var toolLabel: String {
        let t = tool.lowercased()
        if t == "bash" { return tr("執行指令", "Running") }
        if ["edit", "write", "notebookedit"].contains(t) { return tr("修改檔案", "Editing") }
        if ["read", "grep", "glob"].contains(t) { return tr("閱讀檔案", "Reading") }
        if ["websearch", "webfetch"].contains(t) { return tr("查資料", "Searching") }
        if ["agent", "task"].contains(t) { return tr("分派子任務", "Delegating") }
        if t.contains("browser") || t.contains("chrome") { return tr("操作瀏覽器", "Browsing") }
        return tr("使用工具", "Using tools")
    }
}

/// True if `pid` has a child process started after `time` that has lived for over a second (hooks are far shorter).
func hasChild(of pid: pid_t, startedAfter time: Double, now: Double) -> Bool {
    var kids = [pid_t](repeating: 0, count: 512)
    let n = proc_listchildpids(pid, &kids, Int32(kids.count * MemoryLayout<pid_t>.size))
    guard n > 0 else { return false }
    return kids.prefix(Int(n)).contains { kid in
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard kid > 0, proc_pidinfo(kid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        let start = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
        return start > time && now - start > 1
    }
}

final class Store {
    let dir: URL
    var acknowledged: [String: Double] = [:]
    init() {
        dir = ProcessInfo.processInfo.environment["CRITTERCUE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/CritterCue/sessions")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Sessions worth showing, most urgent first.
    func load() -> [Session] {
        let now = Date().timeIntervalSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> Session? in
            guard let data = try? Data(contentsOf: url),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = d["state"] as? String, let updated = d["updated"] as? Double else { return nil }
            if now - updated > 86400 { try? FileManager.default.removeItem(at: url); return nil }
            let name = d["project"] as? String ?? ""  // Version 2.2 and earlier stored the Chinese for "No folder".
            var s = Session(id: url.lastPathComponent, state: state, tool: d["tool"] as? String ?? "",
                            project: name.isEmpty || name == "無資料夾" ? tr("無資料夾", "No folder") : name, updated: updated,
                            turnStart: d["turnStart"] as? Double ?? updated)
            if state == "idle" { return nil }
            if state == "done" || state == "error" {
                // Finished turns stay up until clicked, or for ten minutes.
                return now - updated > 600 || acknowledged[s.id] == updated ? nil : s
            }
            // Working or waiting: drop it if Claude Code quit without saying so.
            if let pid = d["pid"] as? Int { if kill(pid_t(pid), 0) != 0 && errno == ESRCH { return nil } }
            else if now - updated > 7200 { return nil }
            // No hook fires when the user allows a command, so look for the command itself.
            if state == "waiting", d["waitTool"] as? String == "Bash", let pid = d["pid"] as? Int,
               hasChild(of: pid_t(pid), startedAfter: updated, now: now) { s.state = "working" }
            return s
        }.sorted { ($0.rank, -$0.updated) < ($1.rank, -$1.updated) }
    }

    func acknowledge(_ sessions: [Session]) {
        for s in sessions where s.state == "done" || s.state == "error" { acknowledged[s.id] = s.updated }
    }
}

// MARK: - Connecting to Claude Code

/// Adds or removes this app's hooks in Claude Code's user settings, leaving everything else as it was.
enum Hooks {
    static let events = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                         "PostToolUseFailure", "PostToolBatch", "PermissionRequest", "PermissionDenied",
                         "PreCompact", "PostCompact", "Stop", "StopFailure", "Interrupt"]
    static let marker = "crittercue-hook"
    static var helper: String { Bundle.main.bundlePath + "/Contents/MacOS/" + marker }
    // Does nothing, successfully, if the app has been deleted.
    static var command: String { "[ ! -x \"\(helper)\" ] || \"\(helper)\" 2>/dev/null || true" }
    static var settings: URL {
        let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        return dir.appendingPathComponent("settings.json").resolvingSymlinksInPath()
    }

    struct Problem: LocalizedError { let errorDescription: String? }

    static func read() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: settings.path) else { return [:] }
        let data = try Data(contentsOf: settings)
        if data.isEmpty { return [:] }
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              d["hooks"] == nil || d["hooks"] is [String: [[String: Any]]] else {
            throw Problem(errorDescription: tr("看不懂 Claude 的設定檔，所以沒有更動它：", "Claude’s settings file could not be read, so it was left unchanged:") + "\n\(settings.path)")
        }
        return d
    }

    private static func commands(_ group: [String: Any]) -> [[String: Any]] { group["hooks"] as? [[String: Any]] ?? [] }

    private static func isOurs(_ hook: [String: Any]) -> Bool {
        let c = hook["command"] as? String ?? ""
        return c.contains(marker) || c.contains(Legacy.marker)
    }

    /// Whether the version with the old name was connected.
    static var legacyConnected: Bool {
        guard let hooks = (try? read())?["hooks"] as? [String: [[String: Any]]] else { return false }
        return hooks.values.joined().contains { commands($0).contains { ($0["command"] as? String ?? "").contains(Legacy.marker) } }
    }

    static var connected: Bool {
        guard let hooks = (try? read())?["hooks"] as? [String: [[String: Any]]] else { return false }
        return events.allSatisfy { e in
            (hooks[e] ?? []).contains { commands($0).contains { $0["command"] as? String == command } }
        }
    }

    static func set(_ on: Bool) throws {
        var d = try read()
        var hooks = d["hooks"] as? [String: [[String: Any]]] ?? [:]
        // Drop our own entries first, so connecting twice never duplicates them.
        for (event, groups) in hooks {
            let kept = groups.compactMap { g -> [String: Any]? in
                let all = commands(g), mine = all.filter(isOurs)
                if mine.isEmpty { return g }
                if mine.count == all.count { return nil }
                var g = g
                g["hooks"] = all.filter { !isOurs($0) }
                return g
            }
            hooks[event] = kept.isEmpty && !groups.isEmpty ? nil : kept
        }
        if on {
            for e in events { hooks[e, default: []].append(["hooks": [["type": "command", "command": command, "timeout": 5]]]) }
        }
        d["hooks"] = hooks.isEmpty ? nil : hooks

        let fm = FileManager.default
        try fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        var mode: Any = 0o600
        if fm.fileExists(atPath: settings.path) {
            // Keep one backup: the settings as they were before the pet was ever connected.
            let backup = URL(fileURLWithPath: settings.path + ".crittercue-backup")
            if on && !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: settings, to: backup) }
            mode = try fm.attributesOfItem(atPath: settings.path)[.posixPermissions] ?? mode
        }
        var out = try JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        out.append(10)
        try out.write(to: settings, options: .atomic)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: settings.path)
    }
}

// MARK: - Taking over from the old name

/// Up to version 2.1 this app had another name. The new one takes over its settings and connection,
/// so that nobody ends up with two pets.
enum Legacy {
    static let id = "local.claudepet", marker = "claude-pet-hook", app = "ClaudePet.app"
    static var home = FileManager.default.homeDirectoryForCurrentUser
    static var folders = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
    static var support = home.appendingPathComponent("Library/Application Support/ClaudePet")

    static var apps: [URL] {
        folders.map { $0.appendingPathComponent(app) }.filter {
            // Checked first because Bundle remembers apps that have since been moved.
            FileManager.default.fileExists(atPath: $0.path) && Bundle(url: $0)?.bundleIdentifier == id
        }
    }

    /// Returns the old apps that could not be moved to the Trash.
    static func takeOver(from old: [String: Any], to prefs: UserDefaults, store: Store) throws -> [URL] {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        running.forEach { $0.terminate() }
        let limit = Date().addingTimeInterval(3)
        while running.contains(where: { !$0.isTerminated }) && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }

        for key in ["pet", "scale", "roam", "bubble", "x", "y"] where prefs.object(forKey: key) == nil {
            if let v = old[key] { prefs.set(v, forKey: key) }
        }
        if Hooks.legacyConnected { try Hooks.set(true) }
        prefs.set(true, forKey: "asked")

        // Status files of sessions that are still open.
        let fm = FileManager.default, sessions = support.appendingPathComponent("sessions")
        for f in (try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            try? fm.moveItem(at: f, to: store.dir.appendingPathComponent(f.lastPathComponent))
        }
        return apps.filter { (try? fm.trashItem(at: $0, resultingItemURL: nil)) == nil }
    }
}

// MARK: - Drawing

func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

let dark = rgb(0x4A2A20), coral = rgb(0xE58A62), stripe = rgb(0xC26843), cream = rgb(0xFFEBD6)
let pink = rgb(0xF7AFA3), white = rgb(0xFFFFFF), steel = rgb(0x8E99AB), steelDark = rgb(0x5B6577)
let green = rgb(0x3FAE6B), amber = rgb(0xF2A71B), red = rgb(0xDB4A3F), blue = rgb(0x4A8FE0)

let palette: [Character: NSColor] = ["D": dark, "O": coral, "S": stripe, "L": cream, "P": pink, "B": pink, "N": dark]
let cat = [
    "..DD..........DD..",
    ".DOOD........DOOD.",
    ".DOPOD......DOPOD.",
    ".DOPPODDDDDDOPPOD.",
    ".DOOOOSOSSOSOOOOD.",
    "DOOOOOOOOOOOOOOOOD",
    "DOOOOOOOOOOOOOOOOD",
    "DOOOOOOOOOOOOOOOOD",
    "DOOOOOOOOOOOOOOOOD",
    "DOBOOOOLNNLOOOOBOD",
    "DOOOOOLLLLLLOOOOOD",
    ".DOOOOOOOOOOOOOOD.",
    "..DDOOOOOOOOOODD..",
    "..DOOOLLLLLLOOOD..",
    "..DOOLLLLLLLLOOD..",
    "..DOOLLLLLLLLOOD..",
    "..DOOOLLLLLLOOOD..",
    "..DLLDDDDDDDDLLD..",
    "...DD........DD...",
]

// MARK: - Animals

/// The pets to choose from. The classic cat is drawn from the character map above, the others by `Animal`.
let kinds = [
    ("classic", "經典小貓", "Classic Cat"), ("cat", "貓", "Cat"), ("dog", "狗", "Dog"), ("bear", "棕熊", "Brown Bear"),
    ("panda", "熊貓", "Panda"), ("chick", "小雞", "Chick"), ("otter", "水獺", "Otter"), ("owl", "貓頭鷹", "Owl"),
    ("seal", "海豹", "Seal"), ("leopard", "花豹", "Leopard"), ("deer", "鹿", "Deer"), ("raccoon", "浣熊", "Raccoon"),
]

/// Everything that changes how an animal looks from one moment to the next.
struct Pose: Hashable {
    var mood = "idle"
    var step = -1  // Where in its stride, while walking.
    var blink = false, beat = false
    var walking: Bool { step >= 0 }
}

/// A 52 x 48 sprite, in squares half the size of the cat's. Animals face the viewer; when they walk, they turn to the left.
struct Animal {
    static let w = 52, h = 48
    private var c = [Int](repeating: -1, count: w * h)
    private var grain = 1  // 2 draws in the classic cat's bigger squares.
    private let ink = 0x4A2A20

    private struct Look { var fur, shade, light, limb: Int }
    private static let looks: [String: Look] = [
        "cat": Look(fur: 0xEB9468, shade: 0xD67B50, light: 0xFFEBD6, limb: 0xFFEBD6),
        "dog": Look(fur: 0xE0A25A, shade: 0xC98743, light: 0xFFF1DE, limb: 0xFFF1DE),
        "bear": Look(fur: 0xA56B3F, shade: 0x8B5632, light: 0xE8C39A, limb: 0x8B5632),
        "panda": Look(fur: 0xFBF7F2, shade: 0xE2DAD3, light: 0xFBF7F2, limb: 0x4B4550),
        "chick": Look(fur: 0xFFDC55, shade: 0xF5C136, light: 0xFFEE9E, limb: 0xF08A34),
        "otter": Look(fur: 0x94694A, shade: 0x7B5439, light: 0xF1DCC0, limb: 0x7B5439),
        "owl": Look(fur: 0x9A7454, shade: 0x7F5D42, light: 0xF6E4C8, limb: 0xF0A23A),
        "seal": Look(fur: 0xC3CEDA, shade: 0xA5B3C3, light: 0xF4F7FA, limb: 0xA5B3C3),
        "leopard": Look(fur: 0xF3BC57, shade: 0xDFA03E, light: 0xFFF3DC, limb: 0xF3BC57),
        "deer": Look(fur: 0xC68A56, shade: 0xAD7242, light: 0xFBE9D2, limb: 0x7A4E33),
        "raccoon": Look(fur: 0xA3A9B4, shade: 0x888F9C, light: 0xF5F3F0, limb: 0x4A4D59),
    ]

    // Drawing tools. Positions are square centers; `s` runs over left (-1) and right (+1).
    private mutating func set(_ x: Int, _ y: Int, _ color: Int) {
        let x = x / grain * grain, y = y / grain * grain
        for j in 0..<grain { for i in 0..<grain where x >= 0 && y >= 0 && x + i < Self.w && y + j < Self.h { c[(y + j) * Self.w + x + i] = color } }
    }
    private mutating func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: Int) {
        for j in 0..<h { for i in 0..<w { set(x + i, y + j, color) } }
    }
    /// Fills a shape; `line` adds the dark outline, `shade` darkens its underside, `over` limits it to those colors.
    private mutating func shape(_ color: Int, line: Bool = true, shade: Int? = nil, over: [Int]? = nil, _ inside: (Double, Double) -> Bool) {
        let old = c, g = Double(grain)
        for y in stride(from: 0, to: Self.h, by: grain) {
            for x in stride(from: 0, to: Self.w, by: grain) {
                let a = Double(x) + (g - 1) / 2, b = Double(y) + (g - 1) / 2
                if inside(a, b) {
                    if let o = over, !o.contains(old[y * Self.w + x]) { continue }
                    set(x, y, shade != nil && !inside(a, b + 3) ? shade! : color)
                } else if line && (inside(a - g, b) || inside(a + g, b) || inside(a, b - g) || inside(a, b + g)) { set(x, y, ink) }
            }
        }
    }
    private mutating func oval(_ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ color: Int, line: Bool = true, shade: Int? = nil, over: [Int]? = nil, power: Double = 2) {
        shape(color, line: line, shade: shade, over: over) { pow(abs($0 - cx) / rx, power) + pow(abs($1 - cy) / ry, power) <= 1 }
    }
    /// An upright triangle with its tip at (tx, ty) and its base from x0 to x1 at `base`.
    private mutating func spike(_ tx: Double, _ ty: Double, _ x0: Double, _ x1: Double, _ base: Double, _ color: Int, line: Bool = true) {
        shape(color, line: line) { x, y in
            guard y >= ty && y <= base else { return false }
            let t = (y - ty) / (base - ty)
            return x >= tx + (x0 - tx) * t - 0.5 && x <= tx + (x1 - tx) * t + 0.5
        }
    }

    init(_ kind: String, _ pose: Pose) {
        let k = Self.looks[kind]!, m = pose.mood, mid = 25.5, sides = [-1.0, 1.0]
        let furs = [k.fur, k.shade]

        // Tails, on the right, behind everything.
        let wag = pose.beat ? 1.0 : 0
        switch kind {
        case "dog": oval(39, 33 - wag, 3, 5, k.fur, shade: k.shade); oval(39, 30 - wag, 1.6, 1.6, k.light, line: false)
        case "cat": oval(39, 41, 4, 1.8, k.fur); oval(42.5, 35 - wag, 2, 6, k.fur); oval(42.5, 30.5 - wag, 2, 1.6, k.light, line: false)
        case "bear", "panda": oval(37, 41, 2.5, 2.5, kind == "bear" ? k.shade : k.light)
        case "otter": oval(40, 43 - wag, 7, 2.6, k.fur, shade: k.shade)
        case "leopard":
            oval(39, 41, 5, 2, k.fur); oval(43, 35 - wag, 2, 6, k.fur)
            for y in [31, 35, 39] { box(42, y - Int(wag), 3, 1, 0x7A4524) }
            oval(43, 30 - wag, 2, 2, 0x7A4524)
        case "deer": oval(37, 35 - wag, 2.5, 3, k.light)
        case "raccoon":
            oval(41, 36 - wag, 4.5, 8, k.fur)
            for y in [30, 35, 40] { shape(k.limb, line: false, over: [k.fur]) { _, b in b >= Double(y) - wag && b < Double(y) + 2 - wag } }
        default: break
        }

        // Feet.
        for s in sides {
            switch kind {
            case "seal": oval(mid + s * 11, 44, 6, 2, k.limb)
            case "chick", "owl":
                oval(mid + s * 5, 45, 3.5, 1.3, k.limb)
            default: oval(mid + s * 6.5, 44.5, 4.2, 2, k.limb)
            }
        }

        // Body.
        oval(mid, 36.5, kind == "seal" ? 13 : kind == "chick" ? 12.5 : 10.5, 8, k.fur, shade: k.shade)
        switch kind {
        case "panda": shape(k.limb, line: false, over: furs) { _, y in y < 35 }
        case "owl":
            oval(mid, 38, 7, 5.5, k.light, line: false, over: furs)
            for (x, y) in [(22, 36), (28, 36), (25, 39), (19, 39), (31, 39), (22, 42), (28, 42)] { box(x, y, 2, 1, 0xC79A6B) }
        case "leopard":
            oval(mid, 38, 5.5, 6, k.light, line: false, over: furs)
            for (x, y) in [(17, 36), (18, 40), (33, 36), (32, 40)] { box(x, y, 2, 2, 0x7A4524) }
        case "deer":
            oval(mid, 38, 5, 6, k.light, line: false, over: furs)
            for (x, y) in [(17, 36), (19, 40), (33, 36), (31, 40)] { box(x, y, 2, 1, k.light) }
        default: oval(mid, 38.5, 7, 6, k.light, line: false, over: furs)
        }

        // Head, with its ears behind it.
        let hy = m == "idle" && pose.beat ? 1.0 : 0
        switch kind {
        case "bear", "panda", "leopard":
            for s in sides {
                oval(mid + s * 12, 11 + hy, 4.5, 4.5, kind == "panda" ? k.limb : k.fur)
                if kind != "panda" { oval(mid + s * 12, 11.5 + hy, 2.2, 2.2, kind == "bear" ? k.light : 0x7A4524, line: false) }
            }
        case "otter": for s in sides { oval(mid + s * 14, 13.5 + hy, 2.6, 2.6, k.shade) }
        case "cat", "raccoon":
            let inner = kind == "cat" ? 0xF7AFA3 : k.limb
            for s in sides {
                spike(mid + s * 13, 4 + hy, mid + s * 13 - (s < 0 ? 3 : 6), mid + s * 13 + (s < 0 ? 6 : 3), 14 + hy, k.fur)
                spike(mid + s * 12.5, 8 + hy, mid + s * 12.5 - 1.5, mid + s * 12.5 + 1.5, 13 + hy, inner, line: false)
            }
        case "owl": for s in sides { spike(mid + s * 14, 5 + hy, mid + s * 14 - (s < 0 ? 1 : 8), mid + s * 14 + (s < 0 ? 8 : 1), 15 + hy, k.shade) }
        case "deer":
            for s in sides {
                let x = mid + s * 8
                shape(0x8A5E3C) { (a: Double, b: Double) -> Bool in
                    let y: Double = b - hy, out: Double = (a - x) * s
                    if y >= 1 && y <= 12 && abs(out - (10 - y) * 0.25) <= 1 { return true }
                    if abs(y - 5) <= 0.5 && out >= 1 && out <= 5 { return true }
                    return abs(out - 5) <= 0.5 && y >= 2 && y <= 5
                }
                oval(mid + s * 17.5, 15 + hy, 4.5, 2.6, k.fur); oval(mid + s * 17.5, 15.4 + hy, 2.6, 1.2, 0xF3B9A8, line: false)
            }
        case "chick":
            for (x, y) in [(23.5, 7.0), (27.0, 5.5)] { oval(x, y + 1 + hy, 1.6, 3, k.fur) }
        default: break
        }
        let wide = kind == "deer" ? 14.0 : 16.0
        oval(mid, 21 + hy, wide, 11.5, k.fur, shade: k.shade, power: 2.4)

        // Markings.
        let f = mid, dark = 0x7A4524
        switch kind {
        case "cat":
            for (x, h) in [(-5.0, 3), (0, 5), (5, 3)] { box(Int(f + x - 0.5), Int(11 + hy), 2, h, 0xC26843) }
            for s in sides { box(Int(mid + s * 14 - 1.5), Int(20 + hy), 3, 1, 0xC26843); box(Int(mid + s * 14 - 1), Int(23 + hy), 2, 1, 0xC26843) }
            oval(f, 27 + hy, 6, 4, k.light, line: false, over: furs)
        case "dog":
            shape(k.light, line: false, over: furs) { a, b in abs(a - f) <= 1.6 + max(0, b - hy - 13) * 0.25 }
            oval(f, 27 + hy, 8, 5.5, k.light, line: false, over: furs + [k.light])
            for s in sides { oval(mid + s * 15.5, 19 + hy, 3.8, 8, 0x9C5F33, shade: 0x82492A) }
        case "bear": oval(f, 26.5 + hy, 6, 4.5, k.light, line: false, over: furs)
        case "panda": for s in sides { shape(k.limb, line: false, over: furs) { (a: Double, b: Double) -> Bool in
            let center: Double = f + s * 8
            let v: Double = b - 21.5 - hy
            let tilt: Double = s * v * 0.35
            let t: Double = a - center + tilt
            let across: Double = t * t / 18, down: Double = v * v / 24
            return across + down <= 1 } }
        case "chick": oval(f, 26 + hy, 11, 6, k.light, line: false, over: furs)
        case "otter": oval(f, 27.5 + hy, 11, 6.5, k.light, line: false, over: furs)
        case "owl": for s in sides { oval(f + s * 7, 21 + hy, 7.4, 7.6, k.light, line: false, over: furs) }
        case "seal":
            for s in sides { oval(f + s * 3, 27 + hy, 4, 3.3, k.light, line: false, over: furs) }
            for (x, y) in [(20, 12), (24, 11), (29, 13)] { box(x, y + Int(hy), 2, 1, k.shade) }
        case "leopard":
            for s in sides { oval(f + s * 3.2, 27 + hy, 4.2, 3.6, k.light, line: false, over: furs) }
            for (x, y) in [(18, 11), (22, 13), (27, 13), (31, 11), (25, 10), (11, 18), (12, 23), (14, 28), (38, 18), (37, 23), (35, 28), (15, 14), (34, 14)] {
                shape(dark, line: false, over: furs) { (a: Double, b: Double) -> Bool in
                    let u: Double = a - Double(x), v: Double = b - Double(y) - hy
                    return u >= 0 && u < 2 && v >= 0 && v < 2 }
            }
        case "deer":
            oval(f, 27.5 + hy, 7, 5, k.light, line: false, over: furs)
            for (x, y) in [(22, 12), (28, 12), (25, 14)] { box(x, y + Int(hy), 2, 1, k.light) }
        case "raccoon":
            shape(k.light, line: false, over: furs) { (a: Double, b: Double) -> Bool in
                let u: Double = abs(a - f), v: Double = b - hy, top: Double = 14 + abs(u - 7) * 0.35
                return v >= top && v <= 31 && u >= 2 }
            shape(k.limb, line: false, over: furs + [k.light]) { (a: Double, b: Double) -> Bool in
                let u: Double = abs(a - f), v: Double = b - hy
                let top: Double = 17.5 + abs(u - 8) * 0.25, bottom: Double = 25.5 + u * 0.12
                return v >= top && v <= bottom && u >= 3 }
            oval(f, 27.5 + hy, 5.5, 4, k.light, line: false, over: furs + [k.light, k.limb])
        default: break
        }

        // Eyes: 4 x 5, centered 8 (owl: 7) either side of the face.
        let onDark = kind == "panda" || kind == "raccoon"
        let lineInk = onDark ? 0xFFFFFF : ink, eyeInk = onDark ? 0x17131C : 0x2E1A16
        let ey = Int(18 + hy)
        for s in sides {
            let x = Int((f + s * (kind == "owl" ? 7 : 8) - 1.5).rounded())
            switch m {
            case "done":
                for (a, b) in [(-1, 3), (0, 2), (1, 1), (2, 1), (3, 2), (4, 3)] { box(x + a, ey + b, 1, 2, lineInk) }
            case "error":
                for i in 0..<5 { set(x + i, ey + i, lineInk); set(x + 4 - i, ey + i, lineInk) }
            case "idle":
                for (a, b) in [(-1, 2), (0, 3), (1, 4), (2, 4), (3, 3), (4, 2)] { set(x + a, ey + b, lineInk) }
            case _ where pose.blink: box(x - 1, ey + 3, 6, 1, lineInk)
            default:
                if kind == "owl" { oval(Double(x) + 1.5, Double(ey) + 2, 4.4, 4.4, 0xF7B733) }
                if onDark { box(x - 1, ey, 6, 5, 0xFFFFFF); box(x, ey - 1, 4, 7, 0xFFFFFF) }
                let up = m == "thinking" ? -1 : m == "working" ? 1 : 0
                box(x, ey + up, 4, 5, eyeInk)
                if !onDark { for a in [0, 3] { for b in [0, 4] where kind != "owl" { set(x + a, ey + up + b, c[(ey + 2) * Self.w + max(0, x - 2)]) } } }
                box(x + 1, ey + up + 1, 2, 2, 0xFFFFFF)
            }
        }

        // Nose, mouth and cheeks.
        let nx = Int((f - 0.5).rounded()), ny = Int(24 + hy), happy = m == "done"
        switch kind {
        case "chick", "owl":
            if happy && kind == "chick" { oval(f, 27.5 + hy, 2, 2, 0xD9612F) }
            oval(f, 25.5 + hy, kind == "chick" ? 3.2 : 2, kind == "chick" ? 1.5 : 2, 0xF08A34)
        default:
            let nose = kind == "raccoon" || kind == "seal" ? 0x2E2A33 : ink
            box(nx - 1, ny, 4, 2, nose); box(nx, ny + 2, 2, 1, nose)
            box(nx - 1, ny, 1, 1, 0xFFFFFF)
            if happy { box(nx - 2, ny + 4, 6, 1, ink); box(nx - 1, ny + 5, 4, 2, 0xE8756B) }
            else {
                box(nx, ny + 3, 2, 1, ink)
                for (a, b) in [(-1, 4), (-2, 4), (2, 4), (3, 4)] { set(nx + a, ny + b, ink) }
                if m == "error" { for a in -2...3 { set(nx + a, ny + 4, ink) } }
                if kind == "dog" && m != "error" { box(nx, ny + 4, 2, 3, 0xEE8A86) }
            }
            if ["cat", "otter", "seal", "leopard", "raccoon"].contains(kind) {
                for (a, b) in [(-9, 2), (-8, 2), (-9, 5), (-8, 4), (9, 2), (10, 2), (9, 4), (10, 5)] { set(nx + a, ny + b, k.shade == 0xA5B3C3 ? 0x7E8C9D : 0x9B7B66) }
            }
        }
        if !["owl", "raccoon"].contains(kind) {
            for s in sides { oval(f + s * 12, 26.5 + hy, 1.8, 1.1, 0xF59C93, line: false, over: furs + [k.light]) }
        }

        // Arms: at rest, waving, cheering or typing.
        let arm = ["chick", "owl"].contains(kind) ? k.shade : ["cat", "dog", "deer"].contains(kind) ? k.fur : k.limb
        switch m {
        case "working":
            shape(0x5B6577, line: false) { a, b in a >= 14 && a <= 37 && b >= 35 && b <= 46 && !((a == 14 || a == 37) && b == 35) }
            box(15, 36, 22, 10, 0x9AA5B7); box(15, 36, 22, 1, 0xB9C2D0)
            box(24, 40, 4, 3, 0xFFFFFF)
            box(11, 46, 30, 2, 0x5B6577)
            oval(13, pose.beat ? 41 : 43, 3, 2.4, arm); oval(38, pose.beat ? 43 : 41, 3, 2.4, arm)
        case "waiting":
            oval(8.5, pose.beat ? 28 : 30, 2.8, 5, arm)
            oval(35, 36, 2.4, 4, arm)
        case "done":
            oval(8.5, pose.beat ? 28 : 30, 2.8, 4.6, arm); oval(42.5, pose.beat ? 28 : 30, 2.8, 4.6, arm)
        default:
            for s in sides { oval(mid + s * (kind == "seal" || kind == "chick" ? 12 : 9.5), 36.5, 2.4, 4, arm) }
            if kind == "otter" {
                // Its favorite shell.
                oval(mid, 38, 4, 3, 0xF7AFA3); for x in [23, 25, 27] { box(x, 37, 1, 3, 0xE58A7C) }
            }
        }
    }

    private static var made: [String: [Pose: NSImage]] = [:]
    static func image(_ kind: String, _ pose: Pose) -> NSImage {
        if let i = made[kind]?[pose] { return i }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for (i, v) in (pose.walking ? Animal(walking: kind, pose) : Animal(kind, pose)).c.enumerated() where v >= 0 {
            px[i * 4] = UInt8(v >> 16 & 255); px[i * 4 + 1] = UInt8(v >> 8 & 255); px[i * 4 + 2] = UInt8(v & 255); px[i * 4 + 3] = 255
        }
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                         provider: CGDataProvider(data: Data(px) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let image = NSImage(cgImage: cg, size: NSSize(width: w, height: h))
        made[kind, default: [:]][pose] = image
        return image
    }
}

// MARK: - Walking

/// How an animal gets about. Legs are near hind, near front, far hind, far front, as parts of a cycle.
struct Gait {
    var speed: Double         // Points per second, at normal size.
    var stride: Double        // Points covered by one cycle, so that feet do not slide.
    var legs = [0, 0.25, 0.5, 0.75]
    var reach = 3.5, lift = 3.0, bob = 0.6
    var surge = 0.0           // 0 glides along; 1 moves only in pushes.
    var climbs = 0.35         // Steepest path: rise over run. Only the owl goes anywhere it likes.
    var rest = 5.0...12.0     // Seconds between walks.

    static func of(_ kind: String) -> Gait {
        switch kind {
        case "dog": return Gait(speed: 85, stride: 44, legs: [0, 0.5, 0.5, 0], reach: 4.5, lift: 4, bob: 1.6, rest: 3...8)
        case "bear": return Gait(speed: 34, stride: 40, reach: 3.5, lift: 2, bob: 1, rest: 8...18)
        case "panda": return Gait(speed: 26, stride: 32, legs: [0, 0.1, 0.5, 0.6], reach: 3, lift: 2, bob: 1.2, rest: 10...22)
        case "chick": return Gait(speed: 40, stride: 18, legs: [0, 0.5], reach: 3, lift: 2.5, bob: 1, rest: 3...7)
        case "otter": return Gait(speed: 62, stride: 46, legs: [0, 0.5, 0.08, 0.58], reach: 4, lift: 2.5, bob: 0, surge: 0.5)
        case "owl": return Gait(speed: 95, stride: 62, bob: 2.5, surge: 0.2, climbs: 9, rest: 8...16)
        case "seal": return Gait(speed: 30, stride: 24, bob: 0, surge: 1, rest: 9...20)
        case "leopard": return Gait(speed: 58, stride: 56, reach: 5.5, lift: 2, bob: 0.4)
        case "deer": return Gait(speed: 100, stride: 74, legs: [0.05, 0.5, 0.15, 0.6], reach: 6, lift: 5, bob: 4, surge: 0.4, rest: 4...10)
        case "raccoon": return Gait(speed: 66, stride: 28, legs: [0, 0.5, 0.5, 0], reach: 3, lift: 2.5, bob: 0.8, rest: 3...7)
        default: return Gait(speed: 46, stride: 38, reach: 3.5, lift: 2.5, bob: 0.5)
        }
    }
}

extension Animal {
    static let phases = 8

    private mutating func chain(_ links: [(x: Double, y: Double, r: Double)], _ color: Int, line: Bool = true, shade: Int? = nil, over: [Int]? = nil) {
        shape(color, line: line, shade: shade, over: over) { a, b in
            links.contains { l in
                let u: Double = a - l.x, v: Double = b - l.y
                return u * u + v * v <= l.r * l.r
            }
        }
    }

    /// The animal seen from the side, walking left.
    init(walking kind: String, _ pose: Pose) {
        grain = kind == "classic" ? 2 : 1
        let name = kind == "classic" ? "cat" : kind
        let k = Self.looks[name]!, g = Gait.of(name), furs = [k.fur, k.shade], dark = 0x7A4524
        let turn = Double(pose.step) / Double(Self.phases) * 2 * Double.pi
        func wave(_ shift: Double = 0, _ times: Double = 1) -> Double { sin(turn * times + shift * 2 * Double.pi) }
        let bob = name == "deer" ? -max(0, wave(0.1)) * g.bob : -abs(wave()) * g.bob

        func foot(_ i: Int) -> (dx: Double, up: Double) {
            let a = turn + g.legs[i] * 2 * Double.pi
            return (cos(a) * g.reach, max(0, sin(a)) * g.lift - (name == "deer" ? bob : 0))
        }
        func leg(_ i: Int, _ x: Double, _ top: Double, _ half: Double, _ color: Int, paw: Int) {
            let f = foot(i), fy = 45 - f.up, fx = x + f.dx
            shape(color) { a, b in
                guard b >= top && b <= fy else { return false }
                return abs(a - (x + (fx - x) * (b - top) / (fy - top))) <= half
            }
            oval(fx - 0.8, fy, half + 1, 1.4, paw)
        }

        // Head geometry; the body below may move it.
        var hx = 14.0, hy = 21 + bob, hw = 10.5, hh = 8.8

        switch name {
        case "chick":
            let peck = wave(0.25, 2) * 1.6
            hx = 20 + peck; hy = 19 + bob; hw = 10; hh = 9
            for i in [1, 0] {
                let f = foot(i), x = i == 0 ? 28.0 : 25.0
                shape(k.limb) { a, b in abs(a - (x + f.dx * (b - 38) / 8)) <= 0.6 && b >= 38 && b <= 45 - f.up }
                oval(x + f.dx - 1, 45.5 - f.up, 3, 0.8, k.limb)
            }
            chain([(38, 30 + bob, 2.5), (40.5, 27.5 + bob, 1.8)], k.shade)
            oval(28, 32.5 + bob, 11, 8.5, k.fur, shade: k.shade)
            oval(23, 35 + bob, 6, 5, k.light, line: false, over: furs)
            oval(32, 31 + bob - max(0, wave(0, 2)) * 2, 5.5, 3.6 + wave(0, 2) * 0.8, k.shade)
        case "owl":
            // Flies, wings beating either side.
            hx = 26; hy = 20 + wave(0.25) * g.bob; hw = 11.5; hh = 9.5
            let flap = wave()
            for s in [-1.0, 1.0] {
                chain((0..<8).map { i in
                    let d = Double(i)
                    return (26 + s * (9 + d * 2.1), hy + 9 - flap * d * d * 0.24 + d * 0.3, 4.4 - d * 0.36)
                }, k.shade)
                chain((1..<6).map { i in
                    let d = Double(i)
                    return (26 + s * (9 + d * 2.1), hy + 8 - flap * d * d * 0.24 + d * 0.3, 1.2)
                }, 0xB99070, line: false, over: [k.shade])
            }
            for x in [22.5, 29.5] { oval(x + 2, hy + 19.5, 2, 1.4, k.limb) }
            oval(27, hy + 12, 8, 7.5, k.fur, shade: k.shade)
            oval(26, hy + 13, 5, 5, k.light, line: false, over: furs)
        case "seal":
            // Heaves itself along on its belly.
            let heave = (0..<9).map { i -> (x: Double, y: Double, r: Double) in
                let d = Double(i), r = 8.6 - d * 0.68
                return (17 + d * 3.3, 45.5 - r - max(0, sin(turn - d * 0.55)) * 4.5, r)
            }
            hx = 14; hy = 27 - max(0, wave()) * 3.5; hw = 10; hh = 8.6
            let end = heave[8]
            oval(end.x + 4.5, end.y - 1.5, 3.4, 1.7, k.limb); oval(end.x + 4.5, end.y + 1.5, 3.4, 1.5, k.limb)
            chain(heave, k.fur, shade: k.shade)
            for (x, i) in [(26.0, 3), (32, 5), (38, 6)] { oval(x, heave[i].y - 2, 1.3, 0.8, k.shade, line: false, over: [k.fur]) }
            oval(22 + wave(0.25) * 3, 43.5 - max(0, wave(0.1)) * 1.5, 5, 1.9, k.limb)
        case "otter":
            // Long and low: the back ripples as it lopes.
            func back(_ x: Double) -> Double { 36 - sin(turn - (x - 18) * 0.13) * 2.6 }
            hx = 13; hy = back(16) - 9; hw = 9.5; hh = 8
            leg(3, 21, 36, 1.8, k.shade, paw: k.shade); leg(2, 36, 36, 1.8, k.shade, paw: k.shade)
            chain((0..<6).map { let d = Double($0); return (39 + d * 2, back(39 + d * 2) + 1.5 + d * 0.5, 3.6 - d * 0.42) }, k.shade)
            chain((0..<8).map { let d = Double($0); return (18 + d * 3, back(18 + d * 3), 6.2) }, k.fur, shade: k.shade)
            leg(0, 38, 38, 2, k.fur, paw: k.shade); leg(1, 23, 38, 2, k.fur, paw: k.shade)
        default:
            let big = name == "bear" || name == "panda", low = name == "leopard", tall = name == "deer"
            let by = (big ? 29.0 : low ? 33 : tall ? 28 : name == "raccoon" ? 31 : 31.5) + bob
            let half = big ? 2.9 : tall ? 1.3 : 2.0
            let front = 22.0, hind = low ? 41.0 : 38.5
            let limb = name == "panda" || name == "raccoon" ? k.limb : k.fur
            let far = name == "panda" ? 0x3A3540 : name == "raccoon" ? 0x3A3D47 : k.shade
            let paw = name == "bear" || name == "deer" ? k.limb : name == "leopard" ? k.fur : k.limb
            switch name {
            case "bear": hy = 25 + bob + wave(0.1) * 1.6; hx = 13 + wave(0.35) * 0.8
            case "panda": hy = 24 + bob + wave() * 1.4; hx = 13.5 + wave(0.25) * 1.2
            case "leopard": hy = 27 + wave(0.2) * 0.7; hx = 12.5; hh = 8
            case "deer": hy = 19 + bob; hx = 13; hw = 8.5; hh = 7.5
            case "raccoon": hy = 27 + bob; hx = 13
            default: break
            }
            // Tail.
            let tx = hind + 5
            switch name {
            case "cat":  // Held high, tip swaying.
                chain((0..<10).map { let d = Double($0); return (tx + 1 + sin(d * 0.35) * 3 + wave(-d * 0.05) * d * 0.22, by - 1 - d * 1.9, 1.9) }, k.fur)
                chain([(tx + 1 + sin(3.1) * 3 + wave(-0.45) * 2, by - 17.5, 1.8)], k.light, line: false, over: furs)
            case "dog":  // Wags twice a stride.
                chain((0..<6).map { let d = Double($0); return (tx - 1 + d * 0.9 + wave(0, 2) * d * 0.5, by - 3 - d * 1.9, 2.5 - d * 0.1) }, k.fur)
                chain([(tx + 3.8 + wave(0, 2) * 2.6, by - 13, 1.6)], k.light, line: false, over: furs)
            case "leopard":  // Long and low, curling up at the end.
                chain((0..<12).map { let d = Double($0); return (min(49, tx - 1 + d * 0.8), by - 1 + sin(d * 0.5) * 3 - max(0, d - 6) * 2.4 + wave(-d * 0.04) * d * 0.12, 1.7) }, k.fur)
                chain([(49, by - 15, 2.2)], dark)
            case "raccoon":  // A ringed brush.
                let brush = (0..<7).map { i -> (x: Double, y: Double, r: Double) in
                    let d = Double(i); return (tx - 2 + d * 1.5, by - d * 1.7 + wave(-d * 0.06) * d * 0.25, 3.4 - abs(d - 3) * 0.25) }
                chain(brush, k.fur)
                for i in [1, 3, 5] { chain([(brush[i].x, brush[i].y, 1.0), (brush[i].x - 1.6, brush[i].y - 1.6, 1.0), (brush[i].x + 1.6, brush[i].y + 1.6, 1.0)], k.limb, line: false, over: [k.fur]) }
            case "deer": oval(tx - 1, by - 4 - max(0, wave()) * 2, 2, 2.8, k.light)
            default: oval(tx + 1, by - 4, 2.4, 2.4, name == "bear" ? k.shade : k.light)
            }
            leg(3, front + 3, by + 1, half, far, paw: name == "dog" || name == "cat" ? k.light : far)
            leg(2, hind - 3, by + 1, half, far, paw: name == "dog" || name == "cat" ? k.light : far)
            if tall { chain((0..<6).map { let d = Double($0); return (22 - d * 1.4, by - 2 - d * 1.5, 3.4) }, k.fur) }
            // Body, with shoulders that roll as the big cats' and bears' do.
            let mx = (front + hind) / 2, long = low ? 14.5 : big ? 14.5 : 12.5, deep = big ? 9.5 : low ? 6.3 : name == "raccoon" ? 8 : tall ? 6 : 6.8
            if name == "bear" || low {
                shape(k.fur, shade: k.shade) { a, b in
                    let u: Double = (a - mx) / long, v: Double = (b - by) / deep
                    let p: Double = (a - front - 1) / (low ? 4.5 : 7), q: Double = (b - by + (low ? 4.5 : 6.5) + wave(0.3, 2) * 0.9) / (low ? 3.5 : 5)
                    return u * u + v * v <= 1 || p * p + q * q <= 1
                }
            } else { oval(mx, by, long, deep, k.fur, shade: k.shade, power: 2.3) }
            if name == "panda" { shape(k.limb, line: false, over: furs) { a, _ in a >= front - 4 && a <= front + 5 } }
            else if name != "bear" { oval(mx + 1, by + deep - 1, long - 5, 2.2, k.light, line: false, over: furs) }
            if low { for (x, y) in [(27, -3), (31, -1), (35, -4), (39, -2), (43, -1), (33, 3), (29, 2), (24, 1), (39, 2)] { box(x, Int(by.rounded()) + y, 2, 2, dark) } }
            if tall { for (x, y) in [(28, -3), (33, -4), (31, -1), (37, -2)] { box(x, Int(by.rounded()) + y, 2, 1, k.light) } }
            if name == "cat" { for x in [28, 32, 36] { box(x, Int((by - deep).rounded()) + 1, 2, 3, 0xC26843) } }
            leg(0, hind, by + 2, half, limb, paw: paw); leg(1, front, by + 2, half, limb, paw: paw)
        }
        walkingHead(name, k, hx, hy, hw, hh, pose, wave)
    }

    private mutating func walkingHead(_ name: String, _ k: Look, _ hx: Double, _ hy: Double, _ hw: Double, _ hh: Double, _ pose: Pose, _ wave: (Double, Double) -> Double) {
        let furs = [k.fur, k.shade], sides = [-1.0, 1.0], f = hx - 3, dark = 0x7A4524
        switch name {
        case "cat", "raccoon":
            for s in sides {
                spike(hx + s * 7, hy - (name == "cat" ? 15 : 13), hx + s * 7 - (s < 0 ? 2.5 : 4), hx + s * 7 + (s < 0 ? 4 : 2.5), hy - 5, k.fur)
                spike(hx + s * 6.8, hy - 11, hx + s * 6.8 - 1, hx + s * 6.8 + 1, hy - 6, name == "cat" ? 0xF7AFA3 : k.limb, line: false)
            }
        case "bear", "panda", "leopard":
            for s in sides {
                oval(hx + s * 7.5, hy - 7.5, 3.3, 3.3, name == "panda" ? k.limb : k.fur)
                if name != "panda" { oval(hx + s * 7.5, hy - 7, 1.5, 1.5, name == "bear" ? k.light : dark, line: false) }
            }
        case "otter": for s in sides { oval(hx + s * 8, hy - 5, 2, 2, k.shade) }
        case "owl": for s in sides { spike(hx + s * 9.5, hy - 13, hx + s * 9.5 - (s < 0 ? 1 : 6), hx + s * 9.5 + (s < 0 ? 6 : 1), hy - 4, k.shade) }
        case "deer":
            for s in sides {
                shape(0x8A5E3C) { a, b in
                    let y: Double = b - hy + 14, out: Double = (a - hx - s * 4) * s
                    if y >= 0 && y <= 8 && abs(out - (8 - y) * 0.3) <= 0.8 { return true }
                    return (abs(y - 4) <= 0.5 && out >= 1 && out <= 4) || (abs(out - 4) <= 0.5 && y >= 2 && y <= 4)
                }
                oval(hx + s * 9.5, hy - 4 + wave(0.25, 1) * 0.6, 3.2, 1.8, k.fur)
            }
        case "chick": oval(hx + 1, hy - 9.5, 1.3, 2.6, k.fur); oval(hx + 4, hy - 9, 1.2, 2, k.fur)
        default: break
        }
        if name == "dog" { oval(hx - 9, hy, 2.4, 5.5, 0x82492A) }
        oval(hx, hy, hw, hh, k.fur, shade: k.shade, power: 2.4)

        switch name {
        case "cat":
            for (x, h) in [(-4, 2), (0, 4), (4, 2)] { box(Int(f + 1) + x, Int(hy - hh + 1), 2, h, 0xC26843) }
            oval(f, hy + 4.5, 4.5, 3, k.light, line: false, over: furs)
        case "dog":
            shape(k.light, line: false, over: furs) { a, b in abs(a - f) <= 1.2 + max(0, b - hy + 6) * 0.25 }
            oval(f, hy + 4.5, 5.5, 4, k.light, line: false, over: furs)
            // The near ear flops with every bounce.
            let flop = max(0, wave(0.15, 2)) * 3
            oval(hx + 8.5 + flop * 0.5, hy + 0.5 - flop, 2.8 + flop * 0.3, 6 - flop * 0.4, 0x9C5F33, shade: 0x82492A)
        case "bear": oval(f - 0.5, hy + 3.8, 4.8, 3.6, k.light, line: false, over: furs)
        case "panda": for s in sides { oval(f + s * 5 + (s < 0 ? 0.5 : 0), hy + 0.3, 3.3, 4, k.limb, line: false, over: furs) }
        case "chick": oval(f, hy + 4, 7, 4, k.light, line: false, over: furs)
        case "otter", "deer": oval(f - 0.5, hy + 4.5, name == "deer" ? 4.5 : 7, 3.8, k.light, line: false, over: furs)
        case "owl": for s in sides { oval(f + 1 + s * 4.8, hy, 5, 5.6, k.light, line: false, over: furs) }
        case "seal": for s in sides { oval(f + s * 2.2, hy + 4, 3, 2.6, k.light, line: false, over: furs) }
        case "leopard":
            oval(f, hy + 4.2, 5.5, 3, k.light, line: false, over: furs)
            for (x, y) in [(-5, -7), (-1, -6), (3, -7), (7, -4), (8, 0), (7, 4), (1, -4)] {
                shape(dark, line: false, over: furs) { a, b in a >= (hx + Double(x)).rounded() && a < (hx + Double(x)).rounded() + 2 && b >= (hy + Double(y)).rounded() && b < (hy + Double(y)).rounded() + 2 }
            }
        case "raccoon":
            oval(f, hy - 0.5, 9, 6, k.light, line: false, over: furs)
            for s in sides { oval(f + s * 5.2, hy, 4.4, 3.6, k.limb, line: false, over: furs + [k.light]) }
            oval(f, hy + 4.5, 4, 3, k.light, line: false, over: furs + [k.light, k.limb])
        default: break
        }

        // Eyes: the far one is a little narrower.
        let onDark = name == "panda" || name == "raccoon", line = onDark ? 0xFFFFFF : ink, c0 = name == "owl" ? f + 1 : f
        for s in sides {
            let w = s < 0 ? 2 : 3, x = Int((c0 + s * (name == "owl" ? 4.8 : 5) - Double(w - 1) / 2).rounded()), y = Int((hy - 2).rounded())
            if pose.mood == "error" { for i in 0..<3 { set(x + i, y + i + 1, line); set(x + 2 - i, y + i + 1, line) } }
            else if pose.mood == "done" { box(x, y + 1, w, 1, line); set(x - 1, y + 2, line); set(x + w, y + 2, line) }
            else if pose.blink { box(x, y + 2, w, 1, line) }
            else {
                if name == "owl" { oval(Double(x) + Double(w - 1) / 2, Double(y) + 1.5, 3.2, 3.2, 0xF7B733) }
                if onDark {
                    box(x, y, w, 4, 0xFFFFFF); box(x, y + 1, w - 1, 3, 0x17131C)
                } else {
                    box(x, y, grain == 2 ? 2 : w, 4, 0x2E1A16)
                    if grain == 1 { box(x, y + 1, 1, s < 0 ? 1 : 2, 0xFFFFFF) }
                }
            }
        }
        let nx = Int((f - 1).rounded()), ny = Int((hy + 2).rounded())
        switch name {
        case "cat" where grain == 2: box(nx, ny + 2, 2, 2, ink)
        case "chick": spike(f, hy + 1.5, f - 3, f + 3, hy + 4, 0xF08A34)
        case "owl": oval(c0, hy + 4, 1.3, 1.6, 0xF08A34)
        default:
            box(nx - 1, ny, 4, 1, 0x2E2A33); box(nx, ny + 1, 2, 1, 0x2E2A33)
            if name == "dog" { box(nx, ny + 3, 2, 3 + (wave(0, 2) > 0 ? 1 : 0), 0xEE8A86) }
            else { box(nx - 1, ny + 3, 1, 1, ink); box(nx + 2, ny + 3, 1, 1, ink); box(nx, ny + 2, 2, 1, ink) }
        }
        if name != "owl" && name != "raccoon" { oval(f + 8.3, hy + 3, 1.3, 0.8, 0xF59C93, line: false, over: furs + [k.light]) }
    }
}

final class PetView: NSView {
    /// How big the pet is. The bubble stays readable at one size.
    var scale: CGFloat = 1
    var unit: CGFloat { 4 * scale }
    static let bubbleWidths: ClosedRange<CGFloat> = 226...310
    /// Where the 26 x 24 pixel stage for the pet sits in the window, with room for the bubble
    /// above or below, and to either side at the edge of the screen.
    var stage: NSRect {
        let w = 104 * scale
        return NSRect(x: max(0, Self.bubbleWidths.upperBound + 12 - w) + 2, y: 136, width: w, height: 96 * scale)
    }
    var size: NSSize { NSSize(width: stage.maxX + stage.minX, height: stage.maxY + 140) }

    var sessions: [Session] = []
    var frameNo = 0
    var showBubble = true
    var kind = "classic"
    var portrait = false  // Just the animal, for the menu.
    var walking = false, facingRight = false, phase = 0
    var roomAbove: CGFloat = 1000  // Between the stage and the top of the screen.
    var visibleX: ClosedRange<CGFloat> = 0...10000
    var onClick: () -> Void = {}
    var onMoved: () -> Void = {}
    var makeMenu: () -> NSMenu = { NSMenu() }
    var held: Bool { dragStart != nil }
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var dragged = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var mood: String {
        if portrait { return "portrait" }
        guard let s = sessions.first else { return "idle" }
        return s.state == "compacting" ? "thinking" : s.state
    }

    private func px(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1, _ c: NSColor) {
        c.setFill()
        let u = unit
        NSRect(x: stage.minX + CGFloat(x) * u, y: stage.minY + CGFloat(y) * u,
               width: CGFloat(w) * u, height: CGFloat(h) * u).fill()
    }

    private func px(_ x: Int, _ y: Int, _ c: NSColor) { px(x, y, 1, 1, c) }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.shouldAntialias = false
        NSGraphicsContext.saveGraphicsState()
        if facingRight {
            let flip = NSAffineTransform()
            flip.translateX(by: stage.midX * 2, yBy: 0); flip.scaleX(by: -1, yBy: 1)
            flip.concat()
        }
        if kind == "classic" && !walking { drawCat() } else { drawAnimal() }
        NSGraphicsContext.restoreGraphicsState()
        if !walking { drawSigns() }
        NSGraphicsContext.current?.shouldAntialias = true
        if showBubble && !sessions.isEmpty { drawBubble() }
    }

    private func drawCat() {
        let f = frameNo, m = mood
        var ox = 3, oy = 5
        if m == "done" && f % 12 < 3 { oy -= 2 }
        if m == "waiting" && f % 8 < 2 { oy -= 1 }
        if m == "error" { ox += f % 16 == 0 ? 1 : 0 }

        // Tail, behind the body.
        let up = f / (m == "idle" ? 12 : 4) % 2 == 0
        px(ox + 15, oy + 14, 4, 3, dark)
        px(ox + 18, oy + (up ? 9 : 11), 3, up ? 7 : 5, dark)
        px(ox + 15, oy + 15, 4, 1, coral)
        px(ox + 19, oy + (up ? 10 : 12), 1, up ? 5 : 3, coral)
        px(ox + 19, oy + (up ? 10 : 12), 1, 1, cream)

        for (y, row) in cat.enumerated() {
            for (x, ch) in row.enumerated() { if let c = palette[ch] { px(ox + x, oy + y, c) } }
        }

        // Eyes.
        let blink = f % 32 == 0
        for (i, x) in [4, 12].enumerated() {
            switch m {
            case "idle":
                px(ox + x, oy + 8, 2, 1, dark)
            case "done":
                px(ox + x - 1, oy + 8, 1, 1, dark); px(ox + x, oy + 7, 2, 1, dark); px(ox + x + 2, oy + 8, 1, 1, dark)
            case "error":
                for (dx, dy) in [(0, 0), (2, 0), (1, 1), (0, 2), (2, 2)] { px(ox + x - (i == 0 ? 1 : 0) + dx, oy + 6 + dy, dark) }
            case _ where blink:
                px(ox + x, oy + 8, 2, 1, dark)
            case "thinking":
                px(ox + x, oy + 6, 2, 2, dark); px(ox + x + 1, oy + 6, white)
            case "working":
                px(ox + x, oy + 7, 2, 2, dark); px(ox + x, oy + 7, white)
            default:
                px(ox + x, oy + 6, 2, 3, dark); px(ox + x, oy + 6, white)
            }
        }

        if m == "working" { drawLaptop(ox, oy, paw: cream) }
        if m == "waiting" { drawWave(ox, oy, coral, paw: cream) }
    }

    private func drawAnimal() {
        let f = frameNo, m = mood
        var pose = Pose(mood: m, step: walking ? phase : -1, blink: f % 32 == 0)
        switch m {
        case "working": pose.beat = f / 2 % 2 == 0
        case "waiting": pose.beat = f / 3 % 2 == 0
        case "done": pose.beat = f / 4 % 2 == 0
        default: pose.beat = f / (m == "idle" ? 12 : 4) % 2 == 0
        }
        if walking { pose.beat = false }  // The stride says it all.
        var at = stage
        if !walking {
            if m == "done" && f % 12 < 3 { at.origin.y -= unit }
            if m == "error" && f % 16 == 0 { at.origin.x += unit / 2 }
        }
        Animal.image(kind, pose).draw(in: at, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                                      hints: [.interpolation: NSImageInterpolation.none.rawValue])
    }

    /// The small signs around the pet. Never mirrored, so the Z stays a Z.
    private func drawSigns() {
        let f = frameNo, classic = kind == "classic"
        switch mood {
        case "thinking":
            for i in 0..<(f / 4 % 4) { px(10 + i * 2, classic ? 3 : 1, blue) }
        case "waiting":
            let y = classic ? (f % 8 < 2 ? 0 : 1) : 0
            px(classic ? 11 : 12, y, 2, 3, amber); px(classic ? 11 : 12, y + 4, 2, 1, amber)
        case "done":
            let oy = f % 12 < 3 ? 3 : 5
            for (i, p) in [(classic ? 2 : 1, oy + 1), (classic ? 22 : 24, oy), (12, oy - 2), (classic ? 23 : 24, oy + 6)].enumerated() where (f / 3 + i) % 3 != 0 {
                px(p.0, p.1, i % 2 == 0 ? amber : green)
            }
        case "error":
            let x = (classic ? 20 : 22) + (classic && f % 16 == 0 ? 1 : 0)
            px(x, 7, 1, 1, blue); px(x, 8, 2, 2, blue)
        case "idle":
            let z = f / 8 % 3
            if z > 0 { drawZ(classic ? 19 : 21, classic ? 4 : 5) }
            if z > 1 { drawZ(classic ? 24 : 22, 0) }
        default: break
        }
    }

    /// Laptop seen from behind, with paws tapping either side.
    private func drawLaptop(_ ox: Int, _ oy: Int, paw: NSColor) {
        let l = frameNo / 2 % 2
        px(ox + 3, oy + 13, 12, 6, steelDark)
        px(ox + 4, oy + 14, 10, 4, steel)
        px(ox + 8, oy + 15, 2, 2, white)
        px(ox + 1, oy + 18, 16, 1, steelDark)
        px(ox + 1, oy + 14 + l, 3, 3, dark); px(ox + 2, oy + 15 + l, 1, 1, paw)
        px(ox + 14, oy + 15 - l, 3, 3, dark); px(ox + 15, oy + 16 - l, 1, 1, paw)
    }

    private func drawWave(_ ox: Int, _ oy: Int, _ arm: NSColor, paw: NSColor) {
        let w = frameNo / 3 % 2
        px(ox - 2, oy + 7 + w, 4, 7 - w, dark)
        px(ox - 1, oy + 8 + w, 2, 6 - w, arm)
        px(ox - 1, oy + 8 + w, 2, 1, paw)
    }

    private func drawZ(_ x: Int, _ y: Int) {
        px(x, y, 4, 1, blue); px(x + 2, y + 1, blue); px(x + 1, y + 2, blue); px(x, y + 3, 4, 1, blue)
    }

    private func drawBubble() {
        let shown = Array(sessions.prefix(4)), extra = sessions.count - shown.count
        let now = Date().timeIntervalSince1970
        let title = NSFont.systemFont(ofSize: 12, weight: .semibold), small = NSFont.systemFont(ofSize: 11)
        let line = NSMutableParagraphStyle(); line.lineBreakMode = .byTruncatingMiddle
        let ink = rgb(0x2E2420), faint = rgb(0x75665F)

        // Wide enough for the longest folder name, within limits. It allows for the longest state and time,
        // so that the bubble keeps its width while those change.
        let name = shown.map { ($0.project as NSString).size(withAttributes: [.font: small]).width }.max() ?? 0
        let rowH: CGFloat = 25
        let width = min(max(ceil(name) + 172, Self.bubbleWidths.lowerBound), Self.bubbleWidths.upperBound)
        let height = CGFloat(shown.count) * rowH + 10 + (extra > 0 ? 15 : 0)
        let mid = stage.midX
        let lo = visibleX.lowerBound + 6, hi = max(lo, visibleX.upperBound - width - 6)
        var box = NSRect(x: min(max(mid - width / 2, lo), hi), y: stage.minY - height - 6, width: width, height: height)
        let below = roomAbove < height + 8
        if below { box.origin.y = stage.maxY + 8 }

        let path = NSBezierPath(roundedRect: box, xRadius: 11, yRadius: 11)
        let root = below ? box.minY + 1 : box.maxY - 1, tip = below ? box.minY - 6 : box.maxY + 6
        path.move(to: NSPoint(x: mid - 6, y: root))
        path.line(to: NSPoint(x: mid, y: tip))
        path.line(to: NSPoint(x: mid + 6, y: root))
        rgb(0xFFFAF4).setFill(); path.fill()
        let edge = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
        rgb(0xD9C3B2).setStroke(); edge.stroke()

        for (i, s) in shown.enumerated() {
            let y = box.minY + 5 + CGFloat(i) * rowH
            (s.state == "waiting" ? amber : s.state == "error" ? red : s.state == "done" ? green : blue).setFill()
            NSBezierPath(ovalIn: NSRect(x: box.minX + 11, y: y + 9, width: 8, height: 8)).fill()
            let label = s.label as NSString
            let la: [NSAttributedString.Key: Any] = [.font: title, .foregroundColor: ink]
            let lw = ceil(label.size(withAttributes: la).width)
            label.draw(at: NSPoint(x: box.minX + 26, y: y + 5), withAttributes: la)
            let end = s.active || s.state == "waiting" ? now : s.updated
            let secs = max(0, Int(end - s.turnStart))
            let (h, m, sec) = (secs / 3600, secs / 60 % 60, secs % 60)
            let time = (secs < 60 ? tr("\(sec)秒", "\(sec)s") : secs < 3600 ? tr("\(m)分\(sec)秒", "\(m)m \(sec)s") : tr("\(h)時\(m)分", "\(h)h \(m)m")) as NSString
            let ta: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: faint, .paragraphStyle: line]
            let tw = ceil(time.size(withAttributes: ta).width)
            time.draw(at: NSPoint(x: box.maxX - 11 - tw, y: y + 6), withAttributes: ta)
            let px0 = box.minX + 26 + lw + 8
            (s.project as NSString).draw(in: NSRect(x: px0, y: y + 6, width: box.maxX - 11 - tw - 8 - px0, height: 16), withAttributes: ta)
        }
        if extra > 0 {
            (tr("還有 \(extra) 個工作階段", "\(extra) more session\(extra == 1 ? "" : "s")") as NSString).draw(at: NSPoint(x: box.minX + 26, y: box.maxY - 19),
                withAttributes: [.font: small, .foregroundColor: faint])
        }
    }

    // Drag to move, click to open Claude, right-click for the menu.
    override func mouseDown(with event: NSEvent) {
        guard let w = window else { return }
        dragStart = (NSEvent.mouseLocation, w.frame.origin); dragged = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let d = dragStart else { return }
        let p = NSEvent.mouseLocation, dx = p.x - d.mouse.x, dy = p.y - d.mouse.y
        if abs(dx) + abs(dy) > 3 { dragged = true }
        if dragged { window?.setFrameOrigin(NSPoint(x: d.origin.x + dx, y: d.origin.y + dy)) }
    }
    override func mouseUp(with event: NSEvent) {
        if dragged { onMoved() } else if dragStart != nil { onClick() }
        dragStart = nil
    }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }
}

// MARK: - App

/// macOS keeps ordinary windows below the menu bar. This one is mostly empty space, so it may stick out.
final class FreePanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let view = PetView(frame: .zero)
    var panel: NSPanel!
    var timer, walk: Timer?
    var roam = true
    var goal: NSPoint?
    var restUntil = Date().addingTimeInterval(4)
    let prefs = UserDefaults.standard

    func applicationDidFinishLaunching(_ note: Notification) {
        // The hooks point at this app, so it has to live somewhere permanent (not Downloads, a disk image,
        // or the random folder macOS runs downloaded apps from).
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard ["/Applications/", home + "/Applications/"].contains(where: Bundle.main.bundlePath.hasPrefix) else {
            say(tr("請先把桌邊小動物搬進「應用程式」", "Move CritterCue to Applications first"),
                tr("把 CritterCue 拖進「應用程式」資料夾，再從那裡打開。", "Drag CritterCue into the Applications folder and open it from there."))
            NSApp.terminate(nil)
            return
        }
        if !Legacy.apps.isEmpty && !replaceOldVersion() { return NSApp.terminate(nil) }
        if let z = prefs.object(forKey: "scale") as? Double, sizes.contains(where: { $0.1 == z }) { view.scale = z }
        view.setFrameSize(view.size)
        panel = FreePanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view

        view.showBubble = prefs.object(forKey: "bubble") as? Bool ?? true
        roam = prefs.object(forKey: "roam") as? Bool ?? true
        if let k = prefs.string(forKey: "pet"), kinds.contains(where: { $0.0 == k }) { view.kind = k }
        view.onClick = { [weak self] in self?.openClaude() }
        view.onMoved = { [weak self] in self?.settle(save: true); self?.rest(15) }
        view.makeMenu = { [weak self] in self?.menu() ?? NSMenu() }

        if let x = prefs.object(forKey: "x") as? Double, let y = prefs.object(forKey: "y") as? Double {
            panel.setFrameOrigin(origin(petAt: NSPoint(x: x + 88, y: y + 4)))  // Saved as version 1 did: the corner of its window.
        } else if let v = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(origin(petAt: NSPoint(x: v.maxX - view.stage.width - 24, y: v.minY + 16)))
        }
        settle(save: false)
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.settle(save: false)
        }
        tick()
        let t = Timer(timeInterval: 0.125, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.03
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if !Hooks.connected && !prefs.bool(forKey: "asked") {
            prefs.set(true, forKey: "asked")
            DispatchQueue.main.async { self.offerToConnect() }
        }
    }

    @discardableResult
    func say(_ title: String, _ text: String, _ buttons: [String] = [tr("好", "OK")]) -> Bool {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        buttons.forEach { a.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    /// False if the user would rather keep the old version for now.
    func replaceOldVersion() -> Bool {
        guard say(tr("ClaudePet 改名為「桌邊小動物」了", "ClaudePet is now CritterCue"), tr("""
            這台電腦上還有改名前的 ClaudePet。要換成新版 CritterCue 嗎？

            你選的寵物、大小和 Claude Code 連接都會沿用，舊版會移到垃圾桶。如果你開過「登入時自動啟動」，請在新版重新勾選。
            """, """
            This Mac still has ClaudePet, the version with the old name. Replace it with CritterCue?

            Your pet, its size and the connection to Claude Code are kept, and the old version moves to the Trash. If you had turned on Open at Login, turn it on again in CritterCue.
            """), [tr("換成新版", "Replace"), tr("先不要", "Not Now")]) else { return false }
        do {
            let left = try Legacy.takeOver(from: prefs.persistentDomain(forName: Legacy.id) ?? [:], to: prefs, store: store)
            if !left.isEmpty { say(tr("請手動刪除舊版", "Please delete the old version"),
                                  tr("舊版的 ClaudePet 沒辦法自動移到垃圾桶，請自己刪除：", "ClaudePet could not be moved to the Trash. Please delete it yourself:") + "\n" + left.map(\.path).joined(separator: "\n")) }
        } catch { say(tr("無法更改 Claude 的設定", "Claude’s settings could not be changed"), error.localizedDescription) }
        return true
    }

    func offerToConnect() {
        let ok = say(tr("要讓桌邊小動物知道 Claude Code 的進度嗎？", "Let your pet follow Claude Code?"), tr("""
            CritterCue 會在 Claude Code 的設定檔加入 hooks，讓它在開始工作、需要你回覆和完成時通知小動物。原本的設定會先備份。

            CritterCue 只在這台電腦記錄狀態、工具名稱和資料夾名稱，不會儲存對話內容，也不會連網。

            之後可以在小動物身上按右鍵取消連接。
            """, """
            CritterCue adds hooks to Claude Code’s settings file, so that Claude Code tells your pet when it starts working, needs you or finishes. Your current settings are backed up first.

            Only the state, tool name and folder name are recorded, on this Mac. Conversations are never stored, and the app never goes online.

            To disconnect later, right-click your pet.
            """), [tr("連接", "Connect"), tr("先不要", "Not Now")])
        if ok { connect(true) }
    }

    func connect(_ on: Bool) {
        do {
            try Hooks.set(on)
            if on { say(tr("連接好了！", "Connected"), tr("已經開著的 Claude Code 工作階段，可能要重新開始才會有反應。", "Claude Code sessions that are already open may need to be restarted before your pet reacts.")) }
        } catch { say(tr("無法更改 Claude 的設定", "Claude’s settings could not be changed"), error.localizedDescription) }
    }

    @objc func toggleConnect() {
        if !Hooks.connected { offerToConnect() }
        else if say(tr("要取消連接嗎？", "Disconnect from Claude Code?"),
                    tr("CritterCue 會移除加進 Claude Code 設定的 hooks，之後就不會再顯示進度。刪除 App 前，請先做這一步。", "CritterCue removes its hooks from Claude Code’s settings, and your pet stops showing progress. Do this before you delete the app."),
                    [tr("取消連接", "Disconnect"), tr("保留", "Keep")]) { connect(false) }
    }

    func tick() {
        view.frameNo += 1
        let f = view.frameNo
        if f % 4 == 1 { view.sessions = store.load() }
        // Asleep: redraw only when the picture can change.
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if still { if f % 4 == 1 { view.frameNo = f; view.needsDisplay = true } }
        else if view.mood != "idle" || f % 4 == 1 { view.needsDisplay = true }
        if goal == nil && !still && Date() >= restUntil && free { setOff() }
    }

    // MARK: Walking

    /// Whether the pet may wander: not while it needs an answer, is being used, or has only just finished.
    var free: Bool {
        guard roam, !view.held, NSApp.modalWindow == nil, RunLoop.current.currentMode != .eventTracking, view.mood != "waiting" else { return false }
        if ["done", "error"].contains(view.mood), let s = view.sessions.first, Date().timeIntervalSince1970 - s.updated < 20 { return false }
        return !pet.contains(NSEvent.mouseLocation)  // Holds still to be clicked.
    }

    /// The pet itself, without the empty space in its window.
    var pet: NSRect {
        let st = view.stage, o = panel.frame.origin
        return NSRect(x: o.x + st.minX, y: o.y + view.size.height - st.maxY, width: st.width, height: st.height)
    }
    /// The window origin that puts the bottom left corner of the pet at `p`.
    func origin(petAt p: NSPoint) -> NSPoint {
        NSPoint(x: p.x - view.stage.minX, y: p.y - view.size.height + view.stage.maxY)
    }

    /// Window origins that keep the whole pet on its screen.
    func range() -> NSRect? {
        let st = view.stage, h = view.size.height, center = NSPoint(x: pet.midX, y: pet.midY)
        guard let v = (NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main)?.visibleFrame else { return nil }
        return NSRect(x: v.minX - st.minX, y: v.minY - h + st.maxY, width: max(0, v.width - st.width), height: max(0, v.height - st.height))
    }

    func rest(_ seconds: Double) {
        walk?.invalidate(); walk = nil
        goal = nil
        restUntil = Date().addingTimeInterval(seconds)
        view.walking = false
        view.needsDisplay = true
    }

    func setOff() {
        guard let r = range() else { return }
        let g = Gait.of(view.kind), o = panel.frame.origin
        // Anywhere on the screen, but not a step away, and no steeper than this animal climbs.
        let spots = (0..<12).map { _ -> NSPoint in
            let x = CGFloat.random(in: r.minX...r.maxX), y = CGFloat.random(in: r.minY...r.maxY), steep = abs(x - o.x) * g.climbs
            return NSPoint(x: x, y: min(max(y, o.y - steep), o.y + steep))
        }
        let to = spots.first { hypot($0.x - o.x, $0.y - o.y) > 200 } ?? spots[0]
        goal = to
        view.facingRight = to.x > o.x
        view.walking = true
        let start = Date()
        var at = o  // Kept here because the system rounds window positions, which would swallow small steps.
        var last = start, covered = 0.0, look = start.addingTimeInterval(.random(in: 3...9)), lookUntil = start
        let t = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            guard let self, let goal = self.goal else { return }
            guard self.free else { return self.rest(3) }
            let now = Date(), dt = min(now.timeIntervalSince(last), 0.1), size = Double(self.view.scale)
            last = now
            // Now and then it stops to look around. Not in mid-air.
            if now >= look && self.view.kind != "owl" {
                lookUntil = now.addingTimeInterval(.random(in: 0.8...2)); look = lookUntil.addingTimeInterval(.random(in: 4...10))
            }
            if now < lookUntil { return }
            let dx = goal.x - at.x, dy = goal.y - at.y, far = hypot(dx, dy)
            // Eases in and out, and pushes along with the legs.
            let push = pow(sin(covered / g.stride * .pi), 2) * 2, surge = g.surge * 0.85
            let ease = min(1, 0.25 + now.timeIntervalSince(start) * 1.5, 0.3 + far / (40 * size))
            let step = g.speed * size * (1 - surge + surge * push) * ease * dt
            covered += step / size
            let phase = Int(covered / g.stride * Double(Animal.phases)) % Animal.phases
            if phase != self.view.phase { self.view.phase = phase; self.view.needsDisplay = true }
            if far <= max(step, 0.5) {
                self.panel.setFrameOrigin(goal)
                self.settle(save: true)
                self.rest(.random(in: g.rest))
            } else {
                at = NSPoint(x: at.x + dx / far * step, y: at.y + dy / far * step)
                self.panel.setFrameOrigin(at)
                self.settle(save: false)
                let now = self.panel.frame.origin
                if hypot(now.x - at.x, now.y - at.y) > 3 { self.rest(5) }  // Blocked, for example by a change of screens.
            }
        }
        RunLoop.main.add(t, forMode: .common)
        walk = t
    }

    /// Keeps the pet itself on a screen, and tells the view how much room the bubble has.
    func settle(save: Bool) {
        guard let r = range() else { return }
        var o = panel.frame.origin
        let st = view.stage
        o.x = min(max(o.x, r.minX), r.maxX)
        o.y = min(max(o.y, r.minY), r.maxY)
        if o != panel.frame.origin { panel.setFrameOrigin(o) }
        let side = max(0, r.minX + st.minX - o.x)...min(view.size.width, r.maxX + st.maxX - o.x), above = min(r.maxY - o.y, 150)  // The bubble needs no more, so moving lower down redraws nothing.
        if side != view.visibleX || above != view.roomAbove {
            view.visibleX = side; view.roomAbove = above
            if view.showBubble && !view.sessions.isEmpty { view.needsDisplay = true }
        }
        if save { prefs.set(Double(pet.minX) - 88, forKey: "x"); prefs.set(Double(pet.minY) - 4, forKey: "y"); view.needsDisplay = true }
    }

    @objc func openClaude() {
        store.acknowledge(view.sessions)
        view.sessions = store.load()
        view.needsDisplay = true
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func menu() -> NSMenu {
        let m = NSMenu()
        func add(_ t: String, _ a: Selector, _ on: Bool = false) {
            let i = m.addItem(withTitle: t, action: a, keyEquivalent: "")
            i.target = self; i.state = on ? .on : .off
        }
        add(tr("打開 Claude", "Open Claude"), #selector(openClaude))
        add(tr("顯示進度泡泡", "Show Progress Bubble"), #selector(toggleBubble), view.showBubble)
        m.addItem(withTitle: tr("選擇寵物", "Choose a Pet"), action: nil, keyEquivalent: "").submenu = kindMenu()
        m.addItem(withTitle: tr("寵物大小", "Pet Size"), action: nil, keyEquivalent: "").submenu = sizeMenu()
        add(tr("自動走動", "Wander Around"), #selector(toggleRoam), roam)
        add(tr("登入時自動啟動", "Open at Login"), #selector(toggleLogin), SMAppService.mainApp.status == .enabled)
        m.addItem(withTitle: "語言 / Language", action: nil, keyEquivalent: "").submenu = languageMenu()
        m.addItem(.separator())
        add(tr("連接 Claude Code", "Connect to Claude Code"), #selector(toggleConnect), Hooks.connected)
        add(tr("結束寵物", "Quit CritterCue"), #selector(quit))
        return m
    }
    func kindMenu() -> NSMenu {
        let m = NSMenu()
        for (key, zh, en) in kinds {
            let i = m.addItem(withTitle: tr(zh, en), action: #selector(pickKind(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = key; i.state = key == view.kind ? .on : .off
            i.image = portrait(key, scale: 0.25)
        }
        return m
    }
    @objc func pickKind(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        view.kind = key; prefs.set(key, forKey: "pet")
        rest(2)
    }
    var sizes: [(String, Double)] {
        [(tr("小", "Small"), 0.75), (tr("中", "Medium"), 1), (tr("大", "Large"), 1.5), (tr("特大", "Extra Large"), 2)]
    }
    func languageMenu() -> NSMenu {
        let m = NSMenu()
        for l in Language.allCases {
            let i = m.addItem(withTitle: l.name, action: #selector(pickLanguage(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = l.rawValue; i.state = l == Language.current ? .on : .off
        }
        return m
    }
    @objc func pickLanguage(_ item: NSMenuItem) {
        guard let l = (item.representedObject as? String).flatMap(Language.init) else { return }
        Language.current = l
        view.needsDisplay = true
    }
    func sizeMenu() -> NSMenu {
        let m = NSMenu()
        for (name, z) in sizes {
            let i = m.addItem(withTitle: name, action: #selector(pickSize(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = z; i.state = Double(view.scale) == z ? .on : .off
        }
        return m
    }
    @objc func pickSize(_ item: NSMenuItem) {
        guard let z = item.representedObject as? Double else { return }
        prefs.set(z, forKey: "scale")
        resize(z)
    }
    /// Grows or shrinks the pet where it stands.
    func resize(_ z: Double) {
        rest(2)
        let was = pet
        view.scale = z
        panel.setFrame(NSRect(origin: origin(petAt: NSPoint(x: was.midX - view.stage.width / 2, y: was.minY)), size: view.size), display: false)
        settle(save: true)
    }
    @objc func toggleRoam() {
        roam.toggle(); prefs.set(roam, forKey: "roam")
        rest(1)
    }
    @objc func toggleBubble() {
        view.showBubble.toggle(); prefs.set(view.showBubble, forKey: "bubble"); view.needsDisplay = true
    }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            say(tr("無法變更登入項目", "The login item could not be changed"), error.localizedDescription)
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
}

/// One animal, awake, without signs.
func portrait(_ kind: String, scale: CGFloat) -> NSImage {
    let v = PetView(frame: .zero), st = v.stage
    v.setFrameSize(v.size)
    v.kind = kind; v.portrait = true; v.frameNo = 1
    return NSImage(size: NSSize(width: st.width * scale, height: st.height * scale), flipped: true) { _ in
        let t = NSAffineTransform()
        t.scale(by: scale); t.translateX(by: -st.minX, yBy: -st.minY)
        t.concat()
        v.draw(v.bounds)
        return true
    }
}

// `--render out.png [kind]` draws every mood side by side, for checking the artwork.
func renderSheet(to path: String, _ kind: String) {
    let now = Date().timeIntervalSince1970
    func s(_ st: String, _ tool: String = "", _ p: String = "my-project") -> Session {
        Session(id: st, state: st, tool: tool, project: p, updated: now, turnStart: now - 134)
    }
    let cases: [[Session]] = [[], [s("thinking")], [s("working", "Bash")], [s("waiting")], [s("done")], [s("error")],
        [s("waiting"), s("working", "Edit", "a-very-long-project-folder-name"), s("done"), s("thinking"), s("done")]]
    let sz = NSSize(width: 330, height: 236)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(sz.width) * 4, pixelsHigh: Int(sz.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    rgb(0x7D93A6).setFill(); NSRect(x: 0, y: 0, width: sz.width * 4, height: sz.height * 2).fill()
    for (i, c) in cases.enumerated() {
        let v = PetView(frame: NSRect(origin: .zero, size: sz)); v.sessions = c; v.frameNo = 21; v.kind = kind
        ctx.cgContext.saveGState()
        ctx.cgContext.translateBy(x: CGFloat(i % 4) * sz.width + sz.width / 2 - v.stage.midX, y: CGFloat(1 - i / 4) * sz.height + sz.height)
        ctx.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)
        v.draw(v.bounds)
        ctx.cgContext.restoreGState()
    }
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// `--icon out.png` draws the 1024 px app icon.
func renderIcon(to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    rgb(0xBFE0DA).setFill()
    NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185).fill()
    let u: CGFloat = 34, x0 = 512 - 9 * u, top = 512 + 9.5 * u
    func dot(_ x: Int, _ y: Int, _ c: NSColor) {
        c.setFill(); NSRect(x: x0 + CGFloat(x) * u, y: top - CGFloat(y + 1) * u, width: u, height: u).fill()
    }
    for (y, row) in cat.enumerated() { for (x, ch) in row.enumerated() { if let c = palette[ch] { dot(x, y, c) } } }
    for x in [4, 12] { for dx in 0...1 { for y in 6...8 { dot(x + dx, y, dx == 0 && y == 6 ? white : dark) } } }
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
if args.contains("--connect") || args.contains("--disconnect") {
    do { try Hooks.set(args.contains("--connect")); print("ok:", Hooks.settings.path) }
    catch { print(error.localizedDescription); exit(1) }
} else if let i = args.firstIndex(of: "--icon"), i + 1 < args.count {
    renderIcon(to: args[i + 1])
} else if args.contains("--status") {
    for s in Store().load() { print(s.state, s.label, s.project) }
} else if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    let kind = i + 2 < args.count ? args[i + 2] : "classic"
    guard kinds.contains(where: { $0.0 == kind }) else { print("unknown pet"); exit(1) }
    renderSheet(to: args[i + 1], kind)
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
