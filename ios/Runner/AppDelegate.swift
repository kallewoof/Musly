import Flutter
import UIKit
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Configure audio session for background playback
    do {
      let audioSession = AVAudioSession.sharedInstance()
      try audioSession.setCategory(.playback, mode: .default, options: [])
      try audioSession.setActive(true)
      print("Audio session configured for background playback")
    } catch {
      print("Failed to configure audio session: \(error)")
    }
    
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // Plugins register here, not at launch: with the UIScene lifecycle (required of apps built with the
  // iOS 27 SDK, which otherwise do not launch) there is no window or view controller yet at launch.
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let registry = engineBridge.pluginRegistry
    GeneratedPluginRegistrant.register(with: registry)

    // iOS System Integration Plugin
    if let systemPluginRegistrar = registry.registrar(forPlugin: "iOSSystemPlugin") {
      iOSSystemPlugin.register(with: systemPluginRegistrar)
    }

    // iOS Bluetooth/CarPlay Plugin
    if let bluetoothPluginRegistrar = registry.registrar(forPlugin: "iOSBluetoothPlugin") {
      iOSBluetoothPlugin.register(with: bluetoothPluginRegistrar)
    }

    if let favoriteControlRegistrar = registry.registrar(forPlugin: "FavoriteControlPlugin") {
      FavoriteControlPlugin.register(with: favoriteControlRegistrar)
    }

    if let nowPlayingClaimRegistrar = registry.registrar(forPlugin: "NowPlayingClaimPlugin") {
      NowPlayingClaimPlugin.register(with: nowPlayingClaimRegistrar)
    }

    // AirPlay button platform view
    if let airPlayRegistrar = registry.registrar(forPlugin: "AirPlayButtonFactory") {
      registerAirPlayButtonFactory(with: airPlayRegistrar)
    }
  }
  
  override func applicationWillResignActive(_ application: UIApplication) {
    // Keep audio session active when app goes to background
  }
  
  override func applicationDidEnterBackground(_ application: UIApplication) {
    // Maintain audio playback in background
  }
  
  override func applicationWillTerminate(_ application: UIApplication) {
    // Clean up audio session
    let audioSession = AVAudioSession.sharedInstance()
    try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
  }
}
