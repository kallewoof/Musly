import AVFoundation
import Flutter

/// The native end of the Dart PlayButtonClaim. iOS sends headphone and lock-screen presses to the app that last
/// played sound, whichever app is open; half a second of silence played here makes that app Musly.
class NowPlayingClaimPlugin: NSObject, FlutterPlugin {
  private var player: AVAudioPlayer?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.devid.musly/now_playing_claim", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(NowPlayingClaimPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "claim" else {
      result(FlutterMethodNotImplemented)
      return
    }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [])
      try session.setActive(true)
      let player = try AVAudioPlayer(data: NowPlayingClaimPlugin.silence)
      guard player.play() else {
        result(FlutterError(code: "NOT_PLAYED", message: "the silence did not start playing", details: nil))
        return
      }
      self.player = player
      result(nil)
    } catch {
      result(FlutterError(code: "CLAIM_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  /// Half a second of silence as a WAV file: 8 kHz, 16-bit, mono.
  private static let silence: Data = {
    let sampleRate: UInt32 = 8000
    let dataSize: UInt32 = sampleRate / 2 * 2
    var wav = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
    }
    wav.append(contentsOf: Array("RIFF".utf8))
    append(36 + dataSize)
    wav.append(contentsOf: Array("WAVEfmt ".utf8))
    append(UInt32(16))  // size of the format chunk
    append(UInt16(1))  // PCM
    append(UInt16(1))  // channels
    append(sampleRate)
    append(sampleRate * 2)  // bytes per second
    append(UInt16(2))  // bytes per sample frame
    append(UInt16(16))  // bits per sample
    wav.append(contentsOf: Array("data".utf8))
    append(dataSize)
    wav.append(Data(count: Int(dataSize)))
    return wav
  }()
}
