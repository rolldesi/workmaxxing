import AppKit
import SwiftUI

/// One shared timer, so every Pomodoro tab shows the same session and it
/// keeps running when its tab closes.
@MainActor
final class PomodoroModel: ObservableObject {
    static let shared = PomodoroModel()

    enum Phase: Hashable, CaseIterable {
        case focus, shortBreak, longBreak

        var title: String {
            switch self {
            case .focus: return String(localized: "pomodoro.phase.focus", defaultValue: "Focus")
            case .shortBreak: return String(localized: "pomodoro.phase.shortBreak", defaultValue: "Short Break")
            case .longBreak: return String(localized: "pomodoro.phase.longBreak", defaultValue: "Long Break")
            }
        }

        var tint: Color {
            switch self {
            case .focus: return Color(red: 0.90, green: 0.33, blue: 0.27)
            case .shortBreak: return Color(red: 0.20, green: 0.66, blue: 0.62)
            case .longBreak: return Color(red: 0.30, green: 0.50, blue: 0.88)
            }
        }
    }

    struct Preset: Hashable {
        let focus: Int
        let shortBreak: Int
        let longBreak: Int
    }

    static let presets = [
        Preset(focus: 25, shortBreak: 5, longBreak: 15),
        Preset(focus: 50, shortBreak: 10, longBreak: 30),
        Preset(focus: 90, shortBreak: 20, longBreak: 30),
        Preset(focus: 15, shortBreak: 3, longBreak: 10),
    ]

    @Published var focusMinutes: Int { didSet { settingsChanged() } }
    @Published var shortBreakMinutes: Int { didSet { settingsChanged() } }
    @Published var longBreakMinutes: Int { didSet { settingsChanged() } }
    @Published var roundsBeforeLongBreak: Int { didSet { settingsChanged() } }
    @Published var autoStartNext: Bool { didSet { settingsChanged() } }

    @Published private(set) var phase: Phase = .focus
    @Published private(set) var remaining: TimeInterval = 0
    @Published private(set) var isRunning = false
    /// Focus sessions finished since the last long break.
    @Published private(set) var completedRounds = 0

    private var endDate: Date?
    private var timer: Timer?
    /// Set once the current phase has run at all; until then new lengths apply at once.
    private var phaseStarted = false
    private let defaults = UserDefaults.standard

    private init() {
        func stored(_ key: String, _ fallback: Int) -> Int {
            let value = UserDefaults.standard.integer(forKey: "cmuxFork.pomodoro.\(key)")
            return value > 0 ? value : fallback
        }
        focusMinutes = stored("focus", 25)
        shortBreakMinutes = stored("shortBreak", 5)
        longBreakMinutes = stored("longBreak", 15)
        roundsBeforeLongBreak = stored("rounds", 4)
        autoStartNext = UserDefaults.standard.bool(forKey: "cmuxFork.pomodoro.autoStart")
        remaining = duration(of: .focus)
    }

    func duration(of phase: Phase) -> TimeInterval {
        switch phase {
        case .focus: return TimeInterval(focusMinutes * 60)
        case .shortBreak: return TimeInterval(shortBreakMinutes * 60)
        case .longBreak: return TimeInterval(longBreakMinutes * 60)
        }
    }

    var progress: Double {
        let total = duration(of: phase)
        return total > 0 ? 1 - remaining / total : 0
    }

    var currentPreset: Preset? {
        Self.presets.first { $0.focus == focusMinutes && $0.shortBreak == shortBreakMinutes && $0.longBreak == longBreakMinutes }
    }

    func apply(_ preset: Preset) {
        focusMinutes = preset.focus
        shortBreakMinutes = preset.shortBreak
        longBreakMinutes = preset.longBreak
    }

    func toggle() { isRunning ? pause() : start() }

    func start() {
        guard !isRunning, remaining > 0 else { return }
        endDate = Date().addingTimeInterval(remaining)
        isRunning = true
        phaseStarted = true
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func pause() {
        tick()
        stopTimer(keepPhase: true)
    }

    /// Restarts the current phase from its full length.
    func reset() {
        stopTimer()
        remaining = duration(of: phase)
    }

    /// Jumps to a phase without counting a round.
    func select(_ phase: Phase) {
        stopTimer()
        self.phase = phase
        remaining = duration(of: phase)
    }

    /// Ends the current phase now and moves to the next one.
    func skip() { advance(finished: false) }

    private func tick() {
        guard isRunning, let endDate else { return }
        remaining = max(0, endDate.timeIntervalSinceNow)
        if remaining <= 0 { advance(finished: true) }
    }

    private func advance(finished: Bool) {
        let wasRunning = isRunning
        stopTimer()
        if phase == .focus {
            completedRounds += 1
            phase = completedRounds >= roundsBeforeLongBreak ? .longBreak : .shortBreak
        } else {
            if phase == .longBreak { completedRounds = 0 }
            phase = .focus
        }
        remaining = duration(of: phase)
        if finished {
            NSSound(named: "Glass")?.play()
            NSApp.requestUserAttention(.informationalRequest)
        }
        if autoStartNext && (finished || wasRunning) { start() }
    }

    /// Stops the clock; `pause()` keeps `phaseStarted`, every other caller starts a fresh phase.
    private func stopTimer(keepPhase: Bool = false) {
        if !keepPhase { phaseStarted = false }
        timer?.invalidate()
        timer = nil
        endDate = nil
        isRunning = false
    }

    private func settingsChanged() {
        defaults.set(focusMinutes, forKey: "cmuxFork.pomodoro.focus")
        defaults.set(shortBreakMinutes, forKey: "cmuxFork.pomodoro.shortBreak")
        defaults.set(longBreakMinutes, forKey: "cmuxFork.pomodoro.longBreak")
        defaults.set(roundsBeforeLongBreak, forKey: "cmuxFork.pomodoro.rounds")
        defaults.set(autoStartNext, forKey: "cmuxFork.pomodoro.autoStart")
        if !phaseStarted { remaining = duration(of: phase) }
    }
}

/// Pomodoro tab: phase picker, ring timer, controls, presets and a custom
/// length editor. Small tabs show only the ring and play button.
struct PomodoroView: View {
    @ObservedObject private var model = PomodoroModel.shared
    @State private var showsCustom = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let compact = size.width < 260 || size.height < 300
            ZStack {
                LinearGradient(
                    colors: [model.phase.tint.opacity(0.28), model.phase.tint.opacity(0.06)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .animation(.easeInOut(duration: 0.4), value: model.phase)
                if compact {
                    compactBody(size)
                } else {
                    ScrollView { fullBody(size).frame(minHeight: size.height) }
                }
            }
        }
    }

    private func compactBody(_ size: CGSize) -> some View {
        let ring = max(60, min(size.width, size.height) - 70)
        return VStack(spacing: 8) {
            timerRing(diameter: ring, fontSize: ring * 0.22)
            HStack(spacing: 14) {
                playButton(diameter: 34)
                Button(action: model.skip) { Image(systemName: "forward.end.fill") }
                    .buttonStyle(.plain)
                    .help(String(localized: "pomodoro.skip", defaultValue: "Skip to next"))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fullBody(_ size: CGSize) -> some View {
        let ring = min(size.width - 80, size.height * 0.45, 300)
        return VStack(spacing: 18) {
            Picker("", selection: Binding(get: { model.phase }, set: { model.select($0) })) {
                ForEach(PomodoroModel.Phase.allCases, id: \.self) { phase in
                    Text(phase.title).tag(phase)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            timerRing(diameter: ring, fontSize: ring * 0.2)

            HStack(spacing: 22) {
                Button(action: model.reset) {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 16))
                }
                .help(String(localized: "pomodoro.reset", defaultValue: "Restart this session"))
                playButton(diameter: 54)
                Button(action: model.skip) {
                    Image(systemName: "forward.end.fill").font(.system(size: 16))
                }
                .help(String(localized: "pomodoro.skip", defaultValue: "Skip to next"))
            }
            .buttonStyle(.plain)

            presets
            if showsCustom { customEditor.frame(maxWidth: 360) }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
    }

    private func timerRing(diameter: CGFloat, fontSize: CGFloat) -> some View {
        ZStack {
            Circle().stroke(model.phase.tint.opacity(0.18), lineWidth: max(4, diameter * 0.045))
            Circle()
                .trim(from: 0, to: model.progress)
                .stroke(model.phase.tint, style: StrokeStyle(lineWidth: max(4, diameter * 0.045), lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.5), value: model.progress)
            VStack(spacing: 4) {
                Text(Self.clock(model.remaining))
                    .font(.system(size: fontSize, weight: .semibold, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                Text(model.phase.title)
                    .font(.system(size: max(10, fontSize * 0.26), weight: .medium))
                    .foregroundStyle(.secondary)
                if diameter > 140 { roundDots }
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private var roundDots: some View {
        HStack(spacing: 5) {
            ForEach(0..<model.roundsBeforeLongBreak, id: \.self) { index in
                Circle()
                    .fill(index < model.completedRounds ? model.phase.tint : Color.secondary.opacity(0.3))
                    .frame(width: 7, height: 7)
            }
        }
        .padding(.top, 4)
        .help(String(format: String(localized: "pomodoro.rounds", defaultValue: "%d of %d focus sessions before a long break"),
                     model.completedRounds, model.roundsBeforeLongBreak))
    }

    private func playButton(diameter: CGFloat) -> some View {
        Button(action: model.toggle) {
            Image(systemName: model.isRunning ? "pause.fill" : "play.fill")
                .font(.system(size: diameter * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(model.phase.tint))
                .shadow(color: model.phase.tint.opacity(0.4), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .help(model.isRunning
              ? String(localized: "pomodoro.pause", defaultValue: "Pause")
              : String(localized: "pomodoro.start", defaultValue: "Start"))
    }

    private var presets: some View {
        HStack(spacing: 8) {
            ForEach(PomodoroModel.presets, id: \.self) { preset in
                chip("\(preset.focus) / \(preset.shortBreak)", selected: model.currentPreset == preset && !showsCustom) {
                    model.apply(preset)
                    showsCustom = false
                }
                .help(String(format: String(localized: "pomodoro.preset.help", defaultValue: "%d min focus, %d min break, %d min long break"),
                             preset.focus, preset.shortBreak, preset.longBreak))
            }
            chip(String(localized: "pomodoro.custom", defaultValue: "Custom"), selected: showsCustom || model.currentPreset == nil) {
                showsCustom.toggle()
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(selected ? model.phase.tint : Color.secondary.opacity(0.15)))
                .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private var customEditor: some View {
        VStack(spacing: 10) {
            lengthRow(String(localized: "pomodoro.custom.focus", defaultValue: "Focus"), value: $model.focusMinutes, range: 1...240,
                      unit: String(localized: "pomodoro.unit.min", defaultValue: "min"))
            lengthRow(String(localized: "pomodoro.custom.shortBreak", defaultValue: "Short break"), value: $model.shortBreakMinutes, range: 1...60,
                      unit: String(localized: "pomodoro.unit.min", defaultValue: "min"))
            lengthRow(String(localized: "pomodoro.custom.longBreak", defaultValue: "Long break"), value: $model.longBreakMinutes, range: 1...120,
                      unit: String(localized: "pomodoro.unit.min", defaultValue: "min"))
            lengthRow(String(localized: "pomodoro.custom.rounds", defaultValue: "Long break every"), value: $model.roundsBeforeLongBreak, range: 1...12,
                      unit: String(localized: "pomodoro.unit.sessions", defaultValue: "sessions"))
            Toggle(String(localized: "pomodoro.custom.autoStart", defaultValue: "Start the next session automatically"), isOn: $model.autoStartNext)
                .toggleStyle(.switch)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.1)))
    }

    private func lengthRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, unit: String) -> some View {
        let clamped = Binding(get: { value.wrappedValue }, set: { value.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
        return HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            TextField("", value: clamped, format: .number)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
            Stepper("", value: clamped, in: range).labelsHidden()
            Text(unit).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.up))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%02d:%02d", minutes, secs)
    }
}
