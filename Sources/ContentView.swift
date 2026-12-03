import SwiftUI
import UIKit
import ARKit
import SceneKit
import CoreMotion
import AudioToolbox
import UserNotifications
import Combine

// MARK: - Models

enum MovementSensitivity: String, CaseIterable, Codable, Identifiable {
    case low = "Low"
    case normal = "Normal"
    case high = "High"

    var id: String { rawValue }

    var accelerationThreshold: Double {
        switch self {
        case .low: return 0.35
        case .normal: return 0.18
        case .high: return 0.08
        }
    }

    var flatGravityThreshold: Double {
        switch self {
        case .low: return 0.72
        case .normal: return 0.84
        case .high: return 0.92
        }
    }
}

struct FocusSession: Identifiable, Codable {
    let id: UUID
    let date: Date
    let plannedMinutes: Int
    let completedMinutes: Int
    let isCompleted: Bool

    init(id: UUID = UUID(), date: Date = Date(), plannedMinutes: Int, completedMinutes: Int, isCompleted: Bool) {
        self.id = id
        self.date = date
        self.plannedMinutes = plannedMinutes
        self.completedMinutes = completedMinutes
        self.isCompleted = isCompleted
    }
}

struct DayChartItem: Identifiable {
    let id = UUID()
    let label: String
    let minutes: Int
    let isToday: Bool
}

// MARK: - Persistent Data Store

final class VaultStore: ObservableObject {
    @Published var sessions: [FocusSession] = [] { didSet { saveSessions() } }
    @Published var dailyGoalMinutes: Int = 180 { didSet { saveSettings() } }
    @Published var defaultSessionMinutes: Int = 30 { didSet { saveSettings() } }
    @Published var dailyReminderEnabled: Bool = false { didSet { saveSettings(); updateNotification() } }
    @Published var soundEffectsEnabled: Bool = true { didSet { saveSettings() } }
    @Published var hapticsEnabled: Bool = true { didSet { saveSettings() } }
    @Published var sensitivity: MovementSensitivity = .normal { didSet { saveSettings() } }

    private let sessionsKey = "trashphone_sessions_v1"
    private let settingsKey = "trashphone_settings_v1"

    private struct SettingsData: Codable {
        var dailyGoalMinutes: Int
        var defaultSessionMinutes: Int
        var dailyReminderEnabled: Bool
        var soundEffectsEnabled: Bool
        var hapticsEnabled: Bool
        var sensitivity: MovementSensitivity
    }

    init() {
        loadData()
    }

    func addSession(plannedMinutes: Int, completedMinutes: Int, isCompleted: Bool) {
        let session = FocusSession(
            date: Date(),
            plannedMinutes: plannedMinutes,
            completedMinutes: isCompleted ? plannedMinutes : completedMinutes,
            isCompleted: isCompleted
        )
        sessions.insert(session, at: 0)
    }

    func resetAllData() {
        sessions = []
        dailyGoalMinutes = 180
        defaultSessionMinutes = 30
        dailyReminderEnabled = false
        soundEffectsEnabled = true
        hapticsEnabled = true
        sensitivity = .normal
        UserDefaults.standard.removeObject(forKey: sessionsKey)
        UserDefaults.standard.removeObject(forKey: settingsKey)
    }

    // MARK: Stats Calculations

    var completedSessions: [FocusSession] {
        sessions.filter { $0.isCompleted }
    }

    var todayMinutes: Int {
        let cal = Calendar.current
        return completedSessions
            .filter { cal.isDateInToday($0.date) }
            .reduce(0) { $0 + $1.completedMinutes }
    }

    var todayVaultCount: Int {
        let cal = Calendar.current
        return completedSessions.filter { cal.isDateInToday($0.date) }.count
    }

    var thisWeekMinutes: Int {
        let cal = Calendar.current
        guard let weekAgo = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: Date())) else { return 0 }
        return completedSessions
            .filter { $0.date >= weekAgo }
            .reduce(0) { $0 + $1.completedMinutes }
    }

    var totalFocusMinutes: Int {
        completedSessions.reduce(0) { $0 + $1.completedMinutes }
    }

    var longestSessionMinutes: Int {
        completedSessions.map { $0.completedMinutes }.max() ?? 0
    }

    var averageSessionMinutes: Int {
        guard !completedSessions.isEmpty else { return 0 }
        return totalFocusMinutes / completedSessions.count
    }

    var successRate: Int {
        guard !sessions.isEmpty else { return 0 }
        return Int((Double(completedSessions.count) / Double(sessions.count)) * 100.0)
    }

    var currentStreak: Int {
        let cal = Calendar.current
        let uniqueDays = Set(completedSessions.map { cal.startOfDay(for: $0.date) }).sorted(by: >)
        guard let newest = uniqueDays.first else { return 0 }

        let today = cal.startOfDay(for: Date())
        guard let yesterday = cal.date(byAdding: .day, value: -1, to: today) else { return 0 }
        guard newest == today || newest == yesterday else { return 0 }

        var streak = 1
        var current = newest
        for day in uniqueDays.dropFirst() {
            if let expectedPrev = cal.date(byAdding: .day, value: -1, to: current), day == expectedPrev {
                streak += 1
                current = day
            } else {
                break
            }
        }
        return streak
    }

    var bestStreak: Int {
        let cal = Calendar.current
        let uniqueDays = Set(completedSessions.map { cal.startOfDay(for: $0.date) }).sorted(by: <)
        guard !uniqueDays.isEmpty else { return 0 }

        var best = 1
        var run = 1
        for i in 1..<uniqueDays.count {
            if let nextDay = cal.date(byAdding: .day, value: 1, to: uniqueDays[i - 1]), nextDay == uniqueDays[i] {
                run += 1
                best = max(best, run)
            } else {
                run = 1
            }
        }
        return best
    }

    var weeklyChartData: [DayChartItem] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEEE"

        return (0..<7).reversed().compactMap { offset -> DayChartItem? in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let mins = completedSessions
                .filter { cal.isDate($0.date, inSameDayAs: date) }
                .reduce(0) { $0 + $1.completedMinutes }
            return DayChartItem(label: formatter.string(from: date), minutes: mins, isToday: offset == 0)
        }
    }

    func formatMinutes(_ mins: Int) -> String {
        if mins >= 60 {
            let h = mins / 60
            let m = mins % 60
            return m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        return "\(mins)m"
    }

    // MARK: Persistence & Notifications

    private func saveSessions() {
        if let encoded = try? JSONEncoder().encode(sessions) {
            UserDefaults.standard.set(encoded, forKey: sessionsKey)
        }
    }

    private func saveSettings() {
        let data = SettingsData(
            dailyGoalMinutes: dailyGoalMinutes,
            defaultSessionMinutes: defaultSessionMinutes,
            dailyReminderEnabled: dailyReminderEnabled,
            soundEffectsEnabled: soundEffectsEnabled,
            hapticsEnabled: hapticsEnabled,
            sensitivity: sensitivity
        )
        if let encoded = try? JSONEncoder().encode(data) {
            UserDefaults.standard.set(encoded, forKey: settingsKey)
        }
    }

    private func loadData() {
        if let data = UserDefaults.standard.data(forKey: sessionsKey),
           let decoded = try? JSONDecoder().decode([FocusSession].self, from: data) {
            sessions = decoded
        }
        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let s = try? JSONDecoder().decode(SettingsData.self, from: data) {
            dailyGoalMinutes = s.dailyGoalMinutes
            defaultSessionMinutes = s.defaultSessionMinutes
            dailyReminderEnabled = s.dailyReminderEnabled
            soundEffectsEnabled = s.soundEffectsEnabled
            hapticsEnabled = s.hapticsEnabled
            sensitivity = s.sensitivity
        }
    }

    private func updateNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["trashphone_daily_reminder"])
        guard dailyReminderEnabled else { return }

        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Trash Phone"
            content.body = "Time to lock your phone and start today's focus session."
            content.sound = .default

            var dateComponents = DateComponents()
            dateComponents.hour = 20
            dateComponents.minute = 0

            let trigger = UNCalendarNotificationTrigger(dateMatching: dateComponents, repeats: true)
            let request = UNNotificationRequest(identifier: "trashphone_daily_reminder", content: content, trigger: trigger)
            center.add(request)
        }
    }
}

// MARK: - Vault Motion & Timer Controller

enum VaultPhase: Equatable {
    case placingInAR
    case locked
    case alarmWarning(secondsLeft: Int)
    case completed
    case interrupted
}

final class VaultController: ObservableObject {
    @Published var phase: VaultPhase = .placingInAR
    @Published var remainingSeconds: Int = 0
    @Published var isPhoneFlat: Bool = false
    @Published var placementProgress: Double = 0.0

    private let motionManager = CMMotionManager()
    private var timer: Timer?
    private var flatHoldTicks: Int = 0
    private var totalSeconds: Int = 0
    private var sensitivity: MovementSensitivity = .normal
    private var soundEnabled: Bool = true
    private var hapticsEnabled: Bool = true
    private var alarmGraceSeconds: Int = 10

    func start(minutes: Int, sensitivity: MovementSensitivity, soundEnabled: Bool, hapticsEnabled: Bool) {
        self.totalSeconds = max(1, minutes * 60)
        self.remainingSeconds = self.totalSeconds
        self.sensitivity = sensitivity
        self.soundEnabled = soundEnabled
        self.hapticsEnabled = hapticsEnabled
        self.phase = .placingInAR
        self.flatHoldTicks = 0
        self.placementProgress = 0

        UIApplication.shared.isIdleTimerDisabled = true
        startMotionTracking()
        startMainTimer()
    }

    func lockManuallyNow() {
        guard phase == .placingInAR else { return }
        enterLockedState()
    }

    func stopAndCleanUp() {
        timer?.invalidate()
        timer = nil
        motionManager.stopDeviceMotionUpdates()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func abortSession() {
        stopAndCleanUp()
        phase = .interrupted
    }

    private func enterLockedState() {
        phase = .locked
        if hapticsEnabled {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if soundEnabled {
            AudioServicesPlaySystemSound(1103)
        }
    }

    private func startMotionTracking() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 0.1
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self = self, let motion = motion else { return }

            let absGravityZ = abs(motion.gravity.z)
            let acc = motion.userAcceleration
            let accMagnitude = sqrt(acc.x * acc.x + acc.y * acc.y + acc.z * acc.z)

            let currentlyFlat = absGravityZ >= self.sensitivity.flatGravityThreshold && accMagnitude < self.sensitivity.accelerationThreshold
            self.isPhoneFlat = currentlyFlat

            switch self.phase {
            case .placingInAR:
                if currentlyFlat {
                    self.flatHoldTicks += 1
                    self.placementProgress = min(1.0, Double(self.flatHoldTicks) / 20.0)
                    if self.flatHoldTicks >= 20 {
                        self.enterLockedState()
                    }
                } else {
                    self.flatHoldTicks = 0
                    self.placementProgress = 0
                }

            case .locked:
                let moved = accMagnitude >= self.sensitivity.accelerationThreshold || absGravityZ < self.sensitivity.flatGravityThreshold
                if moved {
                    self.alarmGraceSeconds = 10
                    self.phase = .alarmWarning(secondsLeft: self.alarmGraceSeconds)
                    self.triggerAlarmFeedback()
                }

            case .alarmWarning:
                if currentlyFlat {
                    self.phase = .locked
                    if self.hapticsEnabled {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                }

            default:
                break
            }
        }
    }

    private func startMainTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            switch self.phase {
            case .locked:
                if self.remainingSeconds > 1 {
                    self.remainingSeconds -= 1
                } else {
                    self.remainingSeconds = 0
                    self.stopAndCleanUp()
                    self.phase = .completed
                    if self.hapticsEnabled {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                    if self.soundEnabled {
                        AudioServicesPlaySystemSound(1025)
                    }
                }

            case .alarmWarning:
                self.triggerAlarmFeedback()
                if self.alarmGraceSeconds > 1 {
                    self.alarmGraceSeconds -= 1
                    self.phase = .alarmWarning(secondsLeft: self.alarmGraceSeconds)
                } else {
                    self.abortSession()
                }

            default:
                break
            }
        }
    }

    private func triggerAlarmFeedback() {
        if soundEnabled {
            AudioServicesPlaySystemSound(1005)
        }
        if hapticsEnabled {
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        }
    }

    var formattedRemainingTime: String {
        let m = remainingSeconds / 60
        let s = remainingSeconds % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - ARKit 3D Vault View

struct ARVaultViewRepresentable: UIViewRepresentable {
    var pauseCamera: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ARSCNView {
        let arView = ARSCNView(frame: .zero)
        arView.delegate = context.coordinator
        arView.automaticallyUpdatesLighting = true
        arView.scene = SCNScene()

        if ARWorldTrackingConfiguration.isSupported {
            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal]
            arView.session.run(config)
        } else {
            arView.backgroundColor = .black
            let vaultNode = Coordinator.buildVaultBoxNode()
            vaultNode.position = SCNVector3(0, 0, -0.45)
            arView.scene.rootNode.addChildNode(vaultNode)
        }

        return arView
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        if pauseCamera {
            uiView.session.pause()
        }
    }

    static func dismantleUIView(_ uiView: ARSCNView, coordinator: Coordinator) {
        uiView.session.pause()
    }

    class Coordinator: NSObject, ARSCNViewDelegate {
        private var hasPlacedVault = false

        func renderer(_ renderer: SCNSceneRenderer, didAdd node: SCNNode, for anchor: ARAnchor) {
            guard !hasPlacedVault, anchor is ARPlaneAnchor else { return }
            hasPlacedVault = true

            let vaultNode = Self.buildVaultBoxNode()
            vaultNode.position = SCNVector3(0, 0.045, 0)
            node.addChildNode(vaultNode)
        }

        static func buildVaultBoxNode() -> SCNNode {
            let container = SCNNode()

            let box = SCNBox(width: 0.16, height: 0.09, length: 0.22, chamferRadius: 0.008)
            let fillMaterial = SCNMaterial()
            fillMaterial.diffuse.contents = UIColor(white: 0.08, alpha: 0.55)
            fillMaterial.isDoubleSided = true
            box.materials = [fillMaterial]
            let fillNode = SCNNode(geometry: box)
            container.addChildNode(fillNode)

            let wireBox = SCNBox(width: 0.162, height: 0.092, length: 0.222, chamferRadius: 0.008)
            let wireMaterial = SCNMaterial()
            wireMaterial.diffuse.contents = UIColor.white
            wireMaterial.emission.contents = UIColor.white
            wireMaterial.fillMode = .lines
            wireBox.materials = [wireMaterial]
            let wireNode = SCNNode(geometry: wireBox)
            container.addChildNode(wireNode)

            let pulseUp = SCNAction.scale(to: 1.03, duration: 1.2)
            let pulseDown = SCNAction.scale(to: 0.99, duration: 1.2)
            container.runAction(SCNAction.repeatForever(SCNAction.sequence([pulseUp, pulseDown])))

            return container
        }
    }
}

// MARK: - Theme Helpers

extension Color {
    static let vaultBackground = Color.black
    static let vaultCard = Color(red: 0.09, green: 0.09, blue: 0.10)
    static let vaultCardStroke = Color.white.opacity(0.08)
    static let vaultSecondaryText = Color(white: 0.55)
}

struct VaultCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(Color.vaultCard)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.vaultCardStroke, lineWidth: 1)
            )
    }
}

extension View {
    func vaultCard() -> some View {
        modifier(VaultCardModifier())
    }
}

// MARK: - Main ContentView

enum AppTab: Int {
    case home, progress, settings
}

struct ContentView: View {
    @StateObject private var store = VaultStore()
    @State private var selectedTab: AppTab = .home
    @State private var selectedSessionMinutes: Int = 30
    @State private var showVaultScreen: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.vaultBackground.ignoresSafeArea()

            Group {
                switch selectedTab {
                case .home:
                    HomeTabView(
                        selectedMinutes: $selectedSessionMinutes,
                        onOpenVault: { showVaultScreen = true }
                    )
                case .progress:
                    ProgressTabView()
                case .settings:
                    SettingsTabView()
                }
            }
            .environmentObject(store)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FloatingTabBar(selectedTab: $selectedTab)
                .padding(.bottom, 8)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            selectedSessionMinutes = store.defaultSessionMinutes
        }
        .onChange(of: store.defaultSessionMinutes) { newValue in
            selectedSessionMinutes = newValue
        }
        .fullScreenCover(isPresented: $showVaultScreen) {
            VaultSessionView(minutes: selectedSessionMinutes)
                .environmentObject(store)
        }
    }
}

// MARK: - Floating Tab Bar

struct FloatingTabBar: View {
    @Binding var selectedTab: AppTab

    var body: some View {
        HStack(spacing: 8) {
            tabButton(tab: .home, icon: "house.fill", title: "Home")
            tabButton(tab: .progress, icon: "chart.bar.fill", title: "Progress")
            tabButton(tab: .settings, icon: "gearshape.fill", title: "Settings")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12).opacity(0.95))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
    }

    private func tabButton(tab: AppTab, icon: String, title: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selectedTab = tab
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(isSelected ? .white : .gray)
            .frame(width: 82, height: 48)
            .background(isSelected ? Color.white.opacity(0.12) : Color.clear)
            .clipShape(Capsule())
        }
    }
}

// MARK: - Tab 1: Home

struct HomeTabView: View {
    @EnvironmentObject var store: VaultStore
    @Binding var selectedMinutes: Int
    var onOpenVault: () -> Void

    @State private var showCustomPicker = false
    private let presets = [5, 15, 30, 60]

    var progressRatio: Double {
        guard store.dailyGoalMinutes > 0 else { return 0 }
        return min(1.0, Double(store.todayMinutes) / Double(store.dailyGoalMinutes))
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 22) {
                // Header
                HStack(alignment: .center) {
                    HStack(spacing: 12) {
                        ZStack {
                            Image(systemName: "cube")
                                .font(.system(size: 30, weight: .light))
                                .foregroundColor(.white)
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9))
                                .foregroundColor(.white)
                                .offset(y: 2)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Trash Phone")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundColor(.white)
                            Text("Lock your phone. Get your time back.")
                                .font(.system(size: 13))
                                .foregroundColor(.vaultSecondaryText)
                        }
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Text("\(store.todayVaultCount)")
                            .font(.system(size: 15, weight: .semibold))
                        Image(systemName: "lock.fill")
                            .font(.system(size: 12))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.vaultCard)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.vaultCardStroke, lineWidth: 1))
                }
                .padding(.top, 8)

                // Circular Progress Ring
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.12), lineWidth: 16)

                        Circle()
                            .trim(from: 0, to: progressRatio)
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 16, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.easeOut(duration: 0.4), value: progressRatio)

                        VStack(spacing: 4) {
                            Text("\(store.todayMinutes)")
                                .font(.system(size: 56, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                            Text("of \(store.dailyGoalMinutes) min")
                                .font(.system(size: 15))
                                .foregroundColor(.vaultSecondaryText)
                        }
                    }
                    .frame(width: 210, height: 210)
                    .padding(.top, 10)

                    HStack(spacing: 6) {
                        Image(systemName: "target")
                            .font(.system(size: 14))
                        Text("Today's focus")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundColor(.vaultSecondaryText)
                }

                // Session Length Selector
                VStack(alignment: .leading, spacing: 12) {
                    Text("Session length")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.vaultSecondaryText)

                    HStack(spacing: 10) {
                        ForEach(presets, id: \.self) { mins in
                            let isSelected = selectedMinutes == mins
                            Button {
                                selectedMinutes = mins
                            } label: {
                                Text("\(mins) min")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(isSelected ? Color.white : Color.vaultCard)
                                    .foregroundColor(isSelected ? .black : .white)
                                    .clipShape(Capsule())
                                    .overlay(
                                        Capsule().stroke(Color.vaultCardStroke, lineWidth: isSelected ? 0 : 1)
                                    )
                            }
                        }
                    }

                    Button {
                        showCustomPicker = true
                    } label: {
                        let isCustom = !presets.contains(selectedMinutes)
                        Text(isCustom ? "Custom (\(selectedMinutes) min)" : "Custom")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(isCustom ? Color.white : Color.vaultCard)
                            .foregroundColor(isCustom ? .black : .white)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.vaultCardStroke, lineWidth: 1))
                    }
                }

                // Primary Open Vault Button
                Button(action: onOpenVault) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 16, weight: .bold))
                        Text("Open Vault")
                            .font(.system(size: 17, weight: .bold))
                    }
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background(Color.white)
                    .clipShape(Capsule())
                }
                .padding(.top, 4)

                // Bottom 2 Stat Cards
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.orange)
                        Text("\(store.currentStreak)")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.white)
                        Text("Day streak")
                            .font(.system(size: 13))
                            .foregroundColor(.vaultSecondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .vaultCard()

                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                        Text(store.formatMinutes(store.totalFocusMinutes))
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.white)
                        Text("Total focus")
                            .font(.system(size: 13))
                            .foregroundColor(.vaultSecondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .vaultCard()
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 100)
        }
        .sheet(isPresented: $showCustomPicker) {
            CustomDurationSheet(selectedMinutes: $selectedMinutes)
                .presentationDetents([.height(300)])
                .preferredColorScheme(.dark)
        }
    }
}

struct CustomDurationSheet: View {
    @Binding var selectedMinutes: Int
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Custom Session Length")
                .font(.headline)
                .padding(.top, 16)

            Picker("Minutes", selection: $selectedMinutes) {
                ForEach(1...240, id: \.self) { m in
                    Text("\(m) min").tag(m)
                }
            }
            .pickerStyle(.wheel)

            Button {
                dismiss()
            } label: {
                Text("Done")
                    .font(.headline)
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.white)
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .background(Color.vaultCard.ignoresSafeArea())
    }
}

// MARK: - Tab 2: Progress

struct ProgressTabView: View {
    @EnvironmentObject var store: VaultStore

    private static let historyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                Text("Progress")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.top, 8)

                // 2x2 Summary Grid
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    progressMetricCard(icon: "sun.max.fill", title: "TODAY", value: store.formatMinutes(store.todayMinutes))
                    progressMetricCard(icon: "calendar", title: "THIS WEEK", value: store.formatMinutes(store.thisWeekMinutes))
                    progressMetricCard(icon: "flame.fill", title: "CURRENT STREAK", value: "\(store.currentStreak) days")
                    progressMetricCard(icon: "trophy.fill", title: "BEST STREAK", value: "\(store.bestStreak) days")
                }

                // This Week Bar Chart
                VStack(alignment: .leading, spacing: 16) {
                    Text("This Week")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)

                    let chartItems = store.weeklyChartData
                    let maxMins = max(40, chartItems.map { $0.minutes }.max() ?? 40)

                    HStack(alignment: .bottom, spacing: 12) {
                        HStack(alignment: .bottom, spacing: 14) {
                            ForEach(chartItems) { item in
                                VStack(spacing: 8) {
                                    GeometryReader { geo in
                                        let ratio = CGFloat(item.minutes) / CGFloat(maxMins)
                                        VStack {
                                            Spacer()
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(item.minutes > 0 ? Color.white : Color.white.opacity(0.08))
                                                .frame(height: max(4, geo.size.height * ratio))
                                        }
                                    }
                                    .frame(height: 110)

                                    Text(item.label)
                                        .font(.system(size: 12, weight: item.isToday ? .bold : .regular))
                                        .foregroundColor(item.isToday ? .white : .vaultSecondaryText)
                                }
                            }
                        }

                        VStack(alignment: .trailing) {
                            Text("\(maxMins)m")
                            Spacer()
                            Text("\(maxMins / 2)m")
                            Spacer()
                            Text("0m")
                        }
                        .font(.system(size: 11))
                        .foregroundColor(.vaultSecondaryText)
                        .frame(height: 110)
                        .padding(.bottom, 20)
                    }
                }
                .vaultCard()

                // Achievements
                VStack(alignment: .leading, spacing: 14) {
                    Text("Achievements")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            achievementBadge(icon: "star.fill", title: "First Focus", unlocked: store.completedSessions.count >= 1)
                            achievementBadge(icon: "flame.fill", title: "3 Day\nStreak", unlocked: store.bestStreak >= 3)
                            achievementBadge(icon: "flame.fill", title: "7 Day\nStreak", unlocked: store.bestStreak >= 7)
                            achievementBadge(icon: "flame.fill", title: "30 Day\nStreak", unlocked: store.bestStreak >= 30)
                            achievementBadge(icon: "crown.fill", title: "10 Hours\nFocus", unlocked: store.totalFocusMinutes >= 600)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .vaultCard()

                // Detailed Stats Table
                VStack(spacing: 14) {
                    statRow(title: "Total focus time", value: store.formatMinutes(store.totalFocusMinutes))
                    Divider().background(Color.white.opacity(0.08))
                    statRow(title: "Sessions completed", value: "\(store.completedSessions.count)")
                    Divider().background(Color.white.opacity(0.08))
                    statRow(title: "Longest session", value: store.formatMinutes(store.longestSessionMinutes))
                    Divider().background(Color.white.opacity(0.08))
                    statRow(title: "Average session", value: store.formatMinutes(store.averageSessionMinutes))
                    Divider().background(Color.white.opacity(0.08))
                    statRow(title: "Success rate", value: "\(store.successRate)%")
                }
                .vaultCard()

                // History
                VStack(alignment: .leading, spacing: 14) {
                    Text("History")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)

                    if store.sessions.isEmpty {
                        Text("No sessions yet. Open Vault to start your first focus session.")
                            .font(.system(size: 13))
                            .foregroundColor(.vaultSecondaryText)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(store.sessions.prefix(20)) { session in
                            HStack(spacing: 12) {
                                Image(systemName: session.isCompleted ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundColor(session.isCompleted ? .green : .red)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.historyFormatter.string(from: session.date))
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.white)
                                    Text(session.isCompleted ? "Completed" : "Interrupted")
                                        .font(.system(size: 12))
                                        .foregroundColor(.vaultSecondaryText)
                                }

                                Spacer()

                                Text("\(session.completedMinutes)m")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.vaultSecondaryText)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .vaultCard()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 100)
        }
    }

    private func progressMetricCard(icon: String, title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(.vaultSecondaryText)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.vaultSecondaryText)
            Text(value)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vaultCard()
    }

    private func achievementBadge(icon: String, title: String, unlocked: Bool) -> some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(unlocked ? Color.white.opacity(0.18) : Color.white.opacity(0.05))
                    .frame(width: 56, height: 56)
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundColor(unlocked ? .white : .white.opacity(0.2))
            }
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .multilineTextAlignment(.center)
                .foregroundColor(unlocked ? .white : .vaultSecondaryText)
        }
        .frame(width: 68)
    }

    private func statRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(.vaultSecondaryText)
            Spacer()
            Text(value)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
        }
    }
}

// MARK: - Tab 3: Settings

struct SettingsTabView: View {
    @EnvironmentObject var store: VaultStore
    @State private var showResetAlert = false
    private let defaultOptions = [5, 15, 30, 45, 60, 90, 120]

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Spacer()
                    Text("Settings")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.top, 8)

                // Focus Goals
                sectionHeader("Focus Goals")
                VStack(spacing: 14) {
                    HStack {
                        Label("Daily goal: \(store.dailyGoalMinutes) min", systemImage: "target")
                            .font(.system(size: 15))
                            .foregroundColor(.white)
                        Spacer()
                        HStack(spacing: 0) {
                            Button {
                                store.dailyGoalMinutes = max(15, store.dailyGoalMinutes - 15)
                            } label: {
                                Image(systemName: "minus")
                                    .frame(width: 40, height: 32)
                            }
                            Divider().frame(height: 18)
                            Button {
                                store.dailyGoalMinutes = min(720, store.dailyGoalMinutes + 15)
                            } label: {
                                Image(systemName: "plus")
                                    .frame(width: 40, height: 32)
                            }
                        }
                        .foregroundColor(.white)
                        .background(Color.white.opacity(0.1))
                        .clipShape(Capsule())
                    }

                    Divider().background(Color.white.opacity(0.08))

                    HStack {
                        Label("Default session", systemImage: "timer")
                            .font(.system(size: 15))
                            .foregroundColor(.white)
                        Spacer()
                        Picker("Default session", selection: $store.defaultSessionMinutes) {
                            ForEach(defaultOptions, id: \.self) { m in
                                Text("\(m) min").tag(m)
                            }
                        }
                        .tint(.white)
                    }
                }
                .vaultCard()

                // Reminders
                sectionHeader("Reminders")
                Toggle(isOn: $store.dailyReminderEnabled) {
                    Label("Daily Reminder", systemImage: "bell")
                        .font(.system(size: 15))
                        .foregroundColor(.white)
                }
                .tint(.green)
                .vaultCard()

                // Feedback
                sectionHeader("Feedback")
                VStack(spacing: 14) {
                    Toggle(isOn: $store.soundEffectsEnabled) {
                        Label("Sound Effects", systemImage: "speaker.wave.2")
                            .font(.system(size: 15))
                            .foregroundColor(.white)
                    }
                    .tint(.green)

                    Divider().background(Color.white.opacity(0.08))

                    Toggle(isOn: $store.hapticsEnabled) {
                        Label("Haptics", systemImage: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 15))
                            .foregroundColor(.white)
                    }
                    .tint(.green)
                }
                .vaultCard()

                // Movement Sensitivity
                sectionHeader("Movement Sensitivity")
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        ForEach(MovementSensitivity.allCases) { level in
                            let selected = store.sensitivity == level
                            Button {
                                store.sensitivity = level
                            } label: {
                                Text(level.rawValue)
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 36)
                                    .background(selected ? Color.white.opacity(0.28) : Color.clear)
                                    .foregroundColor(.white)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(4)
                    .background(Color.white.opacity(0.07))
                    .clipShape(Capsule())

                    Text("How quickly the alarm reacts when your phone is picked up or moved. High reacts fastest.")
                        .font(.system(size: 12))
                        .foregroundColor(.vaultSecondaryText)
                }
                .vaultCard()

                // Data
                sectionHeader("Data")
                Button {
                    showResetAlert = true
                } label: {
                    HStack {
                        Text("Reset All Data")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.red)
                        Spacer()
                    }
                }
                .vaultCard()

                // About
                sectionHeader("About")
                HStack {
                    Text("Trash Phone")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Text("v1.0")
                        .font(.system(size: 14))
                        .foregroundColor(.vaultSecondaryText)
                }
                .vaultCard()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 100)
        }
        .alert("Reset All Data?", isPresented: $showResetAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                store.resetAllData()
            }
        } message: {
            Text("This will permanently erase all focus history, streaks, and achievements.")
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.vaultSecondaryText)
            .padding(.leading, 4)
    }
}

// MARK: - Active AR Vault Session Screen

struct VaultSessionView: View {
    @EnvironmentObject var store: VaultStore
    @Environment(\.dismiss) var dismiss
    @StateObject private var controller = VaultController()

    let minutes: Int
    @State private var hasSavedResult = false

    var body: some View {
        ZStack {
            if controller.phase == .placingInAR {
                ARVaultViewRepresentable(pauseCamera: false)
                    .ignoresSafeArea()
                Color.black.opacity(0.25).ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }

            VStack(spacing: 24) {
                switch controller.phase {
                case .placingInAR:
                    arPlacementOverlay
                case .locked:
                    lockedVaultOverlay
                case .alarmWarning(let secondsLeft):
                    alarmOverlay(secondsLeft: secondsLeft)
                case .completed:
                    resultOverlay(success: true)
                case .interrupted:
                    resultOverlay(success: false)
                }
            }
            .padding(24)
        }
        .onAppear {
            controller.start(
                minutes: minutes,
                sensitivity: store.sensitivity,
                soundEnabled: store.soundEffectsEnabled,
                hapticsEnabled: store.hapticsEnabled
            )
        }
        .onDisappear {
            controller.stopAndCleanUp()
        }
        .onChange(of: controller.phase) { newPhase in
            guard !hasSavedResult else { return }
            if newPhase == .completed {
                hasSavedResult = true
                store.addSession(plannedMinutes: minutes, completedMinutes: minutes, isCompleted: true)
            } else if newPhase == .interrupted {
                hasSavedResult = true
                store.addSession(plannedMinutes: minutes, completedMinutes: 0, isCompleted: false)
            }
        }
    }

    private var arPlacementOverlay: some View {
        VStack(spacing: 16) {
            HStack {
                Spacer()
                Button {
                    controller.stopAndCleanUp()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 38, height: 38)
                        .background(Color.black.opacity(0.6))
                        .clipShape(Circle())
                }
            }

            Spacer()

            VStack(spacing: 14) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 38))
                    .foregroundColor(.white)

                Text("Place Phone in AR Vault")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)

                Text("Point at your desk to spawn the 3D vault, then set your iPhone flat and still to lock it automatically.")
                    .font(.system(size: 14))
                    .foregroundColor(.white.opacity(0.8))
                    .multilineTextAlignment(.center)

                if controller.placementProgress > 0 {
                    ProgressView(value: controller.placementProgress)
                        .tint(.white)
                        .padding(.horizontal, 20)
                    Text("Locking vault...")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                Button {
                    controller.lockManuallyNow()
                } label: {
                    Text("Lock Vault Now")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.white)
                        .clipShape(Capsule())
                }
                .padding(.top, 4)
            }
            .padding(20)
            .background(Color.black.opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.15), lineWidth: 1))
        }
    }

    private var lockedVaultOverlay: some View {
        VStack(spacing: 26) {
            Spacer()

            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 6)
                    .frame(width: 240, height: 240)

                VStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 28))
                        .foregroundColor(.white)
                    Text(controller.formattedRemainingTime)
                        .font(.system(size: 48, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    Text("VAULT LOCKED")
                        .font(.system(size: 12, weight: .bold))
                        .tracking(2)
                        .foregroundColor(.vaultSecondaryText)
                }
            }

            Text("Camera turned off to save battery.\nLeave your phone flat until time is up.")
                .font(.system(size: 14))
                .foregroundColor(.vaultSecondaryText)
                .multilineTextAlignment(.center)

            Spacer()

            Button {
                controller.abortSession()
            } label: {
                Text("Unlock Early (Interrupt Session)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.red.opacity(0.85))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(Color.red.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
    }

    private func alarmOverlay(secondsLeft: Int) -> some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 64))
                .foregroundColor(.red)

            Text("PHONE MOVED!")
                .font(.system(size: 28, weight: .black))
                .foregroundColor(.red)

            Text("Put your phone back flat inside the vault within \(secondsLeft)s or your session will fail.")
                .font(.system(size: 16))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)

            Spacer()

            Button {
                controller.abortSession()
            } label: {
                Text("Give Up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Color.red)
                    .clipShape(Capsule())
            }
        }
    }

    private func resultOverlay(success: Bool) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 72))
                .foregroundColor(success ? .green : .red)

            Text(success ? "Vault Completed!" : "Session Interrupted")
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(.white)

            Text(success ? "You stayed focused for \(minutes) minutes." : "You unlocked or moved your phone before the timer finished.")
                .font(.system(size: 15))
                .foregroundColor(.vaultSecondaryText)
                .multilineTextAlignment(.center)

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("Back to Home")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.white)
                    .clipShape(Capsule())
            }
        }
    }
}
