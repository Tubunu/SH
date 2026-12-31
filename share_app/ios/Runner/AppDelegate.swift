import Flutter
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let messenger = engineBridge.applicationRegistrar.messenger()

    let cookieChannel = FlutterMethodChannel(
      name: "com.hengye.share/cookies",
      binaryMessenger: messenger
    )
    cookieChannel.setMethodCallHandler { call, result in
      let store = WKWebsiteDataStore.default().httpCookieStore
      switch call.method {
      case "getCookies":
        store.getAllCookies { cookies in
          let domainPriority: (String) -> Int = { domain in
            if domain.hasSuffix("weibo.com") { return 4 }
            if domain.hasSuffix("weibo.cn") { return 3 }
            if domain.hasSuffix("sina.com.cn") { return 2 }
            return 1
          }
          var merged: [String: String] = [:]
          for cookie in cookies.sorted(by: {
            domainPriority($0.domain.lowercased()) < domainPriority($1.domain.lowercased())
          }) {
            let domain = cookie.domain.lowercased()
            if domain.hasSuffix("weibo.com")
              || domain.hasSuffix("weibo.cn")
              || domain.hasSuffix("sina.com.cn")
              || domain.hasSuffix("sina.cn")
            {
              merged[cookie.name] = cookie.value
            }
          }
          let header = merged
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
          result(header)
        }
      case "clearCookies":
        store.getAllCookies { cookies in
          let group = DispatchGroup()
          for cookie in cookies {
            let domain = cookie.domain.lowercased()
            if domain.hasSuffix("weibo.com")
              || domain.hasSuffix("weibo.cn")
              || domain.hasSuffix("sina.com.cn")
              || domain.hasSuffix("sina.cn")
            {
              group.enter()
              store.delete(cookie) {
                group.leave()
              }
            }
          }
          group.notify(queue: .main) {
            result(true)
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let appRegistrar = engineBridge.applicationRegistrar
    appRegistrar.register(
      ShareLiquidGlassViewFactory(messenger: messenger),
      withId: "com.hengye.share/liquid_glass"
    )

    let platformChannel = FlutterMethodChannel(
      name: "com.hengye.share/platform",
      binaryMessenger: messenger
    )
    platformChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "supportsLiquidGlass":
        if #available(iOS 26.0, *) {
          result(true)
        } else {
          result(false)
        }
      case "setLauncherIcon":
        guard #available(iOS 10.3, *), UIApplication.shared.supportsAlternateIcons else {
          result(false)
          return
        }
        let args = call.arguments as? [String: Any]
        let alias = (args?["alias"] as? String) ?? "Launcher"
        let iconName: String? = (alias == "Launcher") ? nil : alias
        UIApplication.shared.setAlternateIconName(iconName) { error in
          result(error == nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Platform view factory backing Flutter's `ShareLiquidGlass` widget on iOS 26+ (iOS 26 / iOS 27).
/// Uses Apple's native `UIGlassEffect` + `UICornerConfiguration` with zero third-party dependencies.
private final class ShareLiquidGlassViewFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    ShareLiquidGlassPlatformView(
      frame: frame,
      viewId: viewId,
      args: args,
      messenger: messenger
    )
  }
}

private final class ShareGlassHostView: UIView {
  var onReadyForReveal: (() -> Void)?
  private var didTriggerReveal = false

  override func didMoveToWindow() {
    super.didMoveToWindow()
    triggerRevealIfReady()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    triggerRevealIfReady()
  }

  private func triggerRevealIfReady() {
    guard !didTriggerReveal, window != nil, bounds.width > 0.5, bounds.height > 0.5 else {
      return
    }
    didTriggerReveal = true
    DispatchQueue.main.async { [weak self] in
      self?.onReadyForReveal?()
    }
  }
}

private final class ShareLiquidGlassPlatformView: NSObject, FlutterPlatformView {
  private let containerView: ShareGlassHostView
  private var effectView: UIVisualEffectView?
  private var channel: FlutterMethodChannel?
  private var lastSignature: String?

  init(
    frame: CGRect,
    viewId: Int64,
    args: Any?,
    messenger: FlutterBinaryMessenger
  ) {
    let root = ShareGlassHostView(frame: frame)
    root.backgroundColor = .clear
    root.isOpaque = false
    root.isUserInteractionEnabled = false
    self.containerView = root
    super.init()

    if #available(iOS 26.0, *) {
      let glassView = UIVisualEffectView(effect: nil)
      glassView.translatesAutoresizingMaskIntoConstraints = false
      glassView.backgroundColor = .clear
      glassView.isUserInteractionEnabled = false
      glassView.alpha = 0.0
      root.addSubview(glassView)
      NSLayoutConstraint.activate([
        glassView.topAnchor.constraint(equalTo: root.topAnchor),
        glassView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
        glassView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        glassView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      ])
      self.effectView = glassView
      self.applyParams(args as? [String: Any])

      root.onReadyForReveal = { [weak glassView] in
        guard let glassView = glassView, glassView.alpha < 1.0 else { return }
        UIView.animate(
          withDuration: 0.06,
          delay: 0.0,
          options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
        ) {
          glassView.alpha = 1.0
        }
      }
    }

    let ch = FlutterMethodChannel(
      name: "com.hengye.share/liquid_glass_\(viewId)",
      binaryMessenger: messenger
    )
    ch.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "update":
        self?.applyParams(call.arguments as? [String: Any])
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.channel = ch
  }

  deinit {
    channel?.setMethodCallHandler(nil)
  }

  func view() -> UIView {
    containerView
  }

  private func applyParams(_ params: [String: Any]?) {
    guard #available(iOS 26.0, *), let glassView = effectView else { return }
    let styleName = (params?["style"] as? String) ?? "regular"
    let isInteractive = (params?["isInteractive"] as? Bool) ?? false
    let isDark = (params?["isDark"] as? Bool) ?? false
    let capsule = (params?["capsule"] as? Bool) ?? false
    let cornerRadius = (params?["cornerRadius"] as? NSNumber)?.doubleValue ?? 20.0
    let tintArgb = (params?["tintColor"] as? NSNumber)?.int64Value ?? 0

    let signature = "\(styleName)|\(isInteractive)|\(isDark)|\(capsule)|\(cornerRadius)|\(tintArgb)"
    if signature == lastSignature {
      return
    }
    lastSignature = signature

    let effect = UIGlassEffect(style: styleName == "clear" ? .clear : .regular)
    effect.isInteractive = isInteractive
    if tintArgb != 0 {
      effect.tintColor = Self.colorFromArgb(tintArgb)
    } else {
      effect.tintColor = nil
    }
    glassView.effect = effect
    glassView.overrideUserInterfaceStyle = isDark ? .dark : .light
    if capsule {
      glassView.cornerConfiguration = .capsule()
    } else {
      glassView.cornerConfiguration = .corners(radius: .fixed(cornerRadius))
    }
  }

  private static func colorFromArgb(_ argb: Int64) -> UIColor {
    let a = CGFloat((argb >> 24) & 0xFF) / 255.0
    let r = CGFloat((argb >> 16) & 0xFF) / 255.0
    let g = CGFloat((argb >> 8) & 0xFF) / 255.0
    let b = CGFloat(argb & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: a)
  }
}
