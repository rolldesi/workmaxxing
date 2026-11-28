import Accelerate
import AudioToolbox
import CoreAudio
import SwiftUI

/// Live spectrum of Spotify's own audio, read through a Core Audio process tap
/// (macOS 14.2+, asks once for system-audio permission). When the tap hears
/// nothing (permission denied, or playback on another device) the bars stay
/// flat and the view says why.
final class SpotifyAudioSpectrum: @unchecked Sendable {
    static let shared = SpotifyAudioSpectrum()
    static let bandCount = 64

    private let lock = NSLock()
    private var bands = [Float](repeating: 0, count: SpotifyAudioSpectrum.bandCount)
    private var lastSignal = Date.distantPast

    /// Tap lifecycle; serial.
    private let control = DispatchQueue(label: "workmaxxing.spectrum.control")
    /// Audio callbacks and FFT state; serial, separate so stopping never waits on itself.
    private let io = DispatchQueue(label: "workmaxxing.spectrum.io", qos: .userInteractive)
    private var users = 0
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// What the current tap was built from; a change (Spotify relaunched, output switched) rebuilds it.
    private var tapProcesses: [AudioObjectID] = []
    private var tapOutputUID: String?
    private var watchdog: DispatchSourceTimer?

    // Spectrum after cava (github.com/karlstav/cava, MIT): 4096-point FFT every
    // 1024 samples, log bands averaged with an EQ tilt, gravity falloff, light
    // smoothing and auto-gain so the loudest bar just reaches the top.
    private let fftSize = 4096
    private let log2n: vDSP_Length = 12
    private let hop = 1024
    private let noiseReduction: Float = 0.7
    private let fftSetup: FFTSetup
    private let window: [Float]
    private var samples: [Float]
    private var fill = 0
    private var sampleRate: Double = 48_000
    private var bandLow: [Int] = []
    private var bandHigh: [Int] = []
    private var bandEQ: [Float] = []
    private var bandsRate: Double = 0
    private var peaks = [Float](repeating: 0, count: SpotifyAudioSpectrum.bandCount)
    private var falls = [Float](repeating: 0, count: SpotifyAudioSpectrum.bandCount)
    private var memory = [Float](repeating: 0, count: SpotifyAudioSpectrum.bandCount)
    private var previous = [Float](repeating: 0, count: SpotifyAudioSpectrum.bandCount)
    private var sensitivity: Float = 1
    private var sensitivityRamping = true

    private init() {
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.window = window
        samples = [Float](repeating: 0, count: fftSize)
    }

    func acquire() {
        control.async {
            self.users += 1
            guard self.users == 1 else { return }
            self.startTap()
            // Spotify may start, relaunch or change output after the visualizer opens.
            let timer = DispatchSource.makeTimerSource(queue: self.control)
            timer.schedule(deadline: .now() + 3, repeating: 3)
            timer.setEventHandler { self.rebuildIfChanged() }
            timer.resume()
            self.watchdog = timer
        }
    }

    func release() {
        control.async {
            self.users = max(0, self.users - 1)
            guard self.users == 0 else { return }
            self.watchdog?.cancel()
            self.watchdog = nil
            self.stopTap()
        }
    }

    /// Band levels 0...1, bass first, and whether audio has been heard in the
    /// last 10 s (quiet intros and gaps still count as live).
    func levels(at date: Date, playing: Bool) -> (bands: [Float], live: Bool) {
        lock.lock()
        let live = date.timeIntervalSince(lastSignal) < 10
        let current = bands
        lock.unlock()
        return (playing && live ? current : [Float](repeating: 0, count: Self.bandCount), live)
    }

    // MARK: Tap

    private func rebuildIfChanged() {
        guard Self.spotifyProcesses() != tapProcesses || Self.defaultOutputUID() != tapOutputUID else { return }
        stopTap()
        startTap()
    }

    private func startTap() {
        guard #available(macOS 14.2, *) else { return }
        let processes = Self.spotifyProcesses()
        tapProcesses = processes
        tapOutputUID = Self.defaultOutputUID()
        guard !processes.isEmpty else { return }

        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return }
        tapID = tap

        guard let outputUID = tapOutputUID else { stopTap(); return }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Workmaxxing Visualizer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device) == noErr else { stopTap(); return }
        aggregateID = device

        var rate: Float64 = 48_000
        var address = Self.address(kAudioDevicePropertyNominalSampleRate)
        var size = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 {
            io.async { self.sampleRate = rate }
        }

        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { [weak self] _, input, _, _, _ in
            self?.consume(input)
        }
        guard status == noErr, let proc else { stopTap(); return }
        procID = proc
        if AudioDeviceStart(device, proc) != noErr { stopTap() }
    }

    private func stopTap() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Core Audio process objects belonging to Spotify (the app and its helpers).
    private static func spotifyProcesses() -> [AudioObjectID] {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var bundleAddress = Self.address(kAudioProcessPropertyBundleID)
            var bundle: CFString = "" as CFString
            var bundleSize = UInt32(MemoryLayout<CFString>.size)
            let status = withUnsafeMutablePointer(to: &bundle) {
                AudioObjectGetPropertyData(id, &bundleAddress, 0, nil, &bundleSize, $0)
            }
            return status == noErr && (bundle as String).hasPrefix("com.spotify.client")
        }
    }

    private static func defaultOutputUID() -> String? {
        var address = Self.address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }
        address = Self.address(kAudioDevicePropertyDeviceUID)
        var uid: CFString = "" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
        }
        return status == noErr ? uid as String : nil
    }

    // MARK: Analysis (io queue)

    private func consume(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let data = first.mData else { return }
        let channels = buffers.count == 1 ? max(1, Int(first.mNumberChannels)) : 1
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        let pointer = data.assumingMemoryBound(to: Float.self)
        for frame in 0..<frames {
            var value: Float = 0
            for channel in 0..<channels { value += pointer[frame * channels + channel] }
            samples[fill] = value / Float(channels)
            fill += 1
            if fill == fftSize {
                analyze()
                samples.replaceSubrange(0..<(fftSize - hop), with: samples[hop..<fftSize])
                fill = fftSize - hop
            }
        }
    }

    /// Bin ranges and EQ for log-spaced bands from 50 Hz to 10 kHz. Bass bands
    /// narrower than a bin get one bin each, as cava does.
    private func configureBands() {
        let count = Self.bandCount
        let half = fftSize / 2
        let binHz = sampleRate / Double(fftSize)
        let low = 50.0
        let high = min(10_000, sampleRate / 2 - binHz)
        var edges = (0...count).map { index in
            min(half - 1, max(1, Int((low * pow(high / low, Double(index) / Double(count)) / binHz).rounded())))
        }
        for index in 1...count where edges[index] <= edges[index - 1] {
            edges[index] = min(half - 1, edges[index - 1] + 1)
        }
        bandLow = (0..<count).map { edges[$0] }
        bandHigh = (0..<count).map { max(edges[$0], edges[$0 + 1] - 1) }
        // Pink-noise tilt (freq^0.85) so treble moves as much as bass; averaged over the band's bins.
        bandEQ = (0..<count).map { index in
            Float(pow(Double(edges[index + 1]) * binHz, 0.85)) / Float(bandHigh[index] - bandLow[index] + 1)
        }
        bandsRate = sampleRate
    }

    private func analyze() {
        if bandsRate != sampleRate { configureBands() }
        let half = fftSize / 2
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(fftSize))
        var windowed = [Float](repeating: 0, count: fftSize)
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realBuffer in
            imag.withUnsafeMutableBufferPointer { imagBuffer in
                var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imagBuffer.baseAddress!)
                windowed.withUnsafeBufferPointer { samplesBuffer in
                    samplesBuffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
            }
        }
        var magnitude = [Float](repeating: 0, count: half)
        var length = Int32(half)
        vvsqrtf(&magnitude, power, &length)

        // cava's smoothing at our frame rate: gravity falloff from each peak,
        // a leaky integral, then auto-gain (fast down on overshoot, slow up).
        let silent = peak < 0.0005
        let framerateMod = Float(66 / (sampleRate / Double(hop)))
        let gravityMod = pow(framerateMod, 2.5) * 2 / noiseReduction
        let integralMod = pow(framerateMod, 0.1)
        var overshoot = false
        var next = [Float](repeating: 0, count: Self.bandCount)
        for band in 0..<Self.bandCount {
            var sum: Float = 0
            for bin in bandLow[band]...bandHigh[band] { sum += magnitude[bin] }
            var value = sum * bandEQ[band] * 1e-5 * sensitivity
            if value < previous[band] {
                value = max(0, peaks[band] * (1 - falls[band] * falls[band] * gravityMod))
                falls[band] += 0.028
            } else {
                peaks[band] = value
                falls[band] = 0
            }
            previous[band] = value
            value = memory[band] * noiseReduction / integralMod + value
            memory[band] = value
            if value > 1 {
                overshoot = true
                value = 1
            }
            next[band] = value
        }
        if overshoot {
            sensitivity *= 1 - 0.02 * framerateMod
            sensitivityRamping = false
        } else if !silent {
            sensitivity *= 1 + 0.001 * framerateMod
            if sensitivityRamping { sensitivity *= 1 + 0.1 * framerateMod }
        }

        lock.lock()
        bands = next
        if !silent { lastSignal = Date() }
        lock.unlock()
    }
}

enum SpotifyVisualizerStyle: String {
    case focus, lights
}

enum SpotifyVisualizerDrawing {
    /// Strongest band in group `index` of `count` (bass first), so narrow
    /// views still show each band's own movement instead of a blend.
    static func level(_ levels: [Float], _ index: Int, of count: Int) -> CGFloat {
        let total = levels.count
        let start = min(total - 1, index * total / count)
        let end = min(total, max(start + 1, (index + 1) * total / count))
        return CGFloat(levels[start..<end].max() ?? 0)
    }

    static func neon(_ index: Int, of count: Int, time: Double) -> Color {
        let hue = (Double(index) / Double(max(count, 1)) + time * 0.04).truncatingRemainder(dividingBy: 1)
        return Color(hue: hue, saturation: 0.8, brightness: 0.82)
    }

    /// One bar per band, bass on the left. Focus: white lines around a centre
    /// line. Lights: neon LED columns from the floor with a faint glow.
    static func drawBars(_ context: GraphicsContext, size: CGSize, levels: [Float], style: SpotifyVisualizerStyle, time: Double) {
        if style == .focus {
            let count = min(levels.count, max(8, Int(size.width / 7)))
            let slot = size.width / CGFloat(count)
            let mid = size.height / 2
            var path = Path()
            for index in 0..<count {
                let x = (CGFloat(index) + 0.5) * slot
                let height = max(1, level(levels, index, of: count) * size.height * 0.95)
                path.move(to: CGPoint(x: x, y: mid - height / 2))
                path.addLine(to: CGPoint(x: x, y: mid + height / 2))
            }
            context.stroke(path, with: .color(.white), lineWidth: min(3, max(1.5, slot * 0.3)))
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: mid))
            baseline.addLine(to: CGPoint(x: size.width, y: mid))
            context.stroke(baseline, with: .color(.white.opacity(0.22)), lineWidth: 0.5)
            return
        }

        let count = min(levels.count, max(8, Int(size.width / 14)))
        let slot = size.width / CGFloat(count)
        let barWidth = slot * 0.72
        let segment = max(3, size.height / 26)
        let gap = segment * 0.35
        func draw(_ context: GraphicsContext) {
            for index in 0..<count {
                let lit = Int((level(levels, index, of: count) * size.height / (segment + gap)).rounded())
                let color = neon(index, of: count, time: time)
                for step in 0..<lit {
                    let rect = CGRect(
                        x: CGFloat(index) * slot + (slot - barWidth) / 2,
                        y: size.height - CGFloat(step + 1) * (segment + gap) + gap,
                        width: barWidth,
                        height: segment
                    )
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(color))
                }
            }
        }
        context.drawLayer { glow in
            glow.opacity = 0.45
            glow.addFilter(.blur(radius: 6))
            draw(glow)
        }
        draw(context)
    }

    /// The bars wrapped into a ring: bass at the bottom where both ends meet,
    /// treble at the top.
    static func drawRing(_ context: GraphicsContext, size: CGSize, levels: [Float], style: SpotifyVisualizerStyle, time: Double) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) / 2
        let inner = radius * 0.42
        let reach = radius - inner - 3
        let count = max(48, Int(2 * .pi * inner / (style == .focus ? 4 : 6)))
        func draw(_ context: GraphicsContext) {
            var path = Path()
            for index in 0..<count {
                let angle = Double(index) / Double(count) * 2 * .pi + .pi / 2
                let u = abs(2 * Double(index) / Double(count) - 1)
                let band = Int(((1 - u) * Double(levels.count - 1)).rounded())
                let length = max(1.5, CGFloat(levels[band]) * reach)
                let direction = CGPoint(x: cos(angle), y: sin(angle))
                let start = CGPoint(x: center.x + direction.x * inner, y: center.y + direction.y * inner)
                let end = CGPoint(x: center.x + direction.x * (inner + length), y: center.y + direction.y * (inner + length))
                if style == .focus {
                    path.move(to: start)
                    path.addLine(to: end)
                } else {
                    var line = Path()
                    line.move(to: start)
                    line.addLine(to: end)
                    context.stroke(line, with: .color(neon(index, of: count, time: time)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
            }
            if style == .focus { context.stroke(path, with: .color(.white), lineWidth: 1.5) }
            let circle = Path(ellipseIn: CGRect(x: center.x - inner + 4, y: center.y - inner + 4, width: (inner - 4) * 2, height: (inner - 4) * 2))
            context.stroke(circle, with: .color(.white.opacity(style == .focus ? 0.3 : 0.15)), lineWidth: 1)
        }
        if style == .lights {
            context.drawLayer { glow in
                glow.opacity = 0.45
                glow.addFilter(.blur(radius: 5))
                draw(glow)
            }
        }
        draw(context)
    }
}

/// Song name over reactive bars. Opened by the waveform button, or shown on
/// its own when the Spotify tab is wide but short.
struct SpotifyVisualizerView: View {
    let close: (() -> Void)?
    @ObservedObject private var spotify = SpotifyModel.shared
    @AppStorage("cmuxFork.spotify.visualizerStyle") private var styleRaw = SpotifyVisualizerStyle.focus.rawValue
    @State private var hovering = false

    private var style: SpotifyVisualizerStyle { SpotifyVisualizerStyle(rawValue: styleRaw) ?? .focus }
    private var playing: Bool { spotify.status == .playing }

    var body: some View {
        GeometryReader { geometry in
            let titleSize = min(34, max(14, geometry.size.height * 0.11))
            TimelineView(.animation(minimumInterval: 1.0 / 45, paused: !playing)) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let reading = SpotifyAudioSpectrum.shared.levels(at: timeline.date, playing: playing)
                let levels = reading.bands
                ZStack {
                    style == .focus ? Color.black : Color(red: 0.04, green: 0.04, blue: 0.06)
                    VStack(spacing: 4) {
                        title(size: titleSize, time: time)
                        Text(spotify.artist)
                            .font(.system(size: max(10, titleSize * 0.45), weight: style == .focus ? .light : .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                        Canvas { context, size in
                            SpotifyVisualizerDrawing.drawBars(context, size: size, levels: levels, style: style, time: time)
                        }
                        .padding(.top, 6)
                        if playing && !reading.live { SpotifyNoAudioHint(compact: false) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if hovering { SpotifyVisualizerControls(styleRaw: $styleRaw, close: close, iconOnly: false).padding(10) }
        }
        .onHover { hovering = $0 }
        .onAppear { SpotifyAudioSpectrum.shared.acquire() }
        .onDisappear { SpotifyAudioSpectrum.shared.release() }
    }

    @ViewBuilder
    private func title(size: CGFloat, time: Double) -> some View {
        let text = Text(spotify.track.isEmpty ? String(localized: "spotify.nothingPlaying", defaultValue: "Nothing playing") : spotify.track)
            .lineLimit(1)
        if style == .focus {
            text.font(.system(size: size, weight: .ultraLight)).tracking(size * 0.08).foregroundStyle(.white)
        } else {
            text.font(.system(size: size, weight: .semibold)).foregroundStyle(.white)
        }
    }
}

/// Small tabs with the visualizer on: the bars wrapped into a ring.
struct SpotifyVisualizerRing: View {
    let close: () -> Void
    @ObservedObject private var spotify = SpotifyModel.shared
    @AppStorage("cmuxFork.spotify.visualizerStyle") private var styleRaw = SpotifyVisualizerStyle.focus.rawValue
    @State private var hovering = false

    var body: some View {
        let style = SpotifyVisualizerStyle(rawValue: styleRaw) ?? .focus
        let playing = spotify.status == .playing
        GeometryReader { geometry in
            VStack(spacing: 4) {
                TimelineView(.animation(minimumInterval: 1.0 / 45, paused: !playing)) { timeline in
                    let reading = SpotifyAudioSpectrum.shared.levels(at: timeline.date, playing: playing)
                    Canvas { context, size in
                        SpotifyVisualizerDrawing.drawRing(context, size: size, levels: reading.bands, style: style,
                                                          time: timeline.date.timeIntervalSinceReferenceDate)
                    }
                    .overlay {
                        if playing && !reading.live { SpotifyNoAudioHint(compact: true) }
                    }
                }
                if geometry.size.height > 150 {
                    Text(spotify.track).font(.system(size: 11, weight: style == .focus ? .light : .bold)).lineLimit(1)
                        .foregroundStyle(.white)
                }
            }
            .padding(8)
        }
        .background(Color.black)
        .overlay(alignment: .topTrailing) {
            if hovering { SpotifyVisualizerControls(styleRaw: $styleRaw, close: close, iconOnly: true).padding(6) }
        }
        .onHover { hovering = $0 }
        .onAppear { SpotifyAudioSpectrum.shared.acquire() }
        .onDisappear { SpotifyAudioSpectrum.shared.release() }
    }
}

/// Shown while Spotify plays but no audio reaches the visualizer: usually the
/// system-audio permission was declined, or playback is on another device.
private struct SpotifyNoAudioHint: View {
    let compact: Bool

    private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        let message = String(localized: "spotify.visualizer.noAudio",
                             defaultValue: "No audio from Spotify on this Mac. Allow Workmaxxing under Privacy & Security › Screen & System Audio Recording › System Audio Recording Only.")
        if compact {
            Button(action: openSettings) {
                Image(systemName: "speaker.slash").font(.system(size: 16)).foregroundStyle(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help(message)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "speaker.slash")
                Text(message).lineLimit(2)
                Button(String(localized: "spotify.visualizer.openSettings", defaultValue: "Open Settings"), action: openSettings)
                    .buttonStyle(.plain)
                    .underline()
            }
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.65))
        }
    }
}

/// Hover controls: Focus/Lights switch, play/pause, next, and close.
private struct SpotifyVisualizerControls: View {
    @Binding var styleRaw: String
    let close: (() -> Void)?
    let iconOnly: Bool
    @ObservedObject private var spotify = SpotifyModel.shared

    var body: some View {
        let lights = styleRaw == SpotifyVisualizerStyle.lights.rawValue
        HStack(spacing: 10) {
            Button {
                styleRaw = (lights ? SpotifyVisualizerStyle.focus : .lights).rawValue
            } label: {
                if iconOnly {
                    Image(systemName: lights ? "sparkles" : "circle.lefthalf.filled")
                } else {
                    Label(lights ? String(localized: "spotify.visualizer.lights", defaultValue: "Lights")
                                 : String(localized: "spotify.visualizer.focus", defaultValue: "Focus"),
                          systemImage: lights ? "sparkles" : "circle.lefthalf.filled")
                }
            }
            .help(String(localized: "spotify.visualizer.style", defaultValue: "Switch between Focus and Lights"))
            if !iconOnly {
                Button(action: spotify.playPause) { Image(systemName: spotify.status == .playing ? "pause.fill" : "play.fill") }
                Button(action: spotify.next) { Image(systemName: "forward.end.fill") }
            }
            if let close {
                Button(action: close) { Image(systemName: iconOnly ? "record.circle" : "xmark") }
                    .help(String(localized: "spotify.visualizer.close", defaultValue: "Back to player"))
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.55)))
    }
}
