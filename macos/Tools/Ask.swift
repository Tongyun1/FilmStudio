import AppKit
import Security
import Darwin

// Environment variables are not proof of who invoked this helper. Only use
// the Keychain for our own app or its direct system SSH child.
func executable(_ pid:pid_t) -> URL? {
    var buffer=[CChar](repeating:0,count:4096)
    guard proc_pidpath(pid,&buffer,UInt32(buffer.count))>0 else {return nil}
    return URL(fileURLWithPath:String(cString:buffer)).resolvingSymlinksInPath()
}

func appCaller(throughSSH:Bool) -> Bool {
    guard let helper=executable(getpid()) else {return false}
    let app=helper.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("MacOS/FilmStudio").resolvingSymlinksInPath()
    let parent=getppid()
    if !throughSSH {return executable(parent)==app}
    guard executable(parent)?.path=="/usr/bin/ssh" else {return false}
    var info=proc_bsdinfo()
    let size=Int32(MemoryLayout.size(ofValue:info))
    guard proc_pidinfo(parent,PROC_PIDTBSDINFO,0,&info,size)==size else {return false}
    return executable(pid_t(info.pbi_ppid))==app
}

// Only a direct password login sets this account. Never answer a jump-host,
// passphrase or keyboard-interactive challenge with a stored login password.
let env = ProcessInfo.processInfo.environment
let account = env["FILM_PASSWORD_ACCOUNT"] ?? ""
let query: [String:Any] = [
    kSecClass as String:kSecClassGenericPassword,
    kSecAttrService as String:"org.filmstudio.FilmStudio.SSH",
    kSecAttrAccount as String:account
]
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--forget" && !account.isEmpty {
    guard appCaller(throughSSH:false) else {exit(1)}
    let result=SecItemDelete(query as CFDictionary)
    exit(result==errSecSuccess || result==errSecItemNotFound ? 0 : 1)
}

let prompt = CommandLine.arguments.dropFirst().first ?? ""
let login=env["FILM_LOGIN"] ?? ""
let direct = !account.isEmpty && !login.isEmpty && appCaller(throughSSH:true)
    && prompt.trimmingCharacters(in:.whitespaces)==login+"'s password:"
if direct {
    var read=query
    read[kSecReturnData as String]=true
    var item:CFTypeRef?
    if SecItemCopyMatching(read as CFDictionary,&item)==errSecSuccess,
       let data=item as? Data,let saved=String(data:data,encoding:.utf8) {
        print(saved);exit(0)
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.activate(ignoringOtherApps:true)
let confirm = env["SSH_ASKPASS_PROMPT"]=="confirm" || prompt.contains("(yes/no")
let info = env["SSH_ASKPASS_PROMPT"]=="none"
let passphrase = prompt.contains("passphrase")
let dialog = NSAlert()
dialog.messageText = confirm ? "核对 SSH 主机指纹" : (info ? "SSH 提示" : (passphrase ? "解锁 SSH 私钥" : (direct ? "输入服务器密码" : "SSH 身份验证")))
let endpoint=env["FILM_ENDPOINT"] ?? ""
dialog.informativeText = (confirm ? "请与管理员独立核对指纹，仅在一致时信任。\n" : "")+endpoint+"\n"+prompt
let field=NSSecureTextField(frame:NSRect(x:0,y:32,width:380,height:26))
let remember=NSButton(checkboxWithTitle:"存入此 Mac 的登录钥匙串",target:nil,action:nil)
if !confirm && !info {
    let box=NSView(frame:NSRect(x:0,y:0,width:380,height:direct ? 60:28))
    if direct {
        remember.sizeToFit()
        box.addSubview(remember)
    } else {field.setFrameOrigin(.zero)}
    box.addSubview(field)
    dialog.accessoryView=box;dialog.window.initialFirstResponder=field
}
dialog.addButton(withTitle:confirm ? "指纹一致，信任" : "确定")
if !info {dialog.addButton(withTitle:"取消")}
guard dialog.runModal() == .alertFirstButtonReturn else {exit(1)}
if info { exit(0) }
if confirm {print("yes");exit(0)}
guard !field.stringValue.isEmpty else {exit(1)}
if direct && remember.state == .on {
    var entry=query
    entry[kSecAttrLabel as String]="电影工坊 SSH · "+endpoint
    entry[kSecValueData as String]=Data(field.stringValue.utf8)
    if SecItemAdd(entry as CFDictionary,nil) != errSecSuccess {
        let warning=NSAlert()
        warning.messageText="无法保存到钥匙串，本次仍继续登录"
        warning.runModal()
    }
}
print(field.stringValue)
