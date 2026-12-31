import ActivityKit
import UserNotifications
import Foundation
import Combine

@MainActor enum DeliveryActivity {
    static func show(language: String, computer: String, window: String, issue:(String)->Void) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { issue("实时活动已关闭，可在系统设置中开启。"); return }
        for old in Activity<StationActivity>.activities where old.content.state.watchedCount == nil { await old.end(nil, dismissalPolicy: .immediate) }
        let date = Date()
        let content = ActivityContent(state: StationActivity.ContentState(delivered: date), staleDate: date.addingTimeInterval(60))
        let receipt: Activity<StationActivity>
        do { receipt = try Activity.request(attributes: StationActivity(language: language, computer: computer, window: window), content:content) } catch { issue("系统未能展示实时活动。"); return }
        issue("")
        // The lock-screen entry represents a dated receipt even if iOS suspends the app.
        try? await Task.sleep(for: .seconds(20))
        await receipt.end(content, dismissalPolicy: .after(date.addingTimeInterval(60)))
    }
}

// This is also the on-device keychain format. Older versions only saved
// device, task and source. Window titles stay on this phone.
struct WatchedWindow: Codable, Equatable, Identifiable, Sendable {
    let device, task, source: String
    var title: String?
    var id: String { device + "/" + task }

    init(device: String, task: String, source: String, title: String? = nil) {
        self.device=device
        self.task=task
        self.source=String(source.prefix(40))
        let text=(title ?? "").replacingOccurrences(of:"Sharkode [a-f0-9]{32}",with:"",options:.regularExpression)
            .trimmingCharacters(in:.whitespacesAndNewlines)
        self.title=text.isEmpty || text == source ? nil : String(text.prefix(120))
    }
}

@MainActor final class WatchDirectory: ObservableObject {
    @Published private(set) var items: [WatchedWindow]=[]
    @Published private(set) var removing=Set<String>()
    enum Problem: String {
        case cancellation="未能取消的窗口已保留，可再次点击取消关注。"
        case offline="暂时无法核对关注状态，正在显示本机记录。"
    }
    @Published private(set) var problem: Problem?
    private(set) var owner: String?
    private(set) var revision=0
    private var session=UUID()
    private var checking=UUID()

    func load(_ account:String?, _ saved:[WatchedWindow]) {
        session=UUID()
        checking=UUID()
        removing=[]
        problem=nil
        owner=account
        var seen=Set<String>()
        items=saved.filter {seen.insert($0.id).inserted}
        revision += 1
    }

    @discardableResult func record(_ item:WatchedWindow,active:Bool)->Bool {
        var next=items
        if let i=next.firstIndex(where:{$0.id==item.id}) {
            if active {
                var updated=item
                if updated.title==nil {updated.title=next[i].title}
                if updated==next[i] {return false}
                next[i]=updated
            } else {next.remove(at:i)}
        } else if active {next.append(item)}
        else {return false}
        replace(next)
        return true
    }

    func replace(_ next:[WatchedWindow]) {
        guard items != next else{return}
        revision += 1
        items=next
        if next.isEmpty {problem=nil}
    }

    // Both calls use the original task handle, never a current window index.
    // Keep failed rows so an offline phone can retry without losing the handle.
    typealias Request = @Sendable (WatchedWindow, String) async throws -> Data
    func update(_ selection:[WatchedWindow], cancel:Bool, report:Bool, request:@escaping Request) async -> Bool {
        guard removing.isEmpty else{return false}
        let targets=selection.filter{items.contains($0)}
        let run=UUID(), login=session, start=revision
        checking=run
        guard !targets.isEmpty else{return false}
        if cancel {removing=Set(targets.map(\.id))}
        if report {problem=nil}
        defer {if cancel && session==login {removing=[]}}
        var gone=Set<String>(), failed=false
        await withTaskGroup(of:(String,Bool?).self) { group in
            func submit(_ item:WatchedWindow) {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let data=try await request(item,cancel ? "cancel":"status")
                        if cancel {return (item.id,false)}
                        return (item.id,try JSONDecoder().decode([String:Bool].self,from:data)["active"])
                    } catch {return (item.id,nil)}
                }
            }
            var pending=targets.makeIterator()
            for _ in 0..<4 {if let item=pending.next() {submit(item)}}
            for await (id,active) in group {
                guard session==login, checking==run, !Task.isCancelled else {group.cancelAll();break}
                if active==false {gone.insert(id)}
                if active==nil {failed=true}
                if let item=pending.next() {submit(item)}
            }
        }
        guard session==login, checking==run, !Task.isCancelled, cancel || revision==start else{return false}
        if report && failed {problem=cancel ? .cancellation : .offline}
        let before=items
        replace(items.filter{!gone.contains($0.id)})
        return items != before
    }
}

// A command receipt has its own lifetime and must survive clearing watches.
@MainActor enum WatchIsland {
    private typealias Item=WatchedWindow
    static let directory=WatchDirectory()
    private static var owner:String? {directory.owner}
    private static var entries:[Item] {directory.items}
    private static var names:[String:String]=[:]
    private static var language=""
    private static var enabled=false
    private static var rendering:Task<Void,Never>?
    private static var tokenObserver:Task<Void,Never>?
    private static var registration:Task<Void,Never>?
    private static var accountSession:CloudAccount?
    #if DEBUG
    private static var diagnostics:Task<Void,Never>?
    private static func trace(_ line:String) {
        let file=URL.cachesDirectory.appending(path:"IslandState.log")
        let prior=(try? String(contentsOf:file,encoding:.utf8)) ?? ""
        try? (String(prior.suffix(1600))+"\n"+String(Int(Date().timeIntervalSince1970))+" "+line)
            .write(to:file,atomically:true,encoding:.utf8)
    }
    #endif

    // ActivityKit tokens are per activity and can rotate while it is running.
    private static func observe(_ activity:Activity<StationActivity>) {
        tokenObserver?.cancel()
        registration?.cancel()
        #if DEBUG
        diagnostics?.cancel()
        diagnostics=Task {
            for await item in activity.contentUpdates {
                guard !Task.isCancelled else{return}
                trace("content "+(item.state.eventKind ?? "none"))
            }
        }
        #endif
        tokenObserver=Task {
            var latest: Data?
            if let token=activity.pushToken {
                latest=token
                register(activity, token)
            }
            for await token in activity.pushTokenUpdates {
                guard !Task.isCancelled else {return}
                if token != latest {
                    latest=token
                    register(activity,token)
                }
            }
        }
    }

    private static func register(_ activity:Activity<StationActivity>,_ token:Data) {
        guard let user=accountSession,enabled,!entries.isEmpty else{return}
        let snapshot=entries
        let live=token.map{String(format:"%02x",$0)}.joined()
        let start=activity.content.state.delivered.timeIntervalSinceReferenceDate
        registration?.cancel()
        registration=Task {
            var pending=snapshot
            for delay in [0,2,8,30] {
                if delay>0 {do {try await Task.sleep(for:.seconds(delay))}catch{return}}
                let alert=WatchNotifications.registration.token
                guard !alert.isEmpty else{continue}
                let island:[String:Any]=["liveToken":live,"count":snapshot.count,"started":start]
                let fields:[String:Any]=["token":alert,"environment":WatchNotifications.environment,"island":island]
                guard let data=try? JSONSerialization.data(withJSONObject:fields) else{return}
                var retry:[Item]=[]
                for item in pending {
                    guard !Task.isCancelled,activity.activityState == .active else{return}
                    do { _=try await user.post("watch/"+item.device+"/"+item.task+"/island",data:data,timeout:6) }
                    catch {retry.append(item)}
                }
                if retry.isEmpty {return}
                pending=retry
            }
            if !Task.isCancelled {NSLog("Island registration pending for %d windows",pending.count)}
        }
    }

    static func received(device:String,task:String,kind:String,id:String,source:String) async {
        guard enabled, let item=entries.first(where:{$0.device==device && $0.task==task}),
              let activity=Activity<StationActivity>.activities.first(where:{$0.content.state.watchedCount != nil && $0.activityState == .active}) else{return}
        var state=activity.content.state
        guard state.eventID != id else{return}
        let now = Int(Date().timeIntervalSince1970)
        let attention = ["approval","input_required"]
        if let previous = state.eventTask, previous != item.id,
           entries.contains(where: { $0.id == previous }),
           attention.contains(state.eventKind ?? ""), !attention.contains(kind),
           (state.eventAt ?? 0) > now - 900 { return }
        state.eventTask = item.id
        state.eventAt = now
        state.eventKind=kind
        state.eventID=id
        state.eventSource=source.isEmpty ? item.source : source
        await activity.update(ActivityContent(state:state,staleDate:nil))
    }

    static func record(_ account:String,_ device:String,_ task:String,_ target:WindowTarget?,_ active:Bool) {
        guard account==owner else{return}
        let item=Item(device:device,task:task,source:target?.app ?? "",title:target?.title)
        if directory.record(item,active:active) {save();render()}
        else if active {render()}
    }

    static func reconcile(_ account:String, cancel:[WatchedWindow]?=nil, report:Bool=true) async {
        guard account==owner,let user=accountSession else{return}
        let changed=await directory.update(cancel ?? entries,cancel:cancel != nil,report:report) { item, op in
            try await user.post("watch/"+item.id+"/"+op,data:Data("{}".utf8),timeout:6)
        }
        guard owner==account,!Task.isCancelled else{return}
        if changed {save()}
        // Rebuild from the same list even if a late push restored an obsolete
        // count or an activity outlived the last saved entry.
        if changed || report {
            render()
            await rendering?.value
        }
    }

    private static func save() {
        if let owner {try? SecureStore.save(entries,"island/"+owner)}
    }

    static func sync(_ model:PhoneModel,enabled:Bool,language:String) async {
        let account=model.historyAccount
        #if DEBUG
        for a in Activity<StationActivity>.activities {
            trace("sync "+(a.content.state.eventKind ?? "none")+" count "+String(a.content.state.watchedCount ?? 0))
        }
        #endif
        if account != owner {
            directory.load(account,account.flatMap{SecureStore.read([Item].self,"island/"+$0)} ?? [])
        }
        accountSession=model.account
        self.enabled=enabled
        self.language=language
        names=[:]
        for pc in model.computers {names[pc.id.lowercased()]=pc.displayName}
        directory.replace(entries.filter{names[$0.device] != nil})
        save()
        render()
        guard enabled,let account,model.account != nil else{return}
        // An alert can arrive while the system throttles the separate live
        // update. Recover only notifications for a currently watched task.
        let delivered=await UNUserNotificationCenter.current().deliveredNotifications()
        guard !Task.isCancelled,owner==account else{return}
        if let activity=Activity<StationActivity>.activities.first(where:{$0.content.state.watchedCount != nil}),
           activity.content.state.eventID == nil {
            for notice in delivered.sorted(by:{$0.date>$1.date}) where notice.date >= activity.content.state.delivered {
                let info=notice.request.content.userInfo
                guard let device=info["device"] as? String,let task=info["task"] as? String,
                      let kind=info["kind"] as? String,let id=info["eventID"] as? String,
                      entries.contains(where:{$0.device==device && $0.task==task}) else{continue}
                await received(device:device,task:task,kind:kind,id:id,source:info["source"] as? String ?? "")
                break
            }
        }
        while !Task.isCancelled {
            guard owner==account else{return}
            await reconcile(account,report:false)
            do {try await Task.sleep(for:.seconds(90))} catch {return}
        }
    }

    private static func render() {
        rendering?.cancel()
        registration?.cancel()
        tokenObserver?.cancel()
        rendering=Task {
            let watches=Activity<StationActivity>.activities.filter{$0.content.state.watchedCount != nil}
            let visible=enabled && !entries.isEmpty && ActivityAuthorizationInfo().areActivitiesEnabled
            let current=watches.first{ $0.attributes.supportsUpdates == true && $0.attributes.language==language && $0.activityState == .active }
            for old in watches where !visible || old.id != current?.id {
                await old.end(nil,dismissalPolicy:.immediate)
            }
            guard visible,!Task.isCancelled else{return}
            var apps:[String]=[], devices:[String]=[]
            for item in entries.reversed() {
                if !item.source.isEmpty,!apps.contains(item.source) {apps.append(item.source)}
                if let name=names[item.device],!devices.contains(name) {devices.append(name)}
            }
            let previous=current?.content.state
            let keepEvent=previous?.watchedCount==entries.count && previous?.eventID != nil && (previous?.eventTask == nil || entries.contains { $0.id == previous?.eventTask })
            let state=StationActivity.ContentState(delivered:previous?.delivered ?? Date(),
                watchedCount:entries.count,sources:apps.prefix(3).joined(separator:" · "),
                devices:String(devices.joined(separator:" · ").prefix(64)), polished:previous?.polished,
                eventKind:keepEvent ? previous?.eventKind : nil,eventID:keepEvent ? previous?.eventID : nil,
                eventSource:keepEvent ? previous?.eventSource : nil,
                eventTask:keepEvent ? previous?.eventTask : nil,eventAt:keepEvent ? previous?.eventAt : nil)
            let content=ActivityContent(state:state,staleDate:nil)
            if let current {
                if current.content.state != state {await current.update(content)}
                if !Task.isCancelled {observe(current)}
            } else {
                do {
                    let activity=try Activity.request(attributes:StationActivity(supportsUpdates:true,language:language,computer:"",window:""),content:content,pushType:.token)
                    observe(activity)
                }
                catch { NSLog("Watch activity unavailable: %@",error.localizedDescription) }
            }
        }
    }
}
