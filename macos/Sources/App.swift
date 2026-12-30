import SwiftUI

// Recreate server-specific workbench and model-center state on each switch.
struct StudioRoot:View {
    @ObservedObject var m:Model
    var body:some View { StudioView(m:m).id(m.settings.serverID) }
}

@main
@MainActor final class StudioDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    private var window: NSWindow!
    private var item: NSStatusItem!
    private var closing = false
    static func main() {
        let app = NSApplication.shared
        let delegate = StudioDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier:id).first(where:{$0.processIdentifier != ProcessInfo.processInfo.processIdentifier}) {
            other.activate(options:[.activateAllWindows])
            NSApp.terminate(nil);return
        }
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle:"电影工坊设置…",action:#selector(preferences),keyEquivalent:",")
        appMenu.addItem(withTitle:"隐藏电影工坊",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        appMenu.addItem(withTitle:"退出电影工坊",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        menu.addItem(withTitle:"",action:nil,keyEquivalent:"").submenu = appMenu
        let edit = NSMenu(title:"编辑")
        for (title,key,action) in [("撤销","z","undo:"),("剪切","x","cut:"),("复制","c","copy:"),("粘贴","v","paste:"),("全选","a","selectAll:")] {
            edit.addItem(withTitle:title,action:Selector(action),keyEquivalent:key)
        }
        menu.addItem(withTitle:"",action:nil,keyEquivalent:"").submenu = edit
        let windows = NSMenu(title:"窗口")
        windows.addItem(withTitle:"显示电影工坊",action:#selector(show),keyEquivalent:"1")
        windows.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        menu.addItem(withTitle:"",action:nil,keyEquivalent:"").submenu = windows
        NSApp.mainMenu = menu
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName:"movieclapper",accessibilityDescription:"电影工坊")
        let tray = NSMenu()
        tray.addItem(withTitle:"打开电影工坊",action:#selector(show),keyEquivalent:"")
        tray.addItem(withTitle:"立即重连",action:#selector(reconnect),keyEquivalent:"")
        tray.addItem(withTitle:"设置…",action:#selector(preferences),keyEquivalent:"")
        tray.addItem(.separator())
        tray.addItem(withTitle:"退出电影工坊",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"")
        item.menu = tray
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:1060,height:790),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
        window.title = "电影工坊"
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView:StudioRoot(m:model))
        window.contentView = view
        window.setContentSize(NSSize(width:1060,height:min(790,(NSScreen.main?.visibleFrame.height ?? 840)-50)))
        window.center()
        window.setFrameAutosaveName("FilmStudioMain")
        show()
        NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(wake),name:NSWorkspace.didWakeNotification,object:nil)
        model.boot()
    }
    @objc func show() {
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
    }
    @objc func reconnect(){model.restart()}
    @objc func wake(){if !["需要认证","核对主机","端口冲突","检查部署"].contains(model.status) {model.restart()}}
    @objc func preferences(){show(); model.showSettings = true}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {show();return true}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if window == nil {return .terminateNow}
        if !closing {
            closing = true
            Task { await model.close(); sender.reply(toApplicationShouldTerminate:true) }
        }
        return .terminateLater
    }
}
