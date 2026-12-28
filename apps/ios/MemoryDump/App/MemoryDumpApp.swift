import SwiftUI
import UserNotifications
import os

@main
struct MemoryDumpApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(delegate.app)
        .environment(delegate.app.router)
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await delegate.app.becameActive() } }
      if phase == .background { delegate.app.wentToBackground() }
    }
  }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  let app = AppModel()

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    Signpost.event("Launched")
    UNUserNotificationCenter.current().delegate = self
    LocalAlerts.registerCategories()
    Theme.styleNavigationBars()
    if app.session?.user.aiConsentAt != nil { Task { await app.registerForPush() } }
    // iOS starts the app in the background when a watched place is reached;
    // the watch has to be listening again for the event to arrive.
    if app.session != nil { Task { await NearbyAlerts.shared.resume() } }
    return true
  }

  // On the main actor, not nonisolated: Swift calls the system's completion
  // handler where this returns, and UIKit's handler aborts the app when it
  // runs off the main thread (`_performBlockAfterCATransactionCommitSynchronizes`).
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    let request = response.notification.request
    let identifier = request.identifier
    let item = (request.content.userInfo[LocalAlerts.itemKey] as? String).flatMap(UUID.init)
    let at = (request.content.userInfo[Reminders.atKey] as? Double).map(Date.init(timeIntervalSince1970:))
    let action = response.actionIdentifier
    await app.handleNotification(identifier: identifier, item: item, at: at, action: action)
  }

  func application(
    _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    app.didReceivePushToken(deviceToken)
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }
}

struct RootView: View {
  @Environment(AppModel.self) private var app
  @AppStorage(Appearance.key) private var appearance = Appearance.system

  var body: some View {
    ZStack {
      if app.session == nil {
        Palette.ground
          .ignoresSafeArea()
          .allowsHitTesting(false)
          .zIndex(1)
          .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.17).delay(0.055))))
        SignInView()
          .zIndex(2)
          .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.07))))
      } else {
        MainTabs()
          .transition(.identity)
          .sheet(isPresented: Binding(get: { app.asksForConsent && !app.isArriving }, set: { app.asksForConsent = $0 })) {  // stays open on show: closing it would answer Not Now for the person
            ConsentView()
          }
          .sheet(item: Binding(get: { app.reminderTarget }, set: { app.reminderTarget = $0 })) { target in
            ReminderSheet(target: target) { date in Task { await app.setReminder(target, at: date) } }
              .closesOnShow()
          }
      }
    }
    // The fades above run only inside an animated change.
    .animation(.linear(duration: 0.07), value: app.session == nil)
    .overlay {
      if app.isArriving, app.session != nil { IconOpening { app.isArriving = false } }
    }
    .overlay(alignment: .bottom) {
      if let toast = app.toast {
        ToastView(toast: toast) { app.toast = nil }
          .padding(.horizontal, 20)
          .padding(.bottom, 90)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.snappy, value: app.toast)
    .alert(
      "Update Memory Dump",
      isPresented: Binding(get: { app.updateNotice != nil }, set: { if !$0 { app.updateNotice = nil } })
    ) {
      Button("OK") {}
    } message: {
      Text(app.updateNotice ?? "")
    }
    .tint(Palette.accent)
    // On the scene rather than preferredColorScheme, which doesn't go back
    // to the iPhone's setting once it has been set.
    .onChange(of: appearance, initial: true) { old, new in Appearance.apply(new, animated: old != new) }
  }
}

private struct MainTabs: View {
  @Environment(Router.self) private var router

  var body: some View {
    @Bindable var router = router
    TabView(selection: $router.tab) {
      Tab("Home", systemImage: "house", value: AppTab.home) {
        NavigationStack(path: $router.homePath) {
          HomeView().withRoutes()
        }
      }
      Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
        NavigationStack(path: $router.libraryPath) {
          LibraryView().withRoutes()
        }
      }
      Tab("Wiki", systemImage: "book.closed", value: AppTab.wiki) {
        NavigationStack(path: $router.wikiPath) {
          WikiListView().withRoutes()
        }
      }
      Tab("Ask", systemImage: "sparkles", value: AppTab.ask) {
        AskTab()
      }
    }
    .tint(Palette.ink)
    .onChange(of: router.tab) { Haptics.selection() }
    .environment(\.openURL, OpenURLAction { router.open($0) })
  }
}

private struct RouteLinks: ViewModifier {
  func body(content: Content) -> some View {
    content
      .navigationDestination(for: Route.self) { route in
        Group {
          switch route {
          case .item(let id): ItemReaderView(id: id)
          case .wiki(let slug): WikiPageView(slug: slug)
          case .list(let id): SmartListView(id: id)
          case .week: WeekView()
          }
        }
        .id(route)
      }
  }
}

extension View {
  func withRoutes() -> some View { modifier(RouteLinks()) }
}

private struct ToastView: View {
  let toast: AppModel.Toast
  let dismiss: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Button(action: dismiss) {
        HStack(spacing: 12) {
          Image(systemName: toast.symbol ?? (toast.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill"))
          Text(toast.message).font(.callout.weight(.medium)).multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityHint("Tap to dismiss.")
      if let action = toast.action {
        Button(action.label) {
          action.run()
          dismiss()
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(Palette.onInk.opacity(0.16), in: .capsule)
        .buttonStyle(.plain)
      }
    }
    .foregroundStyle(Palette.onInk)
    .padding(.leading, 16)
    .padding(.trailing, toast.action == nil ? 16 : 8)
    .padding(.vertical, toast.action == nil ? 14 : 8)
    .background(toast.ok ? Palette.ink : Palette.failed, in: .rect(cornerRadius: 16))
    .shadow(color: Palette.shadow(0.1), radius: 24, y: 8)
  }
}

enum Signpost {
  private static let poster = OSSignposter(
    subsystem: "com.siddharthsingh.memorydump", category: .pointsOfInterest)

  static func event(_ name: StaticString) {
    poster.emitEvent(name)
  }
}
