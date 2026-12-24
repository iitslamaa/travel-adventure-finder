//
//  TravelScoreriOSApp.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 11/10/25.
//


import SwiftUI
import Nuke
import UIKit
import UserNotifications
import Supabase

@MainActor
final class TripExpensePushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let tokenKey = "travelaf.trip_expense_apns_token"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        UserDefaults.standard.set(deviceToken.map { String(format: "%02x", $0) }.joined(), forKey: Self.tokenKey)
        Task { await Self.registerStoredToken() }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        #if DEBUG
        print("Expense push registration failed: \(error.localizedDescription)")
        #endif
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    static func requestRegistration() async {
        guard SupabaseManager.shared.currentUserId != nil else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
        } else if settings.authorizationStatus == .denied {
            await unregisterStoredToken()
            return
        }
        UIApplication.shared.registerForRemoteNotifications()
        await registerStoredToken()
    }

    static func registerStoredToken() async {
        guard SupabaseManager.shared.currentUserId != nil,
              let token = UserDefaults.standard.string(forKey: tokenKey) else { return }
        #if DEBUG
        let environment = "sandbox"
        #else
        let environment = "production"
        #endif
        do {
            try await SupabaseManager.shared.client.rpc("register_trip_expense_push_device",
                params: ["p_token": token, "p_environment": environment]).execute()
        } catch {
            #if DEBUG
            print("Expense push token sync failed: \(error.localizedDescription)")
            #endif
        }
    }

    static func unregisterStoredToken() async {
        guard let token = UserDefaults.standard.string(forKey: tokenKey) else { return }
        _ = try? await SupabaseManager.shared.client.rpc("unregister_trip_expense_push_device",
            params: ["p_token": token]).execute()
    }
}

@main
struct TravelScoreriOSApp: App {
    @UIApplicationDelegateAdaptor(TripExpensePushDelegate.self) private var pushDelegate
    @Environment(\.scenePhase) private var scenePhase
    private func forceTransparentRootBackgrounds() {
        // Run twice to ensure the UIHostingController + UITabBarController stack exists.
        func clearBackgrounds() {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap { $0.windows }

            for window in windows {
                window.isOpaque = false
                window.backgroundColor = .clear

                if let root = window.rootViewController {
                    root.view.isOpaque = false
                    root.view.backgroundColor = .clear

                    // Walk child controllers because TabView inserts UITabBarController
                    for child in root.children {
                        child.view.isOpaque = false
                        child.view.backgroundColor = .clear
                    }
                }
            }
        }

        // First pass (next run loop)
        DispatchQueue.main.async {
            clearBackgrounds()

            // Second pass slightly later to catch TabView / NavigationStack containers
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                clearBackgrounds()
            }
        }
    }

    @StateObject private var bucketListStore: BucketListStore
    @StateObject private var traveledStore: TraveledStore
    @StateObject private var sessionManager: SessionManager
    @StateObject private var scoreWeightsStore: ScoreWeightsStore
    @StateObject private var currencyPreferenceStore: CurrencyPreferenceStore

    init() {
        SocialFeedDebug.log("launch.build.marker country-startup-v2")

        let bucket = BucketListStore()
        let traveled = TraveledStore()
        let weights = ScoreWeightsStore()

        let session = SessionManager(
            supabase: SupabaseManager.shared,
            bucketListStore: bucket,
            traveledStore: traveled,
            scoreWeightsStore: weights
        )

        _bucketListStore = StateObject(wrappedValue: bucket)
        _traveledStore = StateObject(wrappedValue: traveled)
        _scoreWeightsStore = StateObject(wrappedValue: weights)
        _sessionManager = StateObject(wrappedValue: session)
        _currencyPreferenceStore = StateObject(wrappedValue: CurrencyPreferenceStore())

        // Configure Nuke global image pipeline for avatar stability
        let dataCache = try? DataCache(name: "com.travelaf.avatarCache")
        dataCache?.sizeLimit = 200 * 1024 * 1024 // 200 MB disk cache

        var config = ImagePipeline.Configuration()
        config.dataCache = dataCache

        ImagePipeline.shared = ImagePipeline(configuration: config)
        let tabBarAppearance = UITabBarAppearance()
        tabBarAppearance.configureWithTransparentBackground()
        UITabBar.appearance().standardAppearance = tabBarAppearance
        if #available(iOS 15.0, *) {
            UITabBar.appearance().scrollEdgeAppearance = tabBarAppearance
        }

        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithTransparentBackground()
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().compactAppearance = navAppearance
        if #available(iOS 15.0, *) {
            UINavigationBar.appearance().scrollEdgeAppearance = navAppearance
        }

        UITableView.appearance().backgroundColor = .clear
        UICollectionView.appearance().backgroundColor = .clear
    }

    var body: some Scene {
        WindowGroup {
            AppRootView()
                .environmentObject(sessionManager)
                .environmentObject(bucketListStore)
                .environmentObject(traveledStore)
                .environmentObject(scoreWeightsStore)
                .environmentObject(currencyPreferenceStore)
                .preferredColorScheme(.light)
                .task(id: sessionManager.userId) {
                    if sessionManager.userId != nil {
                        await TripExpensePushDelegate.requestRegistration()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await TripExpensePushDelegate.requestRegistration() }
                    }
                }
        }
    }
}
