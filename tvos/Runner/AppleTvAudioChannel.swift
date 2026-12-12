import AVFoundation
import Flutter
import UIKit

/// Exposes a lightweight audio-capability probe to Dart on tvOS.
///
/// Unlike Android there is no API for a third-party app to learn the receiver's
/// supported codecs, so this probe reports decode-everything and focuses on what
/// tvOS does expose: the output channel count and the route. That drives
/// multichannel-PCM vs stereo-downmix through the shared device-profile builder.
///
/// Method channel `moonfin/appletv_audio` (method `audioCapabilities`) +
/// event channel `moonfin/appletv_audio_events` (pushes on route changes).
final class AppleTvAudioChannel: NSObject {
    private let methodChannel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel
    private var eventSink: FlutterEventSink?

    init(messenger: FlutterBinaryMessenger) {
        methodChannel = FlutterMethodChannel(
            name: "moonfin/appletv_audio", binaryMessenger: messenger)
        eventChannel = FlutterEventChannel(
            name: "moonfin/appletv_audio_events", binaryMessenger: messenger)
        super.init()
        methodChannel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        eventChannel.setStreamHandler(self)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "audioCapabilities":
            result(MainActor.assumeIsolated { AppleTvAudioChannel.currentCapabilities() })
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// Reads the current output capabilities, focused on the output channel count.
    /// Leaves out `maxPcmChannels` when the count can't be trusted, so Dart keeps
    /// the last one it detected.
    @MainActor
    static func currentCapabilities() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let route = resolveRouteType(session)
        // The engine stream-copies AC3 and EAC3 into the fMP4 it hands AVPlayer, so those
        // reach HDMI as a bitstream and the system decides what the receiver gets. Every
        // other codec is decoded to PCM before the player sees it.
        let bitstreamsToHdmi = route == "hdmi"
        var capabilities: [String: Any] = [
            "activeRouteType": route,
            "routeSupportsHdAudio": false,
            "canDecodeAc3": true,
            "canDecodeEac3": true,
            "canDecodeDts": true,
            "canDecodeDtsHd": true,
            "canDecodeTrueHd": true,
            "canDecodeFlac": true,
            "canPassthroughAc3": bitstreamsToHdmi,
            "canPassthroughEac3": bitstreamsToHdmi,
            "canPassthroughEac3Joc": bitstreamsToHdmi,
            "canPassthroughDts": false,
            "canPassthroughDtsHd": false,
            "canPassthroughDtsX": false,
            "canPassthroughTrueHd": false,
            "canPassthroughTrueHdJoc": false,
        ]
        if let channels = negotiatedMaxOutputChannels(session) {
            capabilities["maxPcmChannels"] = max(2, channels)
        }
        return capabilities
    }

    /// The output channel count, or nil before playback has negotiated it:
    /// an idle session reports the idle HDMI link, which is often stereo.
    @MainActor
    private static func negotiatedMaxOutputChannels(_ session: AVAudioSession) -> Int? {
        let current = session.maximumOutputNumberOfChannels
        if current > 2 || AetherPlayerWrapper.hasActiveSession {
            return current
        }
        return nil
    }

    private static func resolveRouteType(_ session: AVAudioSession) -> String {
        for output in session.currentRoute.outputs where output.portType == .HDMI {
            return "hdmi"
        }
        return "other"
    }

    private func emit() {
        DispatchQueue.main.async { [weak self] in
            let caps = MainActor.assumeIsolated { AppleTvAudioChannel.currentCapabilities() }
            self?.eventSink?(caps)
        }
    }

    @objc private func routeChanged(_ notification: Notification) {
        emit()
    }
}

extension AppleTvAudioChannel: FlutterStreamHandler {
    func onListen(
        withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink
    ) -> FlutterError? {
        eventSink = events
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(routeChanged(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil)
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        NotificationCenter.default.removeObserver(
            self, name: AVAudioSession.routeChangeNotification, object: nil)
        eventSink = nil
        return nil
    }
}
