// 把指定进程的窗口切到最前面。本机同时开着日常使用的 WispTerm 和演示实例时，
// 两者的 bundle id 相同，只能按 pid 区分。
// 用法：swift activate_pid.swift <pid>
import AppKit

guard CommandLine.arguments.count == 2, let pid = Int32(CommandLine.arguments[1]),
      let app = NSRunningApplication(processIdentifier: pid)
else {
    FileHandle.standardError.write("usage: activate_pid.swift <pid>\n".data(using: .utf8)!)
    exit(2)
}
exit(app.activate(options: [.activateAllWindows]) ? 0 : 1)
