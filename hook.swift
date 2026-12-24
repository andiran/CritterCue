// Claude Code hook: reads the event JSON on stdin and records only the session's status.
// It never stores prompts, commands or file contents, prints nothing, and always exits 0.
import Foundation

let env = ProcessInfo.processInfo.environment
let dir = env["CRITTERCUE_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CritterCue/sessions")

guard let input = try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any],
      let event = input["hook_event_name"] as? String,
      let rawID = input["session_id"] as? String else { exit(0) }
let id = String(rawID.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(80))
guard !id.isEmpty else { exit(0) }

try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent(id + ".json")

// Parallel tool calls fire hooks at the same time, so serialize the read-modify-write.
let lock = open(dir.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
if lock >= 0 { flock(lock, LOCK_EX) }

if event == "SessionEnd" {
    try? FileManager.default.removeItem(at: file)
    exit(0)
}

var s = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
let now = Date().timeIntervalSince1970
let old = s["state"] as? String ?? "idle"
let tool = input["tool_name"] as? String ?? ""
let asksUser = tool == "AskUserQuestion" || tool == "ExitPlanMode"
var state = old

if input["agent_id"] is String {
    // A subagent only matters here when it needs the user; afterwards restore the main state.
    if event == "PermissionRequest", old != "waiting" {
        s["resume"] = old
        s["waitTool"] = tool
        state = "waiting"
    } else if old == "waiting", let resume = s["resume"] as? String,
              ["PostToolUse", "PostToolUseFailure", "PermissionDenied"].contains(event) {
        state = resume
    } else { exit(0) }
} else {
    switch event {
    case "SessionStart":
        // Also fires after compaction in the middle of a turn.
        if input["source"] as? String != "compact" { state = "idle" }
    case "UserPromptSubmit":
        state = "thinking"
        s["turnStart"] = now
    case "PreToolUse":
        state = asksUser ? "waiting" : "working"
        s["tool"] = tool
        s["waitTool"] = tool
    case "PermissionRequest":
        state = "waiting"
        s["waitTool"] = tool
    case "PostToolUse", "PostToolUseFailure":
        // Another parallel tool finishing does not answer the pending question.
        if old == "waiting", s["waitTool"] as? String != tool { exit(0) }
        state = "thinking"
    case "PostToolBatch", "PermissionDenied": state = "thinking"
    case "PreCompact":
        // /compact can be run while idle, so go back to whatever was happening before.
        if old != "compacting" { s["resume"] = old }
        state = "compacting"
    case "PostCompact": state = s["resume"] as? String ?? "idle"
    case "Stop": state = "done"
    case "StopFailure": state = "error"
    case "Interrupt": state = "idle"
    default: exit(0)
    }
}
if state != "waiting" && state != "compacting" { s["resume"] = nil }
if s["turnStart"] == nil { s["turnStart"] = now }

s["state"] = state
s["updated"] = now
if let cwd = input["cwd"] as? String {
    s["project"] = cwd.contains("/scratch-workspaces/") ? "無資料夾" : (cwd as NSString).lastPathComponent
}
if let pid = env["CLAUDE_PID"].flatMap({ Int($0) }) { s["pid"] = pid }
if let data = try? JSONSerialization.data(withJSONObject: s) { try? data.write(to: file, options: .atomic) }
