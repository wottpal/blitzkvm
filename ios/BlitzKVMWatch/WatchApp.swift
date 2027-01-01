import ApprovalKit
import SwiftUI
import UserNotifications
import WatchKit

@main
struct BlitzKVMWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    private let model = WatchModel.shared

    var body: some Scene {
        WindowGroup {
            Group {
                if let center = model.center {
                    RequestsView(center: center)
                } else {
                    ContentUnavailableView(model.keysError?.title ?? "", systemImage: "lock.slash", description: Text(model.keysError?.text ?? ""))
                }
            }
            .environment(model)
            .task(id: scenePhase) {
                if scenePhase == .active { await model.poll() }
            }
        }
        WKNotificationScene(controller: RequestNotification.self, category: AppConfig.approvableCategory)
        WKNotificationScene(controller: RequestNotification.self, category: AppConfig.category)
    }
}

/// The notification shows the whole request, however long, so it can be
/// answered right there.
final class RequestNotification: WKUserNotificationHostingController<RequestNotificationView> {
    private var content = UNNotificationContent()

    override func didReceive(_ notification: UNNotification) { content = notification.request.content }

    override var body: RequestNotificationView {
        func extra(_ key: String) -> String? { content.userInfo[key] as? String }
        return RequestNotificationView(title: content.title, text: content.body, detail: extra(AppConfig.detailKey),
                                       chain: extra(AppConfig.chainKey), warning: extra(AppConfig.warningKey))
    }
}

struct RequestNotificationView: View {
    let title: String, text: String
    let detail: String?, chain: String?, warning: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(text).font(.footnote).foregroundStyle(.secondary)
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
            }
            if let detail { Text(detail).font(.footnote) }
            if let chain { Text(chain).font(.caption2).foregroundStyle(.secondary) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The iPhone's notifications, answered here: the actions run in this app,
/// not on the iPhone, once it registers the category itself.
final class WatchDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = self
        Self.registerCategories()
    }

    /// Approve only on requests the iPhone checked and that need no
    /// password, and not for who wants to read every request to its end.
    /// Nothing before an owner admitted this Watch: once it registers a
    /// category, the actions no longer go to the iPhone.
    @MainActor static func registerCategories() {
        let admitted = WatchModel.shared.answersSomewhere
        guard registered?.admitted != admitted || registered?.readsToEnd != WatchModel.readsToEnd else { return }
        registered = (admitted, WatchModel.readsToEnd)
        let approve = UNNotificationAction(identifier: AppConfig.approveAction, title: "Approve", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: AppConfig.denyAction, title: "Deny", options: [.destructive, .authenticationRequired])
        UNUserNotificationCenter.current().setNotificationCategories(!admitted ? [] : [
            UNNotificationCategory(identifier: AppConfig.approvableCategory, actions: WatchModel.readsToEnd ? [deny] : [approve, deny],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: AppConfig.category, actions: [deny], intentIdentifiers: []),
        ])
    }

    @MainActor private static var registered: (admitted: Bool, readsToEnd: Bool)?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let named = content.userInfo[AppConfig.requestKey] as? String
        let id = named ?? String(response.notification.request.identifier.prefix { $0 != "." })
        let action = response.actionIdentifier
        // Not the async variant: it finishes off the main thread, where
        // watchOS stops the app.
        Task { @MainActor in
            await Self.handle(action, id: id, content: content)
            completionHandler()
        }
    }

    @MainActor private static func handle(_ action: String, id: String, content: UNNotificationContent) async {
        let model = WatchModel.shared
        let r = await model.request(id)
        switch action {
        case AppConfig.approveAction:
            if let r {
                guard !WatchModel.readsToEnd, shows(content, r) else {
                    model.path = [.request(id)]
                    return tell("Not Approved", "Open BlitzKVM to check this request and answer it there.")
                }
                await model.approve(r)
            }
            report("Not Approved", id, content, counted: ["approved", "done"])
        case AppConfig.denyAction:
            if let r { await model.deny(r) }
            report("Not Denied", id, content, counted: ["denied"])
        default:
            if r != nil { model.path = [.request(id)] }
        }
    }

    /// The wearer approves what the notification showed, so that must be
    /// what the request, as this Watch checked it, says.
    @MainActor private static func shows(_ content: UNNotificationContent, _ r: OpenRequest) -> Bool {
        guard let roster = WatchModel.shared.center?.roster(r.brokerID) else { return false }
        let text = NotificationText(request: r.verified, roster: roster, brokerID: r.brokerID)
        return text.approvable && text.isShown(by: content)
    }

    /// The notification is gone once answered: without this, an answer that
    /// went nowhere looks like one that worked.
    @MainActor private static func report(_ failure: String, _ id: String, _ content: UNNotificationContent, counted: [String]) {
        let r = WatchModel.shared.find(id)
        if let r, counted.contains(r.state) { return }
        guard let r else { return tell(failure, "This Watch didn't find “\(content.title)”. Answer it on your iPhone or Mac.") }
        if r.state == "pending", r.answered != nil {
            tell("Not Confirmed", "Your answer to “\(content.title)” was sent, but the JetKVM hasn't confirmed it.")
        } else {
            tell(failure, "“\(content.title)” ended, or your answer didn't get through. Open BlitzKVM to check.")
        }
    }

    private static func tell(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
