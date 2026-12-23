import CryptoKit
import Darwin
import Foundation
import QuarkFSCore

private struct CoreCheck: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = "save-share core: " + description }
}
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw CoreCheck(label) } }
private let fixtureToken = String(repeating:"T",count:43)
private let fMember = #"{"code":0,"status":200,"data":{"total_capacity":90,"use_capacity":20}}"#
/// A made-up value of the measured form: 112 characters of Base64.
private let fIdentity = "A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/A1b2+C3d4/=="
/// With the fields that the web page was measured to get, and no others.
private let fInfo = #"{"success":true,"code":"OK","data":{"nickname":"Sample","avatarUri":"https://example.invalid/a","mobilekps":"\#(fIdentity)","config":{}}}"#
private let fList = #"{"code":0,"status":0,"data":{"list":[{"fid":"f_1","dir":true,"file_name":"电影"}]}}"#
private func sample(_ text: String, _ status: Int = 200) -> SaveShareFixtureResponse { .init(status:status,body:Data(text.utf8)) }

private typealias Obj = [String:Any]
private func envelope(_ data: Data) throws -> Obj {
    guard let parsed = try JSONSerialization.jsonObject(with:data) as? Obj, parsed["protocolVersion"] as? Int == 1,
          parsed["requestId"] is String, parsed["ok"] is Bool else { throw CoreCheck("malformed response") }
    return parsed
}
private func kind(_ data: Data, _ expected: String, _ detail: (String,String)? = nil, _ id: String = "r") throws {
    let o = try envelope(data)
    guard o["ok"] as? Bool == false, o["requestId"] as? String == id, o["result"] == nil,
          let e = o["error"] as? Obj, e["kind"] as? String == expected, e["retryable"] == nil else { throw CoreCheck("expected "+expected) }
    if let (k,v) = detail { try expect(e[k] as? String == v, expected+"."+k) }
}
private func result(_ data: Data, line: Int = #line) throws -> Obj {
    let o = try envelope(data)
    guard o["ok"] as? Bool == true, let body = o["result"] as? Obj, o["error"] == nil else {
        let wire = o["error"] as? Obj
        let value = (wire?["kind"] as? String).flatMap(SaveShareErrorKind.init(rawValue:))?.rawValue ?? "malformed"
        let r = wire?["reason"] as? String
        let reason = ["timeout","credential_unavailable","identity_unavailable"].contains(r ?? "") ? (r ?? "") : "none"
        throw CoreCheck("expected successful read at core check line \(line); got \(value)/\(reason)")
    }
    return body
}

private final class FixtureState: @unchecked Sendable {
    typealias Hook = @Sendable (SaveShareEndpoint) async throws -> SaveShareFixtureResponse
    private let lock = NSLock()
    private var endpoints = [SaveShareEndpoint]()
    private var time: ContinuousClock.Instant = .now
    private var hook: Hook
    private var available = true, version = "fixture-1", running = false, fails = false
    init(_ hook: @escaping Hook = { endpoint in
        switch endpoint { case .member: return sample(fMember); case .accountInfo: return sample(fInfo); default: return sample(fList) }
    }) { self.hook = hook }
    func call(_ e: SaveShareEndpoint) async throws -> SaveShareFixtureResponse {
        let h = lock.withLock { endpoints.append(e); return hook }
        return try await h(e)
    }
    func replace(_ h: @escaping Hook) { lock.withLock { hook = h; endpoints.removeAll() } }
    func seen() -> [SaveShareEndpoint] { lock.withLock { endpoints } }
    func now() -> ContinuousClock.Instant { lock.withLock { time } }
    func advance(_ t: Double) { lock.withLock { time = time.advanced(by:.seconds(t)) } }
    func presence() throws -> Bool { try lock.withLock { if fails { throw CoreCheck("private fixture diagnostic") }; return available } }
    func settings(_ a:Bool=true,_ v:String="fixture-1",_ r:Bool=false,_ fail:Bool=false) {
        lock.withLock { available=a; version=v; running=r; fails=fail }
    }
    func webDAV() -> Bool { lock.withLock { running } }
    func appVersion() -> String { lock.withLock { version } }
}
private final class CoreRig {
    let holder = SaveShareCookieHolder()
    let session = SaveShareSession(token:fixtureToken)
    let state: FixtureState
    let processor: SaveShareProcessor
    let salt: URL
    init(_ dir:URL, state:FixtureState = FixtureState(), limits:SaveShareLimits = .init()) {
        self.state = state
        let files = SaveShareTestFiles(dir,limits)
        salt = files.salt
        processor = SaveShareProcessor(holder:holder,provider:.init(offline:{try await state.call($0)}),saltFile:salt,journal:files.journal,records:files.records,
              credentialPresent:{try state.presence()},webDAVRunning:{state.webDAV()},refreshWebDAV:{false},appVersion:{state.appVersion()},limits:limits,now:{state.now()})
        holder.install("fixture-cookie=not-real")
    }
    func raw(_ text:String, session:SaveShareSession?=nil) async -> Data {
        await processor.respond(Data(text.utf8),session:session ?? self.session)
    }
    func call(_ op:String="status", _ params:Obj=[:]) async throws -> Data {
        let obj:Obj = ["protocolVersion":1,"requestId":"r","token":fixtureToken,"op":op,"params":params]
        return await processor.respond(try JSONSerialization.data(withJSONObject:obj),session:session)
    }
}

private func checkNames() throws {
    struct Fixture:Decodable {
        struct Vector:Decodable { let input:String, out:String?, entity:Bool?, invalidUTF8:Bool?
            enum CodingKeys:String,CodingKey { case input="in",out,entity,invalidUTF8 } }
        let legacyEntities:[String:UInt32]; let decode:[Vector], encode:[Vector]
    }
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = root.appendingPathComponent("Tests/QuarkFSCoreTests/ProviderNameVectors.json")
    let fixture = try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:file))
    try expect(SaveShareName.legacyEntities.count == 106 && SaveShareName.legacyEntities == fixture.legacyEntities,"legacy table")
    try expect(fixture.decode.count == 2747,"vector count")
    for (i,v) in fixture.decode.enumerated() {
        let expected = v.entity == true || v.invalidUTF8 == true ? nil : v.out
        let actual = SaveShareName.decodeFileName(v.input)
        try expect(actual.map { Array($0.utf8) } == expected.map { Array($0.utf8) },"engine name vector \(i)")
    }
    try expect(fixture.encode.count == 683,"encoding vector count")
    for (i,v) in fixture.encode.enumerated() {
        try expect(Array(SaveShareName.encodeFileName(v.input).utf8) == Array((v.out ?? "").utf8),"engine name encoding vector \(i)")
    }
    for s in ["","..",".","a/b","a\\b","a\u{200B}b","\u{FEFF}电影","a%5C","a%2e","%00","a%25","%2F","a\u{7F}"] {
        try expect(!SaveShareName.isPathSegment(s),"invalid logical segment")
    }
    try expect(SaveShareName.isPathSegment("电影") && SaveShareName.isPathSegment("100%") && SaveShareName.isPathSegment("a%41"),"logical percent or UTF-8")
}
private func checkWire(_ rig: CoreRig) async throws {
    let r = rig
    try expect(SaveShareErrorKind.allCases.count == 16,"closed kinds")
    for raw in ["", "7","[]","true","null","{\"requestId\":\"r\",}"] { try kind(await r.raw(raw),"invalid_request",nil,"") }
    try kind(await r.processor.respond(Data([0xff]),session:r.session),"invalid_request",nil,"")
    for id in ["",String(repeating:"Z",count:129),"bad id","é"] {
        try kind(await r.raw("{\"requestId\":\"\(id)\",\"protocolVersion\":99}"),"invalid_request",("field","requestId"),"")
    }
    for version in ["true","1.0","1e0","null","\"1\"","9223372036854775808"] {
        try kind(await r.raw("{\"requestId\":\"r\",\"protocolVersion\":\(version)}"),"invalid_request",("field","protocolVersion"))
    }
    let disabled = SaveShareSession(token:fixtureToken); disabled.disable()
    let unsupported = await r.raw(#"{"requestId":"r","protocolVersion":2}"#,session:disabled)
    try kind(unsupported,"version_not_supported")
    try expect((try envelope(unsupported)["error"] as? Obj)?["supportedProtocolVersions"] as? [Int] == [1],"version list")
    try kind(await r.raw(#"{"requestId":"r","protocolVersion":1,"op":"wrong"}"#,session:disabled),"entry_disabled")
    for token in ["null","42","\"wrong\"","true","{}"] {
        try kind(await r.raw("{\"requestId\":\"r\",\"protocolVersion\":1,\"token\":\(token),\"op\":\"wrong\"}"),"unauthorized")
    }
    for op in ["","save","unknown"] {
        try kind(try await r.call(op),"invalid_request",("field","op"))
    }
    for (k, value) in [("page","true"),("page","1e0"),("page","1.0"),("page","0"),("page","101"),
                       ("pageSize","200.0"),("pageSize","201"),("pageSize","null"),("parentFolderId","\"a/b\""),
                       ("expectedAccountId","\"acct_0000\"")] {
        let msg = "{\"requestId\":\"r\",\"protocolVersion\":1,\"token\":\"\(fixtureToken)\",\"op\":\"list_folders\",\"params\":{\"\(k)\":\(value)}}"
        try kind(await r.raw(msg),"invalid_request",("field",k))
    }
    try expect(r.state.seen().isEmpty,"all invalid requests are local")
}
private func checkHolder() throws {
    let base = "a=old; b=1; a=duplicate"
    let tests = [(["a=fresh; Path=/"],"a=fresh; b=1"),(["a=; Max-Age=0","c=new"],"b=1; c=new"),
                 (["a=x; Expires=Wed, 09 Jun 1999 10:18:14 GMT, c=z"],"b=1; c=z"),
                 (["b=y; Expires=Wed, 09 Jun 2099 10:18:14 GMT, b=z; Max-Age=-1, c=2"],"a=old; a=duplicate; c=2"),
                 (["c=hello=world; Domain=unused"],"a=old; b=1; a=duplicate; c=hello=world")]
    for (headers,want) in tests { try expect(SaveShareCookieHolder.merging(base,headers:headers) == want,"cookie merge") }
}
private func checkCredentials(_ r:CoreRig) async throws {
    r.holder.clear(); r.state.settings(false)
    try expect(try result(await r.call())["signedIn"] as? Bool == false,"credential missing")
    try kind(try await r.call("list_folders"),"not_signed_in")
    r.state.settings()
    let unavailable = try result(await r.call())
    try expect(unavailable["signedIn"] as? Bool == true && unavailable["credentialUnavailable"] as? Bool == true && unavailable["accountId"] == nil,"locked credential")
    try kind(try await r.call("list_folders"),"unknown_cause",("reason","credential_unavailable"))
    r.state.settings(true,"123",false,true)
    let failure = try await r.call(); try kind(failure,"unknown_cause")
    try expect((try envelope(failure)["error"] as? Obj)?["reason"] == nil,"keychain error redacted")
    try expect(r.state.seen().isEmpty && !FileManager.default.fileExists(atPath:r.salt.path),"local checks neither call nor create salt")
    r.state.settings(); r.holder.install("a=fake")
}
private func checkSuccessAndSalt(_ r:CoreRig) async throws {
    let member = try result(await r.call())
    guard let account = member["accountId"] as? String else { throw CoreCheck("account missing") }
    try expect(member["freeBytes"] as? Int == 70 && member["usedBytes"] as? Int == 20 && member["signedIn"] as? Bool == true,"quota bytes")
    try expect(r.state.seen() == [.member,.accountInfo],"member then account")
    let stored = try Data(contentsOf:r.salt)
    struct Salt:Decodable { let schemaVersion:Int; let secret:String }
    let salt = try JSONDecoder().decode(Salt.self,from:stored)
    let b64 = salt.secret.replacingOccurrences(of:"_",with:"/").replacingOccurrences(of:"-",with:"+")+"="
    guard let raw = Data(base64Encoded:b64) else { throw CoreCheck("salt format") }
    // Exercise the two HKDF-like domain-separated MAC calls independently of
    // production serialization and hex truncation.
    let tag = HMAC<SHA256>.authenticationCode(for:Array("account-id".utf8),using:.init(data:raw))
    let mac = HMAC<SHA256>.authenticationCode(for:Array(fIdentity.utf8),using:.init(data:Data(tag)))
    let alphabet = Array("0123456789abcdef".utf8)
    let expected = "acct_"+String(decoding:mac.prefix(16).flatMap { [alphabet[Int($0>>4)],alphabet[Int($0&15)]] },as:UTF8.self)
    try expect(raw.count == 32 && salt.schemaVersion == 1 && salt.secret.count == 43 && account == expected,"stable account derivation")
    r.state.settings(true,"fixture-2",true)
    let cached = try result(await r.call())
    try expect(r.state.seen() == [.member,.accountInfo] && cached["webdavRunning"] as? Bool == true && cached["appVersion"] as? String == "fixture-2","cache + live metadata")
    let q = try result(await r.call("list_folders",["expectedAccountId":account,"pageSize":1]))
    try expect(q["hasMore"] as? Bool == true && q["skippedFolderCount"] as? Int == 0 &&
               (q["folders"] as? [Obj])?.first?["name"] as? String == "电影","folder page")
    try kind(try await r.call("list_folders",["expectedAccountId":"acct_"+String(repeating:"0",count:32)]),"account_mismatch")
    try expect(r.state.seen().count == 3,"mismatched account is local")
    r.state.advance(5)
    _ = try result(await r.call())
    try expect(r.state.seen().last == .member && r.state.seen().count == 4,"cache expires without account refetch")
    let restart = CoreRig(r.salt.deletingLastPathComponent())
    try expect(try result(await restart.call())["accountId"] as? String == account && (try Data(contentsOf:r.salt)) == stored,"restart preserves salt")
    // A POSIX access denial is not a reason to rotate a valid local identity.
    guard geteuid() != 0 else { throw CoreCheck("permission check requires a non-root test process") }
    var before = stat()
    try expect(lstat(r.salt.path, &before) == 0 && chmod(r.salt.path, 0) == 0, "prepare unreadable temporary salt")
    do {
        defer { _ = chmod(r.salt.path, 0o600) }
        let locked = CoreRig(r.salt.deletingLastPathComponent())
        try kind(try await locked.call(), "unknown_cause", ("reason","identity_unavailable"))
        var after = stat()
        try expect(lstat(r.salt.path, &after) == 0 && before.st_ino == after.st_ino && after.st_mode & 0o777 == 0,
                   "permission denial preserves salt inode and mode")
    }
    try expect(try Data(contentsOf:r.salt) == stored, "permission denial preserves salt bytes")
    try Data("damaged".utf8).write(to:r.salt)
    let repaired = CoreRig(r.salt.deletingLastPathComponent())
    try expect(try result(await repaired.call())["accountId"] as? String != account,"damaged salt repaired")
    try FileManager.default.removeItem(at:r.salt)
    try FileManager.default.createDirectory(at:r.salt,withIntermediateDirectories:false)
    let blocked = CoreRig(r.salt.deletingLastPathComponent())
    try kind(try await blocked.call(),"unknown_cause",("reason","identity_unavailable"))
    let isDir = try r.salt.resourceValues(forKeys:[.isDirectoryKey]).isDirectory
    try expect(isDir == true,"unreadable nonregular salt not replaced")
    try FileManager.default.removeItem(at:r.salt)
}

private func checkProvider(_ dir:URL) async throws {
    let state = FixtureState(), r = CoreRig(dir,state:state)
    for (status,body) in [(401,"not json"), (200,#"{"code":31001}"#),(403,#"{"code":31001}"#)] {
        r.holder.install("a=fake")
        state.replace { _ in sample(body,status) }
        let data = try result(await r.call())
        try expect(data["signedIn"] as? Bool == false && data["accountId"] == nil && state.seen() == [.member],"signed out from member only")
        _ = try result(await r.call())
        try expect(state.seen() == [.member],"negative cache")
    }
    for (status,body) in [(302,fMember),(403,#"{"code":23018,"message":"provider-secret-marker"}"#),(429,"no"),(503,#"{"code":31001}"#),
                          (200,#"{"code":false,"status":200,"data":{}}"#),(200,#"{"status":200,"data":{}}"#),
                          (200,#"{"code":0,"status":2,"data":{}}"#), (200,#"{"code":0,"status":0,"data":{"total_capacity":1,"use_capacity":-1}}"#)] {
        r.holder.install("fixture-cookie-marker"); state.replace { _ in sample(body,status) }
        let answer = try await r.call()
        try kind(answer,"unknown_cause")
        try expect(state.seen() == [.member],"refusal never retried")
        for marker in ["provider-secret-marker","fixture-cookie-marker",fixtureToken,"local-sample-user","https://"] {
            try expect(!String(decoding:answer,as:UTF8.self).contains(marker),"redacted error")
        }
    }
    r.holder.install("a=fake")
    let padded: Data = {
        var b = Data(fMember.utf8)
        b.append(Data(repeating:32, count:4_194_304-b.count))
        return b
    }()
    state.replace { e in e == .member ? .init(status:200,body:padded) : sample(fInfo) }
    _ = try result(await r.call())
    try expect(state.seen() == [.member,.accountInfo], "exact provider limit accepts valid member data")
    r.holder.install("a=fake")
    state.replace { _ in .init(status:200,chunks:[padded,Data([32])]) }
    try kind(try await r.call(),"unknown_cause")
    try expect(state.seen() == [.member], "limit plus one stops before account lookup")
    for (status,body) in [(401,fInfo),(429,fInfo),(200,#"{"success":true,"code":"OK","data":{}}"#),
                          (200,#"{"success":true,"code":"OK","data":{"mobilekps":false}}"#),(200,#"{"success":true,"code":"OK","data":{"mobilekps":""}}"#),
                          (200,#"{"success":true,"code":"OK","data":{"nickname":"Sample"}}"#),(200,#"{"success":false}"#),
                          (200,#"{"success":false,"code":"OK","data":{"mobilekps":"local-sample-user"}}"#)] {
        r.holder.install("a=fake"); state.replace { e in e == .member ? sample(fMember) : sample(body,status) }
        try kind(try await r.call(),"unknown_cause",("reason","identity_unavailable"))
        try expect(state.seen() == [.member,.accountInfo],"failed identity once")
    }
    let state2 = FixtureState(), p = CoreRig(dir,state:state2)
    state2.replace { e in
        // The same value, with its slashes written as JSON may write them.
        sample(e == .accountInfo ? fInfo.replacingOccurrences(of: "/", with: "\\/") : fMember)
    }
    let answer = try result(await p.call())
    struct FixtureSalt: Decodable { let secret: String }
    let secret = try JSONDecoder().decode(FixtureSalt.self,from:Data(contentsOf:p.salt)).secret
    guard let bytes = Data(base64Encoded:secret.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")+"=") else {
        throw CoreCheck("fixture salt for the identity")
    }
    let subkey = HMAC<SHA256>.authenticationCode(for: Data("account-id".utf8), using: .init(data:bytes))
    let digest = HMAC<SHA256>.authenticationCode(for: Data(fIdentity.utf8), using: .init(data:Data(subkey)))
    let reference = "acct_" + digest.prefix(16).map { String(format:"%02x",$0) }.joined()
    try expect(answer["accountId"] as? String == reference, "the identity is derived from mobilekps")
    for list in ["null", #"{}"#, #"[false]"#, #"[{},{}]"#] {
        state2.replace { _ in sample("{\"code\":0,\"status\":0,\"data\":{\"list\":\(list)}}") }
        try kind(try await p.call("list_folders",["pageSize":1]),"unknown_cause")
    }
    state2.replace { _ in sample(#"{"code":0,"status":0,"data":{}}"#) }
    try kind(try await p.call("list_folders"),"unknown_cause")
    state2.replace { _ in sample(#"{"code":0,"status":0,"data":{"list":[{"fid":"a","dir":true,"file_name":"\uFEFF电影"},{"fid":"","dir":true,"file_name":"电影"},{"fid":"a","dir":1,"file_name":"电影"}]}}"#) }
    let skipped = try result(await p.call("list_folders",["pageSize":3]))
    try expect(skipped["skippedFolderCount"] as? Int == 2 && skipped["hasMore"] as? Bool == true && (skipped["folders"] as? [Obj])?.isEmpty == true,"BOM, invalid ID and bool-only dir")
    state2.replace { _ in sample(#"{"code":0,"status":200,"data":{"list":[]}}"#) }
    for page in [1,2] {
        let empty = try result(await p.call("list_folders", ["page":page]))
        try expect(empty["skippedFolderCount"] as? Int == 0 && empty["hasMore"] as? Bool == false && (empty["folders"] as? [Obj])?.isEmpty == true,"empty first or next page")
    }
}
private func checkGeneration(_ dir:URL) async throws {
    for op in ["status","list_folders"] {
        for switchToOther in [false,true] {
            let s = FixtureState(), r = CoreRig(dir,state:s)
            let holder = r.holder
            s.replace { e in
                if switchToOther { holder.install("different=fake") } else { holder.clear() }
                return .init(status:200,body:Data((e == .accountInfo ? fInfo : fMember).utf8),setCookie:["old=late"])
            }
            let data = try await r.call(op)
            try kind(data, op == "status" ? "unknown_cause" : "not_signed_in")
            try expect(s.seen().count == 1 && s.seen().first == (op == "status" ? .member : .accountInfo),"no second-generation continuation")
            if !switchToOther { holder.install("different=fake") }
            s.replace { e in e == .member ? sample(fMember) : sample(fInfo) }
            _ = try result(await r.call())
            try expect(s.seen() == [.member,.accountInfo],"late result not cached")
        }
    }
}
private func checkRateAndCancellation(_ dir:URL) async throws {
    var caps = SaveShareLimits(); caps.readRate = 2; caps.readWindow = 3
    let r = CoreRig(dir,limits:caps)
    _ = try result(await r.call())
    _ = try result(await r.call())
    _ = try result(await r.call("list_folders"))
    r.state.advance(1.25)
    let limited = try await r.call("list_folders")
    try kind(limited,"rate_limited")
    try expect((try envelope(limited)["error"] as? Obj)?["retryAfterSeconds"] as? Int == 2 && r.state.seen().count == 3,"read rate one per backed request rounded up")
    r.state.advance(1.75)
    _ = try result(await r.call("list_folders"))
    try expect(r.state.seen().count == 4,"rolling window expiry")
    caps = SaveShareLimits(); caps.statusTimeout=0.2
    let state = FixtureState { _ in try await Task.sleep(for:.seconds(1)); return sample(fMember) }
    let timed = CoreRig(dir,state:state,limits:caps)
    try kind(try await timed.call(),"unknown_cause",("reason","timeout"))
    caps.statusTimeout=1.8
    let concurrent = CoreRig(dir,state:state,limits:caps)
    state.replace { _ in try await Task.sleep(for:.seconds(1)); return sample(fMember) }
    let one = Task { try await concurrent.call() }, two = Task { try await concurrent.call() }
    for _ in 0..<300 where state.seen().count < 2 { try await Task.sleep(for:.milliseconds(2)) }
    try expect(state.seen().count == 2,"two reads reached fixture")
    try kind(try await concurrent.call("wrong_op"),"invalid_request",("field","op"))
    concurrent.state.settings(false)
    try kind(try await concurrent.call(),"busy")
    concurrent.session.disable()
    try kind(try await one.value,"entry_disabled"); try kind(try await two.value,"entry_disabled")
    let fresh = SaveShareSession(token:fixtureToken)
    let req = "{\"requestId\":\"r\",\"protocolVersion\":1,\"op\":\"status\",\"token\":\"\(fixtureToken)\"}"
    try kind(await concurrent.raw(req),"entry_disabled")
    try expect(try result(await concurrent.raw(req,session:fresh))["signedIn"] as? Bool == false,"restart isolation")
}


private func checkCookieParity() throws {
    let before = Date(timeIntervalSince1970: 1_700_000_000)
    let invalidDates = ["Wed, 09 Jun 99 10:18:14 GMT", "Sunday, 06-Nov-94 08:49:37 GMT",
                        "Sun Nov  6 08:49:37 1994", "Wed, 9 Jun 2021 10:18:14 GMT", "Wed,09 Jun 2021 10:18:14 GMT"]
    let rows: [(String, String, String)] = invalidDates.map { ("a=1", "a=2; Expires=" + $0, "a=2") } + [
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT, b=3", "b=3"),
        ("a=1", "a=2; Expires=Wed, 09-Jun-2021 10:18:14 GMT", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 +0000", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 +08", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 +0A", "a=2"),
        ("a=1; ; b=2", "b=3", "a=1; b=3"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT+0008", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 UTCT", "a=2"),
        ("a=1", "a=2; Expires=Tue, 14 Nov 2023 23:13:20 GMT+8", "a=2"),
        ("a=1", "a=2; Expires=Tue, 14 Nov 2023 21:13:20 GMT-23", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT+24", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT+", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 UTC", ""),
        ("a=1", "a=2; Expires=Tue, 14 Nov 2023 23:13:20 +08", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 +0800", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 -000000023", ""),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 -24", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT; Expires", "a=2"),
        ("a=1", "a=2; Max-Age=0; Max-Age", ""),
        ("a =1; b=2", "a=3", "a=3; b=2"), ("a =1; b=2", "a=; Max-Age=0", "b=2"),
        ("a =1; b=2", "b=3", "a =1; b=3"),
        ("x=0", "x=1, a =2", "x=1; a=2"),
        ("a=1", "a=x,y", "a=\"x,y\""), ("a=1;; b=2;", "b=3", "a=1; b=3"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2021 10:18:14 GMT; Expires=Wed, 09 Jun 2099 10:18:14 GMT", "a=2"),
        ("a=1", "a=2; Expires=Wed, 09 Jun 2099 10:18:14 GMT; Expires=Wed, 09 Jun 2021 10:18:14 GMT", ""),
        ("a=1", "a=2; Max-Age=0; Max-Age=100", "a=2"), ("a=1", "a=2; Max-Age=100; Max-Age=0", ""),
        ("a=1", "a=2; Max-Age= 0", "a=2"), ("a=1", "a=2; Max-Age =0", "a=2"),
        ("a=1", "a b=3", "a=1"), ("a=1", "c=x\u{01}y", "a=1"), ("a=1", "c=x\"y", "a=1"),
        ("a=1", "c=x\\y", "a=1"), ("a=1", "a=x y", "a=\"x y\""),
        ("a=1", "a=\"hello\"", "a=\"hello\""), ("a=1", "a= x", "a=\" x\""),
        ("a=1", "a=x, y", "a=\"x, y\""), ("a=1; flag; b=2", "b=3", "a=1; flag; b=3")
    ]
    for (i, row) in rows.enumerated() {
        try expect(SaveShareCookieHolder.merging(row.0, headers:[row.1], now:before).utf8.elementsEqual(row.2.utf8),
                   "cookie compatibility row \(i)")
    }
}

private func checkByteKeys(_ dir: URL) async throws {
    let rig = CoreRig(dir)
    let wire = #""requestId":"r","protocolVersion":1,"token":"\#(fixtureToken)","op":"status""#
    let distinct = #""\u00e9":1,"e\u0301":2"#
    _ = try result(await rig.raw("{" + wire + "," + distinct + "}"))
    try kind(await rig.raw("{" + wire + #", "\u00e9":1,"\u00e9":2}"#), "invalid_request", nil, "")
    try kind(try await rig.call("statús"), "invalid_request", ("field","op"))
    let body = "{" + distinct + "," + String(fMember.dropFirst())
    rig.holder.install("fresh=fake")
    rig.state.replace { e in sample(e == .member ? body : fInfo) }
    _ = try result(await rig.call())
    try expect(rig.state.seen() == [.member,.accountInfo], "distinct provider extra fields")

    // Older systems hash only the first 80 bytes of a Data, which would make a
    // dictionary with many longer keys quadratic.
    func best(_ key: (Int) -> String) throws -> Duration {
        let text = Data(("{" + (10_000..<18_000).map { "\"" + key($0) + "\":1" }.joined(separator: ",") + "}").utf8)
        return try (0..<3).map { _ in
            let start = ContinuousClock.now
            try expect(SaveShareJSONReader.parse(text) != nil, "many keys")
            return ContinuousClock.now - start
        }.min() ?? .zero
    }
    let fill = String(repeating: "x", count: 100), early = try best { "\($0)" + fill }, late = try best { fill + "\($0)" }
    try expect(late < early * 5, "keys that differ late take \(Int(late / early)) times as long as those that differ early")

    // Swift's own String comparison brings such a run into canonical order
    // first, in quadratic time: 64 KB of it would block a thread for seconds.
    func run(_ n: Int) -> String { String(repeating: "\u{301}", count: n) + String(repeating: "\u{316}", count: n) }
    // Compared with a plain name of the same size, so that the speed of the
    // machine does not matter; the best of three, so that a pause does not.
    func likePlain(_ n: Int, _ label: String, _ work: (String) async throws -> Data) async throws -> Data {
        var best = [Duration](repeating: .seconds(60), count: 2), answer = Data()
        for _ in 0..<3 {
            for (index, name) in [String(repeating: "x", count: run(n).utf8.count), run(n)].enumerated() {
                let start = ContinuousClock.now
                answer = try await work(name)
                best[index] = min(best[index], ContinuousClock.now - start)
            }
        }
        try expect(best[1] < best[0] * 20, "\(label) takes \(Int(best[1] / best[0])) times as long as a plain one")
        return answer
    }
    _ = try result(await likePlain(16_300, "a long request field name") { await rig.raw("{" + wire + ",\"" + $0 + "\":1}") })
    try kind(await likePlain(16_300, "a long operation name") {
        await rig.raw("{" + wire.replacingOccurrences(of: #""op":"status""#, with: "\"op\":\"" + $0 + "\"") + "}")
    }, "invalid_request", ("field","op"))
    _ = try result(await likePlain(65_500, "a long provider field name") { name in
        let member = "{\"" + name + "\":1," + String(fMember.dropFirst())
        rig.state.advance(6)
        rig.state.replace { e in sample(e == .member ? member : fInfo) }
        return try await rig.call()
    })
}

private func expectNoReason(_ data: Data) throws {
    try expect((try envelope(data)["error"] as? Obj)?["reason"] == nil, "no stale reason")
}

private func checkLateGeneration(_ dir: URL) async throws {
    let list = SaveShareEndpoint.list(parent:"0",page:1,size:100)
    for endpoint in [list, .member, .accountInfo] {
        for install in [false,true] {
            let r = CoreRig(dir), testedOp = endpoint == list ? "list_folders" : "status"
            if endpoint != .accountInfo { _ = try result(await r.call()); r.state.advance(6) }
            let holder = r.holder
            r.state.replace { e in
                if e == endpoint {
                    if install { holder.install("second=fake") } else { holder.clear() }
                }
                switch e { case .member: return sample(fMember); case .accountInfo: return sample(fInfo); default: return sample(fList) }
            }
            let answer = try await r.call(testedOp)
            try kind(answer, endpoint == list ? "not_signed_in" : "unknown_cause")
            try expectNoReason(answer)
            try expect(!String(decoding:answer,as:UTF8.self).contains("电影"), "late folder omitted")
            try expect(r.state.seen() == (endpoint == .accountInfo ? [.member,.accountInfo] : [endpoint]), "no call after generation change")
            if !install { holder.install("second=fake") }
            r.state.replace { e in e == .member ? sample(fMember) : sample(fInfo) }
            _ = try result(await r.call())
            try expect(r.state.seen() == [.member,.accountInfo], "late response was not cached")
        }
    }
}

private func checkAccountStoreGeneration() async throws {
    let dir = URL(fileURLWithPath: "/tmp/qsg-" + String(UUID().uuidString.prefix(15)), isDirectory: true)
    try expect(mkdir(dir.path, 0o700) == 0, "fresh account-store fixture")
    defer { try? FileManager.default.removeItem(at: dir) }
    let rig = CoreRig(dir)
    let lock = dir.appendingPathComponent(".SaveShare-Salt.json.lock")
    let fd = open(lock.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    try expect(fd >= 0, "create private salt lock")
    var openLock = true
    func releaseLock() {
        guard openLock else { return }
        openLock = false
        _ = flock(fd, LOCK_UN); _ = close(fd)
    }
    defer { releaseLock() }
    try expect(fchmod(fd, 0o600) == 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "hold fresh salt lock")
    async let pending = rig.call()
    do {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while rig.state.seen() != [.member, .accountInfo], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try expect(rig.state.seen() == [.member, .accountInfo], "account response reached offline fixture")
        // Let the validated account response enter first-time salt creation before switching accounts.
        try await Task.sleep(for: .milliseconds(100))
        rig.holder.install("second=fake")
    } catch { releaseLock(); throw error }
    releaseLock()
    let stale = try await pending
    try kind(stale, "unknown_cause"); try expectNoReason(stale)
    try expect(FileManager.default.fileExists(atPath: rig.salt.path), "first request actually entered salt derivation")
    let fresh = try result(await rig.call())
    try expect(fresh["signedIn"] as? Bool == true && fresh["accountId"] is String &&
               rig.state.seen() == [.member, .accountInfo, .member, .accountInfo],
               "new generation fetches its own account without reinstalling")
}

private func checkAccountSwitch(_ dir: URL) async throws {
    let list = SaveShareEndpoint.list(parent:"0",page:1,size:100)
    for first in ["status","list_folders"] {
        let r = CoreRig(dir)
        guard let a = try result(await r.call())["accountId"] as? String else { throw CoreCheck("A identity") }
        r.holder.install("second=fake")
        r.state.replace { e in
            switch e {
            case .member: return sample(fMember)
            case .accountInfo: return sample(#"{"success":true,"code":"OK","data":{"mobilekps":"second-fixture-user"}}"#)
            default: return sample(fList)
            }
        }
        guard let b = try result(await r.call(first))["accountId"] as? String else { throw CoreCheck("B identity") }
        try expect(b != a && r.state.seen() == (first == "status" ? [.member,.accountInfo] : [.accountInfo,list]),
                   "replaced account is independently resolved, \(first)")
        let second = first == "status" ? "list_folders" : "status"
        try expect(try result(await r.call(second))["accountId"] as? String == b, "both operations return B")
        let seen = r.state.seen()
        try kind(try await r.call("list_folders", ["expectedAccountId":a]), "account_mismatch")
        try expect(r.state.seen() == seen, "mismatched account does not list")
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func record() { lock.withLock { cancelled = true } }
    func observed() -> Bool { lock.withLock { cancelled } }
}

private func checkReturnDeadlines(_ dir: URL) async throws {
    let list = SaveShareEndpoint.list(parent:"0",page:1,size:100)
    // Change the holder only inside the intended in-flight provider call.
    for op in ["status","list_folders"] {
        for mode in [0,1,2] { // same generation, clear, install
            var limits = SaveShareLimits()
            limits.listTimeout = 0.2; limits.statusTimeout = op == "status" ? 0.2 : 1.8
            let r = CoreRig(dir, limits:limits)
            if op == "list_folders" { _ = try result(await r.call()) }
            let holder = r.holder, flag = CancellationFlag()
            r.state.replace { _ in
                if mode == 1 { holder.clear() }
                if mode == 2 { holder.install("second=fake") }
                do { try await Task.sleep(for:.seconds(1)) }
                catch { flag.record(); throw error }
                return sample(op == "status" ? fMember : fList)
            }
            let answer = try await r.call(op)
            if mode == 0 { try kind(answer,"unknown_cause",("reason","timeout")) }
            else {
                try kind(answer,op == "status" ? "unknown_cause" : "not_signed_in")
                try expectNoReason(answer)
            }
            for _ in 0..<100 where !flag.observed() { try await Task.sleep(for:.milliseconds(3)) }
            try expect(flag.observed() && r.state.seen() == [op == "status" ? .member : list],
                       "per-operation deadline cancels the intended fixture")
        }
    }
}

private func checkReadContract(_ dir: URL) async throws {
    let l = SaveShareLimits()
    // The types are written out: Swift 6.1 calls `==` between two such lists ambiguous.
    let readCounts: [Int] = [l.maxConnections,l.maxRequestBytes,l.maxResponseBytes,l.maxProviderBytes,l.maxReads,l.readRate]
    let expectedReadCounts: [Int] = [4,65_536,2_097_152,4_194_304,2,30]
    try expect(readCounts == expectedReadCounts, "wire size, concurrency and rate defaults")
    let readTimes: [TimeInterval] = [l.readWindow,l.statusCache,l.frameTimeout,l.idleTimeout,l.writeTimeout,l.statusTimeout,l.listTimeout]
    let expectedReadTimes: [TimeInterval] = [60,5,5,60,10,15,20]
    try expect(readTimes == expectedReadTimes, "time defaults")
    let times: [TimeInterval] = [l.inspectTimeout,l.folderCheckTimeout,l.folderSendTimeout,l.saveCheckTimeout,l.saveSendTimeout,l.saveListTimeout,
                                 l.pollInterval,l.writeWindow,l.refreshWindow,l.journalAge]
    let expectedTimes: [TimeInterval] = [30,10,10,30,90,30,0.5,60,60,86_400]
    try expect(times == expectedTimes, "time defaults of the later operations")
    let counts: [Int] = [l.inspectDepth,l.inspectPages,l.inspectItems,l.inspectTopLevelItems,l.saveRate,l.folderRate,l.refreshRate,l.pollFailures,
                         l.pathDepth,l.pathPages,l.folderPages,l.savedDepth,l.savedPages,l.savedFiles,l.journalBytes,l.recordBytes]
    let expectedCounts: [Int] = [8,20,500,100,6,12,10,3,16,20,10,8,20,500,1_048_576,262_144]
    try expect(counts == expectedCounts, "counts and sizes of the later operations")
    let r = CoreRig(dir)
    _ = try result(await r.raw(#"{"protocolVersion":1,"requestId":"r","token":"\#(fixtureToken)","op":"list_folders"}"#))
    try expect(r.state.seen() == [.accountInfo,.list(parent:"0",page:1,size:100)], "omitted params: list defaults")
    r.state.replace { _ in sample(fList) }
    let other = try result(await r.call("list_folders", ["parentFolderId":"f_2","page":3,"pageSize":7]))
    try expect(r.state.seen() == [.list(parent:"f_2",page:3,size:7)] && other["parentFolderId"] as? String == "f_2" &&
               other["page"] as? Int == 3 && other["hasMore"] as? Bool == false, "forwarding and page echo")
    let refusals = [(401,"{}","not_signed_in"),(200,#"{"code":31001}"#,"not_signed_in"),
                    (403,#"{"code":31001}"#,"not_signed_in"),(429,"{}","unknown_cause"),
                    (503,"{}","unknown_cause"),(200,#"{"code":77,"status":200}"#,"unknown_cause"),
                    (403,#"{"code":23018}"#,"unknown_cause")]
    for (http, body, target) in refusals {
        r.state.replace { _ in sample(body,http) }
        let answer = try await r.call("list_folders")
        try kind(answer,target)
        try expect(r.state.seen() == [.list(parent:"0",page:1,size:100)], "one list refusal, no retry")
        if http == 503 || (http == 403 && target == "unknown_cause") {
            let e = try envelope(answer)["error"] as? Obj
            try expect(e?["httpStatus"] as? Int == http && (http != 403 || e?["providerCode"] as? Int == 23018),
                       "structured provider companion fields")
        }
    }
    var small = SaveShareLimits(); small.maxResponseBytes = 110
    let limited = CoreRig(dir, limits:small)
    let id = "bound_19"
    let answer = await limited.raw(#"{"protocolVersion":1,"requestId":"\#(id)","token":"\#(fixtureToken)","op":"list_folders"}"#)
    try kind(answer, "unknown_cause", nil, id)
    try expect(limited.state.seen() == [.accountInfo,.list(parent:"0",page:1,size:100)], "size refusal follows valid list")
}

func runSaveShareCoreChecks() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("quark-save-share-core-"+UUID().uuidString,isDirectory:true)
    try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]); defer { try? fm.removeItem(at:dir) }
    try checkNames(); try checkHolder(); try checkCookieParity()
    let rig = CoreRig(dir)
    try await checkWire(rig); try await checkCredentials(rig); try await checkSuccessAndSalt(rig)
    try await checkProvider(dir); try await checkGeneration(dir); try await checkRateAndCancellation(dir)
    try await checkByteKeys(dir); try await checkLateGeneration(dir); try await checkAccountStoreGeneration()
    try await checkAccountSwitch(dir)
    try await checkReturnDeadlines(dir); try await checkReadContract(dir)
    print("Save-share core passed: 3430 engine vectors, 106 entities, wire order, offline provider, cookie generations, account ID, read rate and cancellation.")
}
