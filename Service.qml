import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model

// One instance per shell (the bar creates a widget per monitor). Finds every
// project matching the projectPath glob, watches their .sandcastle/logs for
// the newest run, reads its status.json and sends the notifications.
// Everything is event driven: inotifywait for files, waitpid for the runner
// process, and only cheap in-process timers.
Item {
  id: root

  // One inotifywait with restart and backoff. Emits `lost` when it died on
  // its own, so the service can look again which paths still exist.
  component Watcher: Item {
    id: w
    property var options: []
    property var paths: []
    property int failures: 0
    property bool stopping: false
    signal lineRead(string line)
    signal lost()

    function apply(nextOptions, nextPaths) {
      var same = Model.sameList(nextOptions, w.options) && Model.sameList(nextPaths, w.paths)
      w.options = nextOptions
      w.paths = nextPaths
      if (proc.running) {
        if (same) return
        w.stopping = true
        proc.running = false  // onExited starts it again
      } else {
        w.start()
      }
    }
    function start() {
      if (proc.running || w.paths.length === 0) return
      proc.command = ["inotifywait", "-m", "-q"].concat(w.options, ["--format", "%e|%w%f"], w.paths)
      proc.running = true
    }

    Process {
      id: proc
      stdout: SplitParser { onRead: function(line) { w.lineRead(line) } }
      onStarted: failureReset.restart()
      onExited: function(exitCode) {
        failureReset.stop()
        if (w.stopping) {
          w.stopping = false
          w.start()
        } else {
          w.failures++
          retry.restart()
        }
      }
    }
    // A watcher that stays up for a while has recovered; back off only on a loop.
    Timer { id: failureReset; interval: 30000; onTriggered: w.failures = 0 }
    Timer {
      id: retry
      interval: Math.min(60000, 1000 * Math.pow(2, Math.min(w.failures, 6)))
      onTriggered: w.lost()
    }
  }

  readonly property string pluginId: "ms007.omarchy-sandcastle-shell"

  // Injected by the shell.
  property var shell: null
  property string omarchyPath: Quickshell.env("OMARCHY_PATH") || "/usr/share/omarchy"

  readonly property string home: Quickshell.env("HOME")
  readonly property var settings: Model.layoutEntry(shell ? shell.barConfig : null, pluginId) || ({})
  // A glob ("~/Projects/*") or a single project directory.
  readonly property string projectGlob: Model.expandHome(settings.projectPath || "~/Projects/*", home)
  readonly property string globRoot: Model.globRoot(projectGlob)
  readonly property int stallWarnMinutes: Math.max(1, Number(settings.stallWarnMinutes) || 5)

  // Found by discover(): matching project dirs, their .sandcastle dirs and
  // their .sandcastle/logs dirs.
  property var projectDirs: []
  property var sandcastleDirs: []
  property var logsDirs: []

  // The newest run directory (absolute) across all projects, "" when there is none.
  property string runDir: ""
  readonly property string projectName: runDir === "" ? "" : Model.projectName(runDir)
  property var snapshot: null
  // Parsed JSON of a status.json in a format this widget doesn't know.
  property var foreignSnapshot: null
  property string formatError: ""
  property bool crashed: false
  property double lastOutputAt: 0
  property double now: Date.now()

  // The last snapshot notifications were worked out for. The first one after
  // the shell starts is only a baseline, so a restart repeats nothing.
  property var notifiedSnapshot: null
  property bool baselineTaken: false

  readonly property bool active: !crashed && (snapshot
    ? Model.claimsRunning(snapshot)
    : Model.claimsRunning(foreignSnapshot))
  readonly property int runnerPid: {
    var s = snapshot || foreignSnapshot
    return s && s.runner ? Number(s.runner.pid) || 0 : 0
  }
  readonly property string activeLogPath: snapshot && snapshot.active && snapshot.active.logPath
    ? String(snapshot.active.logPath) : ""
  readonly property string level: Model.iconLevel(snapshot, lastOutputAt, now, stallWarnMinutes)

  function log(msg) { console.log("sandcastle-shell: " + msg) }

  // Prints R|<glob root>, then P|, S|, L| lines per matching project. IFS is
  // a newline so the glob expands without splitting paths with spaces.
  readonly property string discoverScript: "IFS='\n'\n"
    + "[ -n \"$2\" ] && [ -d \"$2\" ] && printf 'R|%s\\n' \"$2\"\n"
    + "for p in $1; do\n"
    + "  [ -d \"$p\" ] || continue\n"
    + "  printf 'P|%s\\n' \"$p\"\n"
    + "  [ -d \"$p/.sandcastle\" ] && printf 'S|%s\\n' \"$p/.sandcastle\"\n"
    + "  [ -d \"$p/.sandcastle/logs\" ] && printf 'L|%s\\n' \"$p/.sandcastle/logs\"\n"
    + "done\n"
    + "exit 0\n"

  function discover() {
    if (root.projectGlob === "") return
    if (discoverProc.running) { discoverProc.again = true; return }
    discoverProc.command = ["sh", "-c", root.discoverScript, "sh", root.projectGlob, root.globRoot]
    discoverProc.running = true
  }

  function applyDiscovery(found) {
    root.projectDirs = found.projects
    root.sandcastleDirs = found.sandcastles
    if (!Model.sameList(found.logs, root.logsDirs)) root.log("watching " + (found.logs.join(", ") || "nothing"))
    root.logsDirs = found.logs
    logsWatcher.apply(
      ["-r", "-e", "create,moved_to,close_write,modify,delete_self,move_self"],
      found.logs)
    // Not recursive: .sandcastle holds the worktrees, the projects their sources.
    dirsWatcher.apply(
      ["-e", "create,moved_to,delete,moved_from,delete_self,move_self"],
      (found.root ? [found.root] : []).concat(found.projects, found.sandcastles))
    rescan()
  }

  function rescan() {
    if (root.logsDirs.length === 0) { root.switchRun(""); return }
    if (listProc.running) { listProc.again = true; return }
    listProc.command = ["sh", "-c",
      "for d in \"$@\"; do for e in \"$d\"/spec-*; do [ -d \"$e\" ] && printf '%s\\n' \"$e\"; done; done; exit 0",
      "sh"].concat(root.logsDirs)
    listProc.running = true
  }

  function readStatus() {
    if (root.runDir === "") return
    if (catProc.running) { catProc.again = true; return }
    catProc.command = ["cat", root.runDir + "/status.json"]
    catProc.running = true
  }

  function switchRun(dir) {
    if (dir === root.runDir) return
    root.runDir = dir
    root.snapshot = null
    root.foreignSnapshot = null
    root.formatError = ""
    root.crashed = false
    root.lastOutputAt = 0
    waitProc.observedPid = 0
    readStatus()
  }

  function applyStatus(text) {
    var parsed = Model.parseSnapshot(text)
    if (!parsed.ok) {
      root.formatError = parsed.error
      root.foreignSnapshot = parsed.raw
      root.snapshot = null
      return
    }
    root.formatError = ""
    root.foreignSnapshot = null
    var next = parsed.snapshot
    if (!root.baselineTaken) {
      root.baselineTaken = true
    } else {
      var items = Model.notificationsFor(root.notifiedSnapshot, next)
      for (var i = 0; i < items.length; i++) notify(items[i])
    }
    root.notifiedSnapshot = next
    root.snapshot = next
  }

  // The end of a run (finished, limit, error, crash) also goes to Telegram;
  // the script does nothing without a .env.
  readonly property string telegramScript:
    decodeURIComponent(String(Qt.resolvedUrl("bin/notify-telegram")).replace(/^file:\/\//, ""))

  function notify(n) {
    Quickshell.execDetached(Model.notificationArgv(root.omarchyPath, n))
    if (n.runEnd) Quickshell.execDetached([root.telegramScript, n.title, n.body || "", n.url || ""])
  }

  function markOutput() {
    var t = Date.now()
    if (t - root.lastOutputAt >= 1000) root.lastOutputAt = t
  }

  function handleLogsLine(line) {
    var ev = Model.parseWatchLine(line)
    if (!ev) return
    var has = function(name) { return ev.events.indexOf(name) >= 0 }
    var dir = Model.dirName(ev.path)
    var name = Model.baseName(ev.path)
    if (root.logsDirs.indexOf(dir) >= 0 && has("ISDIR") && (has("CREATE") || has("MOVED_TO"))) {
      rescan()
    } else if (dir === root.runDir && name === "status.json" && (has("MOVED_TO") || has("CLOSE_WRITE"))) {
      readStatus()
    } else if (has("MODIFY") && ev.path === root.activeLogPath) {
      markOutput()
    } else if (has("DELETE_SELF") || has("MOVE_SELF")) {
      discoverSoon.restart()
    }
  }

  // New or removed projects, .sandcastle or logs dirs. Everything else that
  // happens in a project's top level is ignored.
  function handleDirsLine(line) {
    var ev = Model.parseWatchLine(line)
    if (!ev) return
    var has = function(name) { return ev.events.indexOf(name) >= 0 }
    var name = Model.baseName(ev.path)
    if (has("DELETE_SELF") || has("MOVE_SELF")
        || (has("ISDIR") && (Model.dirName(ev.path) === root.globRoot || name === ".sandcastle" || name === "logs"))) {
      discoverSoon.restart()
    }
  }

  onProjectGlobChanged: {
    root.switchRun("")
    root.logsDirs = []
    discover()
  }

  // Reads the active log's mtime once, so a shell restart mid-run doesn't
  // show the agent as silent until it writes again.
  onActiveLogPathChanged: {
    if (activeLogPath === "") return
    statProc.command = ["stat", "-c", "%Y", activeLogPath]
    statProc.running = true
  }

  Component.onCompleted: discover()

  Watcher {
    id: logsWatcher
    onLineRead: function(line) { root.handleLogsLine(line) }
    onLost: root.discover()
  }

  Watcher {
    id: dirsWatcher
    onLineRead: function(line) { root.handleDirsLine(line) }
    onLost: root.discover()
  }

  // A git clone or a first run creates several dirs at once: look once after.
  Timer { id: discoverSoon; interval: 300; onTriggered: root.discover() }

  Process {
    id: discoverProc
    property bool again: false
    stdout: StdioCollector { id: discoverOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (again) { again = false; root.discover(); return }
      root.applyDiscovery(Model.parseDiscovery(discoverOut.text))
    }
  }

  Process {
    id: listProc
    property bool again: false
    stdout: StdioCollector { id: listOut; waitForEnd: true }
    onExited: function(exitCode) {
      root.switchRun(exitCode === 0 ? Model.newestRunDir(listOut.text.split("\n")) : "")
      if (again) { again = false; root.rescan() }
    }
  }

  Process {
    id: catProc
    property bool again: false
    stdout: StdioCollector { id: catOut; waitForEnd: true }
    onExited: function(exitCode) {
      // No status.json yet (an older runner, or the run just started): stay hidden.
      if (exitCode === 0) root.applyStatus(catOut.text)
      if (again) { again = false; root.readStatus() }
      else if (waitProc.pendingCrashCheck) waitProc.finishCrashCheck()
    }
  }

  Process {
    id: statProc
    stdout: StdioCollector { id: statOut; waitForEnd: true }
    onExited: function(exitCode) {
      var seconds = Number(String(statOut.text).trim())
      if (exitCode === 0 && seconds > 0) root.lastOutputAt = Math.max(root.lastOutputAt, seconds * 1000)
    }
  }

  // Returns when the runner process ends. Exit 0 means we watched it die;
  // non-zero means it was gone already when we started looking.
  Process {
    id: waitProc
    property int observedPid: 0
    property bool pendingCrashCheck: false
    property bool sawDeath: false
    // Set while we stop it on purpose to watch another pid.
    property bool replacing: false
    running: false
    onExited: function(exitCode) {
      if (replacing) {
        replacing = false
        start(observedPid)
        return
      }
      sawDeath = exitCode === 0
      pendingCrashCheck = true
      // The runner may have written its result right before it exited.
      if (catProc.running) catProc.again = true
      else root.readStatus()
    }
    function start(pid) {
      if (pid <= 0) return
      command = ["waitpid", String(pid)]
      running = true
    }
    function finishCrashCheck() {
      pendingCrashCheck = false
      var s = root.snapshot || root.foreignSnapshot
      if (!Model.claimsRunning(s)) return
      root.crashed = true
      if (sawDeath && root.snapshot) root.notify(Model.crashNotification(root.snapshot))
      root.log("runner " + observedPid + " is gone without a result")
    }
  }

  onRunnerPidChanged: watchRunner()
  onActiveChanged: watchRunner()
  function watchRunner() {
    if (!root.active || root.runnerPid <= 0 || waitProc.observedPid === root.runnerPid) return
    waitProc.observedPid = root.runnerPid
    if (waitProc.running) {
      waitProc.replacing = true
      waitProc.running = false
    } else {
      waitProc.start(root.runnerPid)
    }
  }

  // Stall check: just a clock tick, no process.
  Timer {
    interval: 30000
    repeat: true
    running: root.active
    onTriggered: root.now = Date.now()
  }

  // Safety net for missed events (suspend, watcher restart): read everything again.
  Timer {
    interval: 60000
    repeat: true
    running: root.active
    onTriggered: { root.rescan(); root.readStatus() }
  }
}
