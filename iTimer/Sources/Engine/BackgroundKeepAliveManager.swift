import Foundation
import AVFoundation
import CoreLocation
import UIKit
import Combine

/// Optional background execution manager ("Run in Background", OFF by default).
///
/// Method A — Silent Audio: an inaudible zero-amplitude PCM loop through
///   `AVAudioSession.Category.playback` with `.mixWithOthers`, so it never
///   interrupts the user's music or videos, backed by the `audio`
///   UIBackgroundMode.
///
/// Method B — Location Services: low-power continuous background location
///   updates (`allowsBackgroundLocationUpdates = true`,
///   `pausesLocationUpdatesAutomatically = false`,
///   `desiredAccuracy = kCLLocationAccuracyThreeKilometers`), backed by the
///   `location` UIBackgroundMode and the Always/WhenInUse usage strings.
///
/// Method C — Hybrid: both simultaneously, for maximum persistence against
/// iOS Jetsam / suspension.
@MainActor
final class BackgroundKeepAliveManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = BackgroundKeepAliveManager()

    // MARK: Published state

    @Published private(set) var isRunning = false
    @Published private(set) var audioActive = false
    @Published private(set) var locationActive = false
    @Published private(set) var locationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var lastKeepAliveEvent: Date?

    private var audioPlayer: AVAudioPlayer?
    private var locationManager: CLLocationManager?
    private var audioSessionConfigured = false

    private override init() {
        super.init()
    }

    // MARK: Lifecycle

    func update(settings: SettingsStore) {
        let shouldRun = settings.backgroundRunEnabled
        if shouldRun {
            switch settings.keepAliveMethod {
            case .silentAudio: startAudio(); stopLocation()
            case .location:    stopAudio();  startLocation()
            case .hybrid:      startAudio(); startLocation()
            }
        } else {
            stopAudio()
            stopLocation()
        }
        isRunning = audioActive || locationActive
    }

    func stopAll() {
        stopAudio()
        stopLocation()
        isRunning = false
    }

    // MARK: Method A — Silent audio

    /// Synthesizes a 5-second zero-amplitude PCM WAV in memory and loops it.
    private func startAudio() {
        guard !audioActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback,
                                    mode: .default,
                                    options: [.mixWithOthers])
            try session.setActive(true, options: [])
            audioSessionConfigured = true

            let data = Self.silentWAVData(seconds: 5)
            let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
            player.numberOfLoops = -1      // loop forever
            player.volume = 0              // zero-amplitude, inaudible
            player.prepareToPlay()
            guard player.play() else {
                throw NSError(domain: "com.itimer.keepalive", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Audio player refused to start"])
            }
            audioPlayer = player
            audioActive = true
            lastKeepAliveEvent = Date()
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .success,
                                            message: "Silent audio keep-alive started (mixWithOthers, volume 0)"))
        } catch {
            audioActive = false
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .failure,
                                            message: "Silent audio failed: \(error.localizedDescription)"))
        }
    }

    private func stopAudio() {
        audioPlayer?.stop()
        audioPlayer = nil
        if audioActive {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .info,
                                            message: "Silent audio keep-alive stopped"))
        }
        audioActive = false
        if audioSessionConfigured {
            try? AVAudioSession.sharedInstance().setActive(false,
                                                            options: [.notifyOthersOnDeactivation])
            audioSessionConfigured = false
        }
    }

    /// Builds a 16-bit mono 8 kHz PCM WAV containing pure silence.
    nonisolated static func silentWAVData(seconds: Double) -> Data {
        let sampleRate = 8000
        let totalSamples = Int(Double(sampleRate) * seconds)
        let dataSize = totalSamples * 2                    // 16-bit mono
        var pcm = Data(count: dataSize)                    // zeros = silence
        var wav = Data()
        func append(_ s: String) { wav.append(contentsOf: s.utf8) }
        func append32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF")
        append32(UInt32(36 + dataSize))
        append("WAVE")
        append("fmt ")
        append32(16)                        // PCM chunk size
        append16(1)                         // PCM format
        append16(1)                         // mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))    // byte rate
        append16(2)                         // block align
        append16(16)                        // bits per sample
        append("data")
        append32(UInt32(dataSize))
        wav.append(pcm)
        return wav
    }

    // MARK: Method B — Location services

    func requestLocationPermission() {
        let manager = ensureLocationManager()
        locationStatus = manager.authorizationStatus
        switch locationStatus {
        case .notDetermined:
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .failure,
                                            message: "Location permission denied — enable it in Settings ▸ Privacy ▸ Location Services"))
        default:
            startLocation()
        }
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let locationManager { return locationManager }
        let m = CLLocationManager()
        m.delegate = self
        locationManager = m
        return m
    }

    private func startLocation() {
        let manager = ensureLocationManager()
        locationStatus = manager.authorizationStatus
        guard locationStatus == .authorizedAlways || locationStatus == .authorizedWhenInUse else {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .failure,
                                            message: "Location keep-alive needs permission — tap Request Permission"))
            return
        }
        manager.delegate = self
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.startUpdatingLocation()
        locationActive = true
        lastKeepAliveEvent = Date()
        SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .success,
                                        message: "Location keep-alive started (3 km accuracy, no auto-pause)"))
    }

    private func stopLocation() {
        locationManager?.stopUpdatingLocation()
        if locationActive {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .info,
                                            message: "Location keep-alive stopped"))
        }
        locationActive = false
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.locationStatus = manager.authorizationStatus
            if manager.authorizationStatus == .authorizedAlways
                || manager.authorizationStatus == .authorizedWhenInUse {
                if SettingsStore.shared.backgroundRunEnabled,
                   SettingsStore.shared.keepAliveMethod == .location
                    || SettingsStore.shared.keepAliveMethod == .hybrid {
                    self.startLocation()
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            self.lastKeepAliveEvent = Date()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            SharedStore.appendSyncLog(.init(date: Date(), channel: .keepalive, outcome: .failure,
                                            message: "Location error: \(error.localizedDescription)"))
        }
    }
}
