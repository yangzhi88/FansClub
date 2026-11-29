// FansClub — 粉丝灯牌查询 (iOS 复刻版)
// 单文件工程:查指定主播粉丝团成员的灯牌等级。
// 数据链路与原版安卓 App 一致:抖音 webcast 接口 club_user_list(需登录态)。
// 登录通过内置 WebView 打开抖音网页版完成, Cookie 只保存在本机。

import SwiftUI
import WebKit
import UIKit

@main
struct FansClubApp: App {
    @StateObject private var jar = CookieJar()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(jar)
        }
    }
}

// MARK: - Cookie 管理(登录态)

final class CookieJar: ObservableObject {
    @Published var isLoggedIn = false
    private let storeKey = "douyin_cookies_v1"

    init() {
        restore()
        refresh()
    }

    private var storage: HTTPCookieStorage { .shared }

    func refresh() {
        isLoggedIn = cookieValue("sessionid") != nil || cookieValue("sid_tt") != nil
    }

    func cookieValue(_ name: String) -> String? {
        (storage.cookies ?? []).first {
            $0.name == name && $0.domain.contains("douyin")
        }?.value
    }

    /// 把 WebView 里的抖音 Cookie 同步到 URLSession 共用的存储里
    func adopt(webCookies: [HTTPCookie]) {
        for c in webCookies where c.domain.contains("douyin") {
            storage.setCookie(c)
        }
        persist()
        refresh()
    }

    func persist() {
        let arr: [[String: String]] = (storage.cookies ?? [])
            .filter { $0.domain.contains("douyin") }
            .map { ["name": $0.name, "value": $0.value, "domain": $0.domain, "path": $0.path] }
        UserDefaults.standard.set(arr, forKey: storeKey)
    }

    private func restore() {
        guard let arr = UserDefaults.standard.array(forKey: storeKey) as? [[String: String]] else { return }
        for d in arr {
            guard let name = d["name"], let value = d["value"] else { continue }
            if let c = HTTPCookie(properties: [
                .name: name, .value: value,
                .domain: d["domain"] ?? ".douyin.com",
                .path: d["path"] ?? "/"
            ]) {
                storage.setCookie(c)
            }
        }
    }

    func logout() {
        for c in storage.cookies ?? [] where c.domain.contains("douyin") {
            storage.deleteCookie(c)
        }
        UserDefaults.standard.removeObject(forKey: storeKey)
        WKWebsiteDataStore.default().removeData(
            ofTypes: [WKWebsiteDataTypeCookies],
            modifiedSince: Date(timeIntervalSince1970: 0)) {}
        refresh()
    }
}

// MARK: - JSON 小工具(宽容解析,抖音接口字段经常变)

func asDict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
func asArr(_ v: Any?) -> [Any]? { v as? [Any] }
func asStr(_ v: Any?) -> String? {
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}
func asInt(_ v: Any?) -> Int {
    if let n = v as? NSNumber { return n.intValue }
    if let s = v as? String { return Int(s) ?? 0 }
    return 0
}
func firstURL(_ v: Any?) -> String? {
    guard let d = asDict(v), let list = asArr(d["url_list"]) else { return nil }
    return list.compactMap { asStr($0) }.first
}
/// 在任意嵌套结构里找 owner 对象(含 sec_uid 的那个)
func findOwner(_ v: Any?) -> [String: Any]? {
    if let d = asDict(v) {
        if let o = asDict(d["owner"]), asStr(o["sec_uid"]) != nil { return o }
        for val in d.values { if let r = findOwner(val) { return r } }
    } else if let a = asArr(v) {
        for val in a { if let r = findOwner(val) { return r } }
    }
    return nil
}

// MARK: - 数据模型

struct Anchor: Equatable {
    var secUid: String
    var uid: String = ""
    var nickname: String = ""
    var avatarURL: String = ""
    var roomId: String = ""
    var roomTitle: String = ""
    var isLive: Bool = false
}

struct ClubMember: Identifiable {
    var id: String
    var nickname: String
    var avatarURL: String = ""
    var douyinId: String = ""
    var uid: String = ""
    var level: Int = 0
    var score: Int = 0
    var gender: Int = 0
    var joinYear: String = ""
}

struct ClubResult {
    var clubName: String = ""
    var totalFans: Int = 0
    var activeFans: Int = 0
    var todayNew: Int = 0
    var members: [ClubMember] = []
}

enum APIError: LocalizedError {
    case badInput(String)
    case needLogin
    case douyin(Int, String)
    case network(String)
    var errorDescription: String? {
        switch self {
        case .badInput(let m): return m
        case .needLogin: return "登录已失效,请重新登录抖音"
        case .douyin(let code, let m): return "抖音接口返回 \(code)\(m.isEmpty ? "" : ":\(m)")"
        case .network(let m): return "网络错误:\(m)"
        }
    }
}

// MARK: - 抖音接口

final class DouyinAPI {
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    private let session: URLSession = .shared
    private let jar: CookieJar

    init(jar: CookieJar) { self.jar = jar }

    private func get(_ urlStr: String, referer: String = "https://live.douyin.com/") async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: urlStr) else { throw APIError.badInput("链接格式不对") }
        var req = URLRequest(url: url)
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.timeoutInterval = 25
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw APIError.network("无响应") }
            return (data, http)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.network(error.localizedDescription)
        }
    }

    private func getJSON(_ urlStr: String, referer: String = "https://live.douyin.com/") async throws -> [String: Any] {
        let (data, _) = try await get(urlStr, referer: referer)
        let obj = try? JSONSerialization.jsonObject(with: data)
        guard let dict = asDict(obj) else { throw APIError.network("接口返回异常(非 JSON)") }
        return dict
    }

    /// 游客引导:访问直播首页拿 ttwid 等游客 Cookie
    func bootstrap() async {
        _ = try? await get("https://live.douyin.com/")
    }

    private var commonParams: String {
        "aid=6383&device_platform=web&browser_language=zh-CN&browser_platform=Win32" +
        "&browser_name=Chrome&browser_version=126.0.0.0&os_name=Windows&os_version=10" +
        "&screen_width=1920&screen_height=1080"
    }

    // MARK: 解析主播

    func resolveAnchor(rawInput: String) async throws -> Anchor {
        var input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { throw APIError.badInput("先粘贴主播链接") }

        // 短链接先跟随跳转,拿最终地址再分类
        if input.contains("v.douyin.com") || input.contains("v.iesdouyin.com"),
           let url = extractURL(input) {
            let (_, resp) = try await get(url.absoluteString)
            if let final = resp.url?.absoluteString { input = final }
        }

        var secUid: String?
        var webRid: String?

        if let m = firstMatch("MS4w[0-9A-Za-z_\\-]{10,}", in: input) {
            secUid = m
        } else if let m = firstMatch("live\\.douyin\\.com/(\\d+)", in: input, group: 1) {
            webRid = m
        } else if let m = firstMatch("douyin\\.com/user/([0-9A-Za-z_\\-]+)", in: input, group: 1) {
            secUid = m
        } else if input.range(of: "^\\d{4,}$", options: .regularExpression) != nil {
            webRid = input
        }

        if secUid == nil, let rid = webRid {
            secUid = try await secUidFromLiveRoom(webRid: rid)
        }
        guard let sec = secUid else {
            throw APIError.badInput("没能解析出主播。请粘贴主播的「主页链接」或「直播间链接」;主播未开播时直播间链接可能解析不到,用主页链接。")
        }

        var anchor = Anchor(secUid: sec)
        // 房间/主播基础信息(游客可查)
        if let room = try? await infoByUser(sec: sec) {
            anchor.roomId = asStr(room["id_str"]) ?? ""
            anchor.roomTitle = asStr(room["title"]) ?? ""
            anchor.uid = asStr(room["owner_user_id"]) ?? ""
            let status = asInt(room["status"])
            let finish = asInt(room["finish_time"])
            anchor.isLive = status != 2 && finish == 0
            if let owner = asDict(room["owner"]) {
                anchor.nickname = asStr(owner["nickname"]) ?? ""
                anchor.avatarURL = firstURL(owner["avatar_thumb"]) ?? ""
                if anchor.uid.isEmpty { anchor.uid = asStr(owner["id_str"]) ?? "" }
            }
        }
        // 昵称头像兜底:个人资料接口
        if anchor.nickname.isEmpty, let p = try? await profile(sec: sec) {
            anchor.nickname = asStr(p["nickname"]) ?? anchor.nickname
            if anchor.avatarURL.isEmpty {
                anchor.avatarURL = firstURL(p["avatar_thumb"]) ?? firstURL(p["avatar_medium"]) ?? ""
            }
            if anchor.uid.isEmpty { anchor.uid = asStr(p["id_str"]) ?? "" }
        }
        if anchor.nickname.isEmpty { anchor.nickname = "主播" }
        return anchor
    }

    private func secUidFromLiveRoom(webRid: String) async throws -> String? {
        let url = "https://live.douyin.com/webcast/room/web/enter/?web_rid=\(webRid)&enter_source=&is_need_double_stream=false&\(commonParams)"
        let root = try await getJSON(url)
        // 只在「进入的房间」范围内找主播,避免误匹配推荐房间(similar_rooms)
        let data = asDict(root["data"])
        if let arr = asArr(data?["data"]), let first = arr.first, let o = findOwner(first) {
            return asStr(o["sec_uid"])
        }
        if let room = asDict(data?["room"]), let o = findOwner(room) {
            return asStr(o["sec_uid"])
        }
        if let o = asDict(data?["owner"]), asStr(o["sec_uid"]) != nil {
            return asStr(o["sec_uid"])
        }
        return nil
    }

    private func infoByUser(sec: String) async throws -> [String: Any]? {
        let url = "https://live.douyin.com/webcast/room/info_by_user/?sec_user_id=\(sec)&\(commonParams)"
        let root = try await getJSON(url)
        return asDict(root["data"])
    }

    private func profile(sec: String) async throws -> [String: Any]? {
        let url = "https://live.douyin.com/webcast/user/profile/?sec_user_id=\(sec)&\(commonParams)"
        let root = try await getJSON(url)
        let data = asDict(root["data"])
        if let up = asDict(data?["user_profile"]), let base = asDict(up["base_info"]) { return base }
        if let ui = asDict(data?["user_info"]) { return ui }
        return data
    }

    // MARK: 粉丝团成员(查灯牌核心,需登录)

    func fetchClub(anchor: Anchor, progress: @escaping (Int) -> Void) async throws -> ClubResult {
        guard jar.isLoggedIn else { throw APIError.needLogin }
        var anchorUid = anchor.uid
        if anchorUid.isEmpty, let p = try? await profile(sec: anchor.secUid) {
            anchorUid = asStr(p["id_str"]) ?? asStr(p["uid"]) ?? asStr(p["id"]) ?? ""
        }
        guard !anchorUid.isEmpty else {
            throw APIError.badInput("没拿到主播 UID,换主播主页链接再试")
        }
        let msToken = (jar.cookieValue("msToken") ?? "")
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        var result = ClubResult()
        var all: [ClubMember] = []
        var seen = Set<String>()
        let count = 100
        var offset = 0
        var useType = true
        var pages = 0

        while pages < 60 {
            pages += 1
            var q = "anchor_id=\(anchorUid)&sec_anchor_id=\(anchor.secUid)"
            if useType { q += "&type=active" }
            q += "&offset=\(offset)&count=\(count)&msToken=\(msToken)" +
                 "&aid=6383&app_name=douyin_web&live_id=1&device_platform=web&language=zh&source=1"
            let url = "https://live.douyin.com/webcast/fansclub/club_user_list/?" + q
            let root = try await getJSON(url)
            let code = asInt(root["status_code"])
            if code == 20003 { throw APIError.needLogin }
            if code != 0 {
                // type 参数不被接受时,去掉重试一次
                if useType && pages == 1 { useType = false; pages = 0; continue }
                let msg = asStr(asDict(root["data"])?["message"]) ?? asStr(root["message"]) ?? ""
                throw APIError.douyin(code, msg)
            }
            let data = asDict(root["data"]) ?? [:]
            if pages == 1 || result.clubName.isEmpty {
                if let ci = asDict(data["club_info"]) {
                    result.clubName = asStr(ci["club_name"]) ?? asStr(ci["name"]) ?? result.clubName
                    result.totalFans = asInt(ci["total_fans_count"])
                    result.activeFans = asInt(ci["active_fans_count"])
                    result.todayNew = asInt(ci["today_new_fans_count"])
                }
            }
            let list = asArr(data["club_user_list"]) ?? asArr(data["list"]) ?? []
            var pageMembers: [ClubMember] = []
            for item in list {
                guard let m = parseMember(item) else { continue }
                if seen.insert(m.id).inserted { pageMembers.append(m) }
            }
            all.append(contentsOf: pageMembers)
            progress(all.count)
            if list.count < count { break }
            offset += list.count
        }
        result.members = all.sorted {
            $0.level != $1.level ? $0.level > $1.level : $0.score > $1.score
        }
        return result
    }

    private func parseMember(_ item: Any) -> ClubMember? {
        guard let d = asDict(item) else { return nil }
        let user = asDict(d["user_info"]) ?? asDict(d["user"]) ?? d
        let fc = asDict(d["user_fansclub_info"]) ?? asDict(d["fans_club_info"]) ??
                 asDict(user["fans_club"]) ?? asDict(d["fans_club"]) ?? [:]
        let uid = asStr(user["id_str"]) ?? asStr(user["uid"]) ?? ""
        let nick = asStr(user["nickname"]) ?? "匿名"
        var level = asInt(fc["level"])
        if level == 0 { level = asInt(fc["fans_club_level"]) }
        let score = asInt(fc["score"] ?? fc["intimacy_score"] ?? fc["fans_score"] ?? fc["intimacy"])
        var joinYear = ""
        let jt = asInt(fc["join_time"] ?? fc["create_time"] ?? fc["enter_time"])
        if jt > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(jt > 9_999_999_999 ? jt / 1000 : jt))
            let f = DateFormatter(); f.dateFormat = "yyyy"
            joinYear = f.string(from: date)
        }
        return ClubMember(
            id: uid.isEmpty ? nick + "-\(score)-\(level)" : uid,
            nickname: nick,
            avatarURL: firstURL(user["avatar_thumb"]) ?? firstURL(user["avatar_medium"]) ?? "",
            douyinId: asStr(user["display_id"]) ?? asStr(user["short_id"]) ?? "",
            uid: uid,
            level: level,
            score: score,
            gender: asInt(user["gender"]),
            joinYear: joinYear
        )
    }

    // MARK: 工具

    private func extractURL(_ text: String) -> URL? {
        guard let m = firstMatch("https?://[^\\s，。]+", in: text) else { return nil }
        return URL(string: m)
    }

    private func firstMatch(_ pattern: String, in text: String, group: Int = 0) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: range),
              m.numberOfRanges > group,
              let r = Range(m.range(at: group), in: text) else { return nil }
        return String(text[r])
    }
}

// MARK: - 主界面

struct ContentView: View {
    @EnvironmentObject var jar: CookieJar
    @State private var input = ""
    @State private var anchor: Anchor?
    @State private var club: ClubResult?
    @State private var resolving = false
    @State private var scanning = false
    @State private var progressCount = 0
    @State private var errorText: String?
    @State private var showLogin = false
    @State private var searchText = ""

    private var api: DouyinAPI { DouyinAPI(jar: jar) }

    private var filteredMembers: [ClubMember] {
        let ms = club?.members ?? []
        if searchText.isEmpty { return ms }
        return ms.filter {
            $0.nickname.localizedCaseInsensitiveContains(searchText) ||
            $0.douyinId.localizedCaseInsensitiveContains(searchText) ||
            $0.uid.contains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Circle()
                            .fill(jar.isLoggedIn ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        Text(jar.isLoggedIn ? "抖音已登录" : "未登录抖音(查询成员前需登录一次)")
                            .font(.subheadline)
                        Spacer()
                        if jar.isLoggedIn {
                            Button("退出") { jar.logout(); club = nil }
                                .font(.subheadline)
                        } else {
                            Button("去登录") { showLogin = true }
                                .font(.subheadline).bold()
                        }
                    }
                }

                Section("查灯牌") {
                    TextField("粘贴主播主页链接 / 直播间链接", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task { await runQuery() }
                    } label: {
                        HStack {
                            if resolving || scanning { ProgressView() }
                            Text(scanning ? "扫描中…已拉取 \(progressCount) 人" : "查询粉丝团灯牌")
                        }
                    }
                    .disabled(resolving || scanning || input.isEmpty)
                    if let e = errorText {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                    Text("支持:主页链接、直播间链接、分享短链接、sec_user_id。成员名单按灯牌等级排序,上方搜索框可按昵称/抖音号找人。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if let a = anchor {
                    Section("主播") {
                        HStack(spacing: 12) {
                            avatarView(a.avatarURL, size: 46)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(a.nickname).font(.headline)
                                Text("UID \(a.uid.isEmpty ? "-" : a.uid)")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(a.isLive ? "直播中 · \(a.roomTitle)" : "未开播")
                                    .font(.caption)
                                    .foregroundStyle(a.isLive ? .green : .secondary)
                            }
                        }
                        if let c = club, !c.clubName.isEmpty || c.totalFans > 0 {
                            Text("粉丝团「\(c.clubName)」 总成员 \(c.totalFans) · 活跃 \(c.activeFans) · 今日新增 \(c.todayNew)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if jar.isLoggedIn && !scanning {
                            Button("重新扫描成员") { Task { await runScan(a) } }
                                .font(.subheadline)
                        }
                    }
                }

                if let c = club {
                    Section("成员 (\(filteredMembers.count)/\(c.members.count))") {
                        TextField("搜昵称 / 抖音号 / UID", text: $searchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ForEach(filteredMembers) { m in
                            HStack(spacing: 10) {
                                avatarView(m.avatarURL, size: 38)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.nickname).font(.subheadline).lineLimit(1)
                                    Text(memberSub(m))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text("Lv.\(m.level)")
                                        .font(.caption).bold()
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(levelColor(m.level), in: Capsule())
                                        .foregroundStyle(.white)
                                    if m.score > 0 {
                                        Text("亲密度 \(m.score)")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("粉丝灯牌查询")
            .sheet(isPresented: $showLogin) { LoginView() }
            .onChange(of: jar.isLoggedIn) { logged in
                if logged, let a = anchor, club == nil, !scanning {
                    Task { await runScan(a) }
                }
            }
        }
    }

    private func memberSub(_ m: ClubMember) -> String {
        var parts: [String] = []
        if !m.douyinId.isEmpty { parts.append("抖音号 \(m.douyinId)") }
        if !m.uid.isEmpty { parts.append("UID \(m.uid)") }
        if !m.joinYear.isEmpty { parts.append("\(m.joinYear) 入团") }
        return parts.joined(separator: " · ")
    }

    private func levelColor(_ l: Int) -> Color {
        switch l {
        case 30...: return .orange
        case 20...29: return .purple
        case 10...19: return .blue
        case 5...9: return .teal
        default: return .gray
        }
    }

    @ViewBuilder
    private func avatarView(_ url: String, size: CGFloat) -> some View {
        if let u = URL(string: url), !url.isEmpty {
            AsyncImage(url: u) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.gray.opacity(0.25)
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        } else {
            Circle().fill(Color.gray.opacity(0.25)).frame(width: size, height: size)
        }
    }

    private func runQuery() async {
        resolving = true
        errorText = nil
        club = nil
        await api.bootstrap()
        do {
            let a = try await api.resolveAnchor(rawInput: input)
            anchor = a
            resolving = false
            if jar.isLoggedIn {
                await runScan(a)
            } else {
                errorText = "主播已解析。登录抖音后即可拉取成员灯牌(只需登录一次)。"
                showLogin = true
            }
        } catch {
            resolving = false
            errorText = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func runScan(_ a: Anchor) async {
        scanning = true
        progressCount = 0
        errorText = nil
        do {
            let r = try await api.fetchClub(anchor: a) { n in
                DispatchQueue.main.async { progressCount = n }
            }
            club = r
            if r.members.isEmpty {
                errorText = "没拉到成员(粉丝团为空,或被抖音风控截断,稍后再试)。"
            }
        } catch let e as APIError {
            if case .needLogin = e { showLogin = true }
            errorText = e.errorDescription
        } catch {
            errorText = error.localizedDescription
        }
        scanning = false
    }
}

// MARK: - 登录(内置 WebView 打开抖音网页版)

struct LoginView: View {
    @EnvironmentObject var jar: CookieJar
    @Environment(\.dismiss) private var dismiss
    private let timer = Timer.publish(every: 2.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("在页面里点「登录」,用手机号验证码登录你的抖音号。登录成功后会自动返回,登录态只存在本机。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(10)
                DouyinWebView()
            }
            .navigationTitle("登录抖音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("已登录完成") { checkCookies() }
                }
            }
            .onReceive(timer) { _ in checkCookies() }
        }
    }

    private func checkCookies() {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            let has = cookies.contains { $0.name == "sessionid" && $0.domain.contains("douyin") }
            if has {
                jar.adopt(webCookies: cookies)
                dismiss()
            }
        }
    }
}

struct DouyinWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.customUserAgent = DouyinAPI.ua
        if let url = URL(string: "https://live.douyin.com/") {
            web.load(URLRequest(url: url))
        }
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
