import Foundation

enum Login: String, Codable, CaseIterable {
    case key = "私钥", password = "密码", config = "SSH Config"
}

extension Settings {
    static var userConfig: [String] {
        let file=home.appendingPathComponent(".ssh/config").path
        return fm.fileExists(atPath:file) ? ["-F",file] : []
    }
    var method: Login {
        get { login ?? .key }
        set { login = newValue }
    }
    var title: String {
        if let name, !name.isEmpty {return name}
        if method == .config, let alias {return alias}
        return host.isEmpty ? "添加服务器" : user+"@"+host+":"+port
    }
    var endpoint: String { user+"@"+host+":"+port }
    static func validName(_ name:String) -> Bool {
        name.range(of:"^[a-zA-Z0-9][a-zA-Z0-9_.-]*$",options:.regularExpression) != nil &&
        !name.contains(where: { $0.isWhitespace })
    }
    static var keys:[String] {
        let root = home.appendingPathComponent(".ssh")
        return ((try? fm.contentsOfDirectory(atPath:root.path)) ?? []).sorted().compactMap { n in
            guard !n.hasPrefix("."), !n.hasSuffix(".pub") else {return nil}
            let path=root.appendingPathComponent(n)
            guard let info=try? fm.attributesOfItem(atPath:path.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  (info[.size] as? NSNumber)?.intValue ?? .max < 65536,
                  let file=try? FileHandle(forReadingFrom:path) else {return nil}
            defer {try? file.close()}
            let prefix=String(decoding:file.readData(ofLength:64),as:UTF8.self)
            return prefix.hasPrefix("-----BEGIN ") && prefix.contains("PRIVATE KEY-----") ? "~/.ssh/"+n : nil
        }
    }
    static func aliases(in text:String) -> [String] {
        var names=Set<String>()
        for line in text.split(whereSeparator:\.isNewline) {
            let fields=line.prefix(while:{$0 != "#"}).split(whereSeparator:{$0.isWhitespace || $0 == "="})
            guard fields.first?.lowercased()=="host" else {continue}
            for word in fields.dropFirst() {
                let name=String(word).trimmingCharacters(in:CharacterSet(charactersIn:"\""))
                if validName(name) {names.insert(name)}
            }
        }
        return names.sorted()
    }
    static func imported(_ text:String, into draft:Settings) throws -> Settings {
        // Deliberately not a shell lexer. Only accept a single SSH destination and simple flags.
        let invalid=Problem("仅接受 ssh [-p 端口] [-i 私钥] [-l 用户] 用户@主机 或 ssh 别名，不支持附加命令。")
        let text=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard text.utf8.count<4096, !text.contains(where:\.isNewline) else {throw invalid}
        var words=text.split(whereSeparator:\.isWhitespace).map(String.init)[...]
        guard words.popFirst()=="ssh" else {throw invalid}
        var s=draft, username:String?, port:String?, identity:String?
        while let flag=words.first, flag.hasPrefix("-") {
            words.removeFirst()
            let value=flag.count>2 ? String(flag.dropFirst(2)) : words.popFirst()
            guard let value, !value.isEmpty else {throw invalid}
            switch flag.prefix(2) {
            case "-p" where port==nil: port=value
            case "-l" where username==nil: username=value
            case "-i" where identity==nil:
                guard value.hasPrefix("/") || value.hasPrefix("~/"),
                      value.range(of:"^[a-zA-Z0-9_~/.-]+$",options:.regularExpression) != nil else {throw invalid}
                identity=value
            default:throw invalid
            }
        }
        guard words.count==1,let target=words.first else {throw invalid}
        let parts=target.components(separatedBy:"@")
        if parts.count==1 && username==nil && port==nil && identity==nil && validName(target) {
            s.method = .config; s.alias=target;s.host="";s.user=""
            return s
        }
        if parts.count==2 && username==nil {username=parts[0]}
        else if parts.count != 1 {throw invalid}
        guard let username else {throw invalid}
        s.host=parts.last!;s.user=username;s.port=port ?? "22";s.alias=nil
        s.method=identity==nil ? .password : .key
        s.identity=identity ?? "~/.ssh/id_ed25519"
        _=try s.sshConfig()
        return s
    }

    func resolving(_ output:String) throws -> Settings {
        var values=[String:String]()
        for line in output.split(whereSeparator:\.isNewline) {
            let pair=line.split(separator:" ",maxSplits:1)
            if pair.count==2 {values[String(pair[0])]=String(pair[1])}
        }
        guard let h=values["hostname"],let u=values["user"],let p=values["port"] else {throw Problem("无法解析 SSH 别名")}
        var s=self;s.host=h;s.user=u;s.port=p
        _=try s.sshConfig()
        return s
    }

    // Only this process can authenticate. All consumers use the multiplex socket or fail closed.
    func masterArguments(socket:String) throws -> [String] {
        _=try sshConfig()
        let strict=fm.fileExists(atPath:hostFile.path) ? "yes" : "ask"
        var options=["BatchMode=no","StrictHostKeyChecking="+strict,"HostKeyAlias=film-host",
                     "UserKnownHostsFile=\""+hostFile.path+"\"","GlobalKnownHostsFile=/dev/null",
                     "VerifyHostKeyDNS=no","CheckHostIP=no","KnownHostsCommand=none","UpdateHostKeys=no",
                     "HashKnownHosts=no","ClearAllForwardings=yes","PermitLocalCommand=no","ForwardAgent=no",
                     "ControlPersist=no","ServerAliveInterval=30","ServerAliveCountMax=3","ConnectTimeout=15",
                     "NumberOfPasswordPrompts=1","LogLevel=ERROR","RemoteCommand=none"]
        var args=["-M","-N","-T","-S",socket,"-p",port,"-l",user]
        if method != .config {args+=["-F","/dev/null"]}
        switch method {
        case .key:
            args+=["-i",key]
            options+=["IdentitiesOnly=yes","PreferredAuthentications=publickey","UseKeychain=yes","AddKeysToAgent=yes"]
        case .password:
            options+=["PubkeyAuthentication=no","PreferredAuthentications=password,keyboard-interactive"]
        case .config:
            args+=Self.userConfig
            options.append("HostName="+host)
        }
        return args+options.flatMap{["-o",$0]}+[method == .config ? alias! : host]
    }
}

struct ServerList {
    private(set) var entries:[Settings]
    init(_ saved:[Settings],active:Settings) {
        entries=[]
        for s in saved+[active] where !s.host.isEmpty {upsert(s)}
    }
    mutating func upsert(_ s:Settings) {
        if let index=entries.firstIndex(where:{$0.serverID==s.serverID}) {entries[index]=s}
        else {entries.append(s)}
    }
    mutating func remove(_ id:String) {entries.removeAll{$0.serverID==id}}
}
