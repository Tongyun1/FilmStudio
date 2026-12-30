import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.activate(ignoringOtherApps:true)
let prompt = CommandLine.arguments.dropFirst().first ?? ""
let confirm = ProcessInfo.processInfo.environment["SSH_ASKPASS_PROMPT"] == "confirm" || prompt.contains("yes/no")
let dialog = NSAlert()
dialog.messageText = confirm ? "核对 服务器 的主机指纹" : "解锁 SSH 私钥"
dialog.informativeText = confirm ? "请与管理员确认指纹一致后再信任。\n\n"+prompt : "请输入这把私钥的口令。\n"+prompt
let field = NSSecureTextField(frame:NSRect(x:0,y:0,width:360,height:26))
if !confirm {dialog.accessoryView = field; dialog.window.initialFirstResponder = field}
dialog.addButton(withTitle:confirm ? "确认信任" : "解锁")
dialog.addButton(withTitle:"取消")
guard dialog.runModal() == .alertFirstButtonReturn else { exit(1) }
print(confirm ? "yes" : field.stringValue)
