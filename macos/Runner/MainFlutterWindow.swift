import Cocoa
import FlutterMacOS
import ImageIO
import QuickLookUI
import UserNotifications

class MainFlutterWindow: NSWindow {
  /// Held while a backup runs; see lib/src/keep_awake.dart.
  private var backupActivity: NSObjectProtocol?
  private var quickLookController: NativeQuickLookWindowController?
  private var notificationHelper: MacNotificationHelper?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // Proposal A (3-pane Finder & Inspector) needs room for the sidebar, file
    // tree, and backup/queue inspector to breathe comfortably on first launch.
    // Versioned autosave key ensures an older narrower 2-pane frame isn't
    // restored over the wider 3-pane default.
    let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let defaultH = min(680, max(580, screenFrame.height * 0.72))
    self.setContentSize(NSSize(width: 1080, height: defaultH))
    self.contentMinSize = NSSize(width: 840, height: 520)
    self.center()
    self.setFrameAutosaveName("AndroidFilesMainWindowV7")

    // Unified transparent titlebar so Flutter renders behind the traffic
    // lights (Finder / Disk Utility style). An empty unified toolbar centers
    // the traffic lights cleanly inside the 48pt top chrome.
    self.styleMask.insert(.fullSizeContentView)
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    let toolbar = NSToolbar(identifier: "AndroidFilesUnifiedToolbar")
    toolbar.showsBaselineSeparator = false
    self.toolbar = toolbar
    if #available(macOS 11.0, *) {
      self.toolbarStyle = .unified
    }

    RegisterGeneratedPlugins(registry: flutterViewController)

    let power = FlutterMethodChannel(
      name: "androidfiles/power",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    power.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return result(nil) }
      switch call.method {
      case "keepAwake":
        self.setKeepAwake((call.arguments as? Bool) ?? false)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let windowChannel = FlutterMethodChannel(
      name: "androidfiles/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    windowChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return result(nil) }
      switch call.method {
      case "startDrag":
        if let event = NSApp.currentEvent {
          self.performDrag(with: event)
        }
        result(nil)
      case "titlebarDoubleClick":
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
        if action == "Minimize" {
          self.miniaturize(nil)
        } else if action != "None" {
          self.zoom(nil)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let qlChannel = FlutterMethodChannel(
      name: "androidfiles/quicklook",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    let ql = NativeQuickLookWindowController(channel: qlChannel)
    self.quickLookController = ql
    qlChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "show":
        if let args = call.arguments as? [String: Any] {
          ql.showOrUpdate(args: args)
        }
        result(true)
      case "close":
        ql.closeWindow()
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let notifChannel = FlutterMethodChannel(
      name: "androidfiles/notifications",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    let notifHelper = MacNotificationHelper()
    self.notificationHelper = notifHelper
    notifChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "show":
        if let args = call.arguments as? [String: Any] {
          let title = (args["title"] as? String) ?? "AndroidFiles"
          let body = (args["body"] as? String) ?? ""
          notifHelper.show(title: title, body: body)
          result(true)
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }

  /// .userInitiated holds off idle system sleep and App Nap (which would
  /// throttle the transfer once the window is in the background); the display
  /// is still free to sleep.
  private func setKeepAwake(_ on: Bool) {
    if on, backupActivity == nil {
      backupActivity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .idleSystemSleepDisabled],
        reason: "Backing up an Android phone")
    } else if !on, let activity = backupActivity {
      ProcessInfo.processInfo.endActivity(activity)
      backupActivity = nil
    }
  }
}

/// Separate, freely resizable (and fullscreen-capable) native macOS Quick Look
/// window powered by Apple's `QLPreviewView`. Can grow larger than the main
/// window, move to a second display, play videos with native AVKit controls,
/// scroll multi-page PDFs, and render HEIC/RAW/HTML/Markdown/Office docs.
private final class NativeQuickLookWindowController: NSObject, NSWindowDelegate {
  private let channel: FlutterMethodChannel
  private var window: NSWindow?
  private var keyMonitor: Any?

  // Header controls
  private let prevButton = NSButton()
  private let countLabel = NSTextField(labelWithString: "")
  private let nextButton = NSButton()
  private let metaLabel = NSTextField(labelWithString: "")
  private let saveButton = NSButton()
  private let openButton = NSButton()

  // Main stage
  private let previewHost = NSView()
  private let imageView = NSImageView()
  private var imageLoadGen: Int = 0
  private var previewView: QLPreviewView?
  private let overlayContainer = NSView()

  private static let fastImageExts: Set<String> = [
    "jpg", "jpeg", "png", "webp", "heic", "heif", "bmp", "tif", "tiff",
  ]
  private let spinner = NSProgressIndicator()
  private let statusLabel = NSTextField(wrappingLabelWithString: "")
  private let promptButton = NSButton()

  // Optional Pixel Recorder embedded transcript side pane
  private let transcriptPane = NSView()
  private let transcriptDivider = NSBox()
  private let transcriptHeaderLabel = NSTextField(labelWithString: "Transcript")
  private let copyTranscriptButton = NSButton()
  private let transcriptScroll = NSScrollView()
  private let transcriptTextView = NSTextView()
  private var transcriptWidthConstraint: NSLayoutConstraint?
  private var currentTranscript: String?

  // Footer controls
  private let checkButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private let hintLabel = NSTextField(labelWithString: "")

  private var currentFilePath: String?
  private var currentIsMedia: Bool = false
  private var currentIsScrollableDoc: Bool = false

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  deinit {
    teardownPreviewView()
    removeKeyMonitor()
  }

  private func ensurePreviewView() -> QLPreviewView? {
    if let existing = previewView { return existing }
    let frame = previewHost.bounds.width > 1 && previewHost.bounds.height > 1
        ? previewHost.bounds
        : NSRect(x: 0, y: 0, width: 640, height: 480)
    guard let ql = QLPreviewView(frame: frame, style: .normal) else {
      return nil
    }
    // Critical: by default QLPreviewView closes itself permanently when its
    // window closes, and any subsequent setPreviewItem: triggers _QLCrash
    // (SIGABRT). Manage its lifecycle explicitly instead.
    ql.shouldCloseWithWindow = false
    ql.autostarts = true
    ql.translatesAutoresizingMaskIntoConstraints = false
    previewHost.addSubview(ql)
    NSLayoutConstraint.activate([
      ql.leadingAnchor.constraint(equalTo: previewHost.leadingAnchor),
      ql.trailingAnchor.constraint(equalTo: previewHost.trailingAnchor),
      ql.topAnchor.constraint(equalTo: previewHost.topAnchor),
      ql.bottomAnchor.constraint(equalTo: previewHost.bottomAnchor),
    ])
    previewHost.layoutSubtreeIfNeeded()
    self.previewView = ql
    return ql
  }

  private func teardownPreviewView() {
    guard let ql = previewView else { return }
    self.previewView = nil
    if ql.previewItem != nil {
      ql.previewItem = nil
    }
    ql.close()
    ql.removeFromSuperview()
  }

  private func ensureWindow() -> NSWindow {
    if let existing = window { return existing }

    let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let initW = min(1160, max(900, visible.width * 0.76))
    let initH = min(800, max(640, visible.height * 0.80))

    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: initW, height: initH),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false)
    win.minSize = NSSize(width: 600, height: 460)
    win.collectionBehavior = [.fullScreenPrimary, .managed]
    win.isReleasedWhenClosed = false
    win.delegate = self

    // Critical: keep translatesAutoresizingMaskIntoConstraints = true on
    // NSWindow.contentView so Auto Layout never collapses the window height
    // to intrinsic content size (e.g. 143px when imageView is empty).
    let root = NSView(frame: NSRect(x: 0, y: 0, width: initW, height: initH))
    root.autoresizingMask = [.width, .height]
    win.contentView = root

    win.center()
    win.setFrameAutosaveName("AndroidFilesQuickLookWindowV4")
    if win.frame.width < 600 || win.frame.height < 460 {
      win.setFrame(NSRect(x: 0, y: 0, width: initW, height: initH), display: false)
      win.center()
    }

    // --- Header bar ---
    let header = NSVisualEffectView()
    header.material = .titlebar
    header.blendingMode = .withinWindow
    header.state = .followsWindowActiveState
    header.translatesAutoresizingMaskIntoConstraints = false

    let headerBorder = NSBox()
    headerBorder.boxType = .separator
    headerBorder.translatesAutoresizingMaskIntoConstraints = false

    prevButton.bezelStyle = .texturedRounded
    prevButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous")
    prevButton.toolTip = "Previous file (←)"
    prevButton.target = self
    prevButton.action = #selector(onPrev)
    prevButton.translatesAutoresizingMaskIntoConstraints = false

    nextButton.bezelStyle = .texturedRounded
    nextButton.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next")
    nextButton.toolTip = "Next file (→)"
    nextButton.target = self
    nextButton.action = #selector(onNext)
    nextButton.translatesAutoresizingMaskIntoConstraints = false

    countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    countLabel.textColor = .secondaryLabelColor
    countLabel.translatesAutoresizingMaskIntoConstraints = false

    metaLabel.font = NSFont.systemFont(ofSize: 12)
    metaLabel.textColor = .secondaryLabelColor
    metaLabel.lineBreakMode = .byTruncatingTail
    metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    metaLabel.translatesAutoresizingMaskIntoConstraints = false

    saveButton.title = "Save Copy…"
    saveButton.bezelStyle = .rounded
    saveButton.controlSize = .small
    saveButton.target = self
    saveButton.action = #selector(onSaveCopy)
    saveButton.translatesAutoresizingMaskIntoConstraints = false

    openButton.title = "Open"
    openButton.bezelStyle = .rounded
    openButton.controlSize = .small
    openButton.target = self
    openButton.action = #selector(onOpenExternal)
    openButton.translatesAutoresizingMaskIntoConstraints = false

    header.addSubview(prevButton)
    header.addSubview(countLabel)
    header.addSubview(nextButton)
    header.addSubview(metaLabel)
    header.addSubview(saveButton)
    header.addSubview(openButton)

    // --- Main QLPreviewView stage + fast in-process NSImageView + optional Transcript pane ---
    let stage = NSView()
    stage.translatesAutoresizingMaskIntoConstraints = false

    previewHost.translatesAutoresizingMaskIntoConstraints = false
    imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.imageAlignment = .alignCenter
    imageView.animates = false
    imageView.isHidden = true
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
    imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
    imageView.translatesAutoresizingMaskIntoConstraints = false
    previewHost.addSubview(imageView)
    NSLayoutConstraint.activate([
      imageView.leadingAnchor.constraint(equalTo: previewHost.leadingAnchor, constant: 12),
      imageView.trailingAnchor.constraint(equalTo: previewHost.trailingAnchor, constant: -12),
      imageView.topAnchor.constraint(equalTo: previewHost.topAnchor, constant: 12),
      imageView.bottomAnchor.constraint(equalTo: previewHost.bottomAnchor, constant: -12),
    ])

    transcriptDivider.boxType = .separator
    transcriptDivider.translatesAutoresizingMaskIntoConstraints = false
    transcriptDivider.isHidden = true

    transcriptPane.translatesAutoresizingMaskIntoConstraints = false
    transcriptPane.isHidden = true

    transcriptHeaderLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    transcriptHeaderLabel.textColor = .labelColor
    transcriptHeaderLabel.translatesAutoresizingMaskIntoConstraints = false

    copyTranscriptButton.title = "Copy"
    copyTranscriptButton.bezelStyle = .rounded
    copyTranscriptButton.controlSize = .small
    copyTranscriptButton.target = self
    copyTranscriptButton.action = #selector(onCopyTranscript)
    copyTranscriptButton.translatesAutoresizingMaskIntoConstraints = false

    let trHeaderSep = NSBox()
    trHeaderSep.boxType = .separator
    trHeaderSep.translatesAutoresizingMaskIntoConstraints = false

    transcriptTextView.isEditable = false
    transcriptTextView.isSelectable = true
    transcriptTextView.drawsBackground = true
    transcriptTextView.backgroundColor = .textBackgroundColor
    transcriptTextView.textContainerInset = NSSize(width: 14, height: 14)
    transcriptTextView.font = NSFont.systemFont(ofSize: 13)
    transcriptTextView.textColor = .labelColor
    transcriptTextView.isVerticallyResizable = true
    transcriptTextView.isHorizontallyResizable = false
    transcriptTextView.autoresizingMask = [.width]
    transcriptTextView.textContainer?.widthTracksTextView = true

    transcriptScroll.hasVerticalScroller = true
    transcriptScroll.borderType = .noBorder
    transcriptScroll.documentView = transcriptTextView
    transcriptScroll.translatesAutoresizingMaskIntoConstraints = false

    transcriptPane.addSubview(transcriptHeaderLabel)
    transcriptPane.addSubview(copyTranscriptButton)
    transcriptPane.addSubview(trHeaderSep)
    transcriptPane.addSubview(transcriptScroll)

    NSLayoutConstraint.activate([
      transcriptHeaderLabel.leadingAnchor.constraint(equalTo: transcriptPane.leadingAnchor, constant: 14),
      transcriptHeaderLabel.topAnchor.constraint(equalTo: transcriptPane.topAnchor, constant: 10),
      copyTranscriptButton.trailingAnchor.constraint(equalTo: transcriptPane.trailingAnchor, constant: -12),
      copyTranscriptButton.centerYAnchor.constraint(equalTo: transcriptHeaderLabel.centerYAnchor),
      trHeaderSep.leadingAnchor.constraint(equalTo: transcriptPane.leadingAnchor),
      trHeaderSep.trailingAnchor.constraint(equalTo: transcriptPane.trailingAnchor),
      trHeaderSep.topAnchor.constraint(equalTo: transcriptHeaderLabel.bottomAnchor, constant: 9),
      transcriptScroll.leadingAnchor.constraint(equalTo: transcriptPane.leadingAnchor),
      transcriptScroll.trailingAnchor.constraint(equalTo: transcriptPane.trailingAnchor),
      transcriptScroll.topAnchor.constraint(equalTo: trHeaderSep.bottomAnchor),
      transcriptScroll.bottomAnchor.constraint(equalTo: transcriptPane.bottomAnchor),
    ])

    stage.addSubview(previewHost)
    stage.addSubview(transcriptDivider)
    stage.addSubview(transcriptPane)

    let trWidth = transcriptPane.widthAnchor.constraint(equalToConstant: 0)
    self.transcriptWidthConstraint = trWidth

    NSLayoutConstraint.activate([
      previewHost.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
      previewHost.topAnchor.constraint(equalTo: stage.topAnchor),
      previewHost.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
      previewHost.trailingAnchor.constraint(equalTo: transcriptDivider.leadingAnchor),
      previewHost.widthAnchor.constraint(greaterThanOrEqualToConstant: 280),

      transcriptDivider.topAnchor.constraint(equalTo: stage.topAnchor),
      transcriptDivider.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
      transcriptDivider.trailingAnchor.constraint(equalTo: transcriptPane.leadingAnchor),

      transcriptPane.topAnchor.constraint(equalTo: stage.topAnchor),
      transcriptPane.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
      transcriptPane.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
      trWidth,
    ])

    // Overlay for loading spinner / large-file download confirmation / errors
    overlayContainer.wantsLayer = true
    overlayContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    overlayContainer.translatesAutoresizingMaskIntoConstraints = false

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false

    spinner.style = .spinning
    spinner.controlSize = .regular
    spinner.isDisplayedWhenStopped = false

    statusLabel.font = NSFont.systemFont(ofSize: 13)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.alignment = .center
    statusLabel.maximumNumberOfLines = 4
    statusLabel.preferredMaxLayoutWidth = 420

    promptButton.bezelStyle = .rounded
    promptButton.controlSize = .regular
    promptButton.keyEquivalent = "\r"
    promptButton.target = self
    promptButton.action = #selector(onForceDownload)

    stack.addArrangedSubview(spinner)
    stack.addArrangedSubview(statusLabel)
    stack.addArrangedSubview(promptButton)
    overlayContainer.addSubview(stack)
    stage.addSubview(overlayContainer)

    NSLayoutConstraint.activate([
      overlayContainer.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
      overlayContainer.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
      overlayContainer.topAnchor.constraint(equalTo: stage.topAnchor),
      overlayContainer.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
      stack.centerXAnchor.constraint(equalTo: overlayContainer.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: overlayContainer.centerYAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
    ])

    // --- Footer bar ---
    let footerBorder = NSBox()
    footerBorder.boxType = .separator
    footerBorder.translatesAutoresizingMaskIntoConstraints = false

    let footer = NSVisualEffectView()
    footer.material = .titlebar
    footer.blendingMode = .withinWindow
    footer.state = .followsWindowActiveState
    footer.translatesAutoresizingMaskIntoConstraints = false

    checkButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
    checkButton.target = self
    checkButton.action = #selector(onToggleCheck)
    checkButton.translatesAutoresizingMaskIntoConstraints = false

    hintLabel.font = NSFont.systemFont(ofSize: 11)
    hintLabel.textColor = .tertiaryLabelColor
    hintLabel.translatesAutoresizingMaskIntoConstraints = false

    footer.addSubview(checkButton)
    footer.addSubview(hintLabel)

    root.addSubview(header)
    root.addSubview(headerBorder)
    root.addSubview(stage)
    root.addSubview(footerBorder)
    root.addSubview(footer)

    NSLayoutConstraint.activate([
      header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      header.topAnchor.constraint(equalTo: root.topAnchor),
      header.heightAnchor.constraint(equalToConstant: 40),

      prevButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
      prevButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      prevButton.widthAnchor.constraint(equalToConstant: 26),

      countLabel.leadingAnchor.constraint(equalTo: prevButton.trailingAnchor, constant: 6),
      countLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),

      nextButton.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 6),
      nextButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      nextButton.widthAnchor.constraint(equalToConstant: 26),

      metaLabel.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 14),
      metaLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: saveButton.leadingAnchor, constant: -12),

      openButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
      openButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

      saveButton.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -8),
      saveButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

      headerBorder.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      headerBorder.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      headerBorder.topAnchor.constraint(equalTo: header.bottomAnchor),

      stage.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      stage.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      stage.topAnchor.constraint(equalTo: headerBorder.bottomAnchor),
      stage.bottomAnchor.constraint(equalTo: footerBorder.topAnchor),

      footerBorder.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      footerBorder.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      footerBorder.bottomAnchor.constraint(equalTo: footer.topAnchor),

      footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      footer.heightAnchor.constraint(equalToConstant: 34),

      checkButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
      checkButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

      hintLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
      hintLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
    ])

    self.window = win
    installKeyMonitor()
    return win
  }

  func showOrUpdate(args: [String: Any]) {
    let win = ensureWindow()
    let title = (args["title"] as? String) ?? "Quick Look"
    let subtitle = (args["subtitle"] as? String) ?? ""
    let index = (args["index"] as? Int) ?? 0
    let total = (args["total"] as? Int) ?? 1
    let filePath = args["filePath"] as? String
    let loading = (args["loading"] as? Bool) ?? false
    let message = args["message"] as? String
    let actionLabel = args["actionLabel"] as? String
    let canCheck = (args["canCheck"] as? Bool) ?? false
    let checked = (args["checked"] as? Bool) ?? false
    let checkLabel = (args["checkLabel"] as? String) ?? "Selected"
    let isMedia = (args["isMedia"] as? Bool) ?? false
    let transcript = args["transcript"] as? String
    let transcriptTitle = (args["transcriptTitle"] as? String) ?? "Transcript"

    currentFilePath = filePath
    currentIsMedia = isMedia
    currentTranscript = transcript
    if let path = filePath {
      let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
      currentIsScrollableDoc = ["pdf", "txt", "md", "markdown", "html", "htm", "json", "xml", "csv", "log", "doc", "docx", "rtf", "pages"].contains(ext)
    } else {
      currentIsScrollableDoc = false
    }
    win.title = title

    if let tr = transcript, !tr.isEmpty, !loading {
      transcriptHeaderLabel.stringValue = transcriptTitle
      transcriptTextView.string = tr
      transcriptPane.isHidden = false
      transcriptDivider.isHidden = false
      let paneW = min(380, max(240, floor(win.contentLayoutRect.width * 0.42)))
      transcriptWidthConstraint?.constant = paneW
    } else {
      transcriptPane.isHidden = true
      transcriptDivider.isHidden = true
      transcriptWidthConstraint?.constant = 0
    }

    let hasMultiple = total > 1
    prevButton.isHidden = !hasMultiple
    nextButton.isHidden = !hasMultiple
    countLabel.isHidden = !hasMultiple
    prevButton.isEnabled = index > 0
    nextButton.isEnabled = index + 1 < total
    countLabel.stringValue = "\(index + 1) / \(total)"
    metaLabel.stringValue = subtitle

    checkButton.isHidden = !canCheck
    checkButton.title = checkLabel
    checkButton.state = checked ? .on : .off

    if hasMultiple {
      hintLabel.stringValue = isMedia
          ? "↑↓ ←→ navigate  ·  Esc close"
          : "↑↓ ←→ navigate  ·  Space / Esc close"
    } else {
      hintLabel.stringValue = isMedia ? "Esc close" : "Space / Esc close"
    }

    // Bring window on screen and lay out before touching QLPreviewView so
    // it always has a live window and non-zero bounds.
    if !win.isVisible {
      win.makeKeyAndOrderFront(nil)
    } else {
      win.orderFront(nil)
    }
    win.contentView?.layoutSubtreeIfNeeded()

    if loading {
      imageLoadGen += 1
      imageView.isHidden = true
      imageView.image = nil
      previewView?.isHidden = true
      if previewView?.previewItem != nil {
        previewView?.previewItem = nil
      }
      overlayContainer.isHidden = false
      overlayContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
      spinner.startAnimation(nil)
      statusLabel.stringValue = message ?? "Loading preview…"
      promptButton.isHidden = true
    } else if let path = filePath, FileManager.default.fileExists(atPath: path) {
      let url = URL(fileURLWithPath: path)
      let ext = url.pathExtension.lowercased()
      if Self.fastImageExts.contains(ext) {
        // Fast in-process ImageIO decode (~15ms) bypasses macOS's slow
        // QuickLookUIService XPC + CMPhotoJFIFUtilities stall on Pixel photos.
        if previewView?.previewItem != nil {
          previewView?.previewItem = nil
        }
        previewView?.isHidden = true
        imageLoadGen += 1
        let gen = imageLoadGen
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          let img = Self.decodeFastImage(url: url, maxPixelSize: 2880)
          DispatchQueue.main.async {
            guard let self = self, self.imageLoadGen == gen else { return }
            self.spinner.stopAnimation(nil)
            self.overlayContainer.isHidden = true
            if let img = img {
              self.imageView.image = img
              self.imageView.isHidden = false
            } else {
              // Fallback to QLPreviewView if ImageIO cannot decode this image.
              self.imageView.isHidden = true
              self.imageView.image = nil
              if let ql = self.ensurePreviewView() {
                ql.isHidden = false
                ql.previewItem = url as NSURL
              }
            }
          }
        }
      } else {
        imageLoadGen += 1
        imageView.isHidden = true
        imageView.image = nil
        spinner.stopAnimation(nil)
        overlayContainer.isHidden = true
        if let ql = ensurePreviewView() {
          ql.isHidden = false
          ql.previewItem = url as NSURL
        }
      }
    } else {
      imageLoadGen += 1
      imageView.isHidden = true
      imageView.image = nil
      previewView?.isHidden = true
      if previewView?.previewItem != nil {
        previewView?.previewItem = nil
      }
      spinner.stopAnimation(nil)
      overlayContainer.isHidden = false
      overlayContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
      statusLabel.stringValue = message ?? "Preview unavailable."
      if let label = actionLabel, !label.isEmpty {
        promptButton.title = label
        promptButton.isHidden = false
      } else {
        promptButton.isHidden = true
      }
    }
  }

  private static func decodeFastImage(url: URL, maxPixelSize: Int) -> NSImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return NSImage(contentsOf: url)
    }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
      return NSImage(contentsOf: url)
    }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
  }

  func closeWindow() {
    imageLoadGen += 1
    imageView.isHidden = true
    imageView.image = nil
    teardownPreviewView()
    window?.orderOut(nil)
  }

  func windowWillClose(_ notification: Notification) {
    imageLoadGen += 1
    imageView.isHidden = true
    imageView.image = nil
    teardownPreviewView()
    channel.invokeMethod("onClosed", arguments: nil)
  }

  private func installKeyMonitor() {
    guard keyMonitor == nil else { return }
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self = self, let win = self.window, win.isKeyWindow else {
        return event
      }
      switch event.keyCode {
      case 53: // Escape
        win.close()
        return nil
      case 49: // Space (let videos/audio use Space for play/pause!)
        if !self.currentIsMedia {
          win.close()
          return nil
        }
        return event
      case 123: // Left arrow
        self.onPrev()
        return nil
      case 124: // Right arrow
        self.onNext()
        return nil
      case 126: // Up arrow (navigate previous for photos/media; let PDFs/text scroll)
        if !self.currentIsScrollableDoc {
          self.onPrev()
          return nil
        }
        return event
      case 125: // Down arrow (navigate next for photos/media; let PDFs/text scroll)
        if !self.currentIsScrollableDoc {
          self.onNext()
          return nil
        }
        return event
      default:
        return event
      }
    }
  }

  private func removeKeyMonitor() {
    if let m = keyMonitor {
      NSEvent.removeMonitor(m)
      keyMonitor = nil
    }
  }

  @objc private func onPrev() {
    channel.invokeMethod("onNavigate", arguments: -1)
  }

  @objc private func onNext() {
    channel.invokeMethod("onNavigate", arguments: 1)
  }

  @objc private func onToggleCheck() {
    channel.invokeMethod("onToggleChecked", arguments: nil)
  }

  @objc private func onForceDownload() {
    channel.invokeMethod("onForceDownload", arguments: nil)
  }

  @objc private func onCopyTranscript() {
    if let tr = currentTranscript, !tr.isEmpty {
      let pb = NSPasteboard.general
      pb.clearContents()
      pb.setString(tr, forType: .string)
    }
  }

  @objc private func onSaveCopy() {
    channel.invokeMethod("onSaveCopy", arguments: nil)
  }

  @objc private func onOpenExternal() {
    if let path = currentFilePath {
      NSWorkspace.shared.open(URL(fileURLWithPath: path))
    } else {
      channel.invokeMethod("onOpenExternal", arguments: nil)
    }
  }
}

/// Native macOS notification delivery via `UNUserNotificationCenter` (replaces
/// the deprecated `NSUserNotification` API used by `local_notifier`).
private final class MacNotificationHelper: NSObject, UNUserNotificationCenterDelegate {
  private var delegateInstalled = false

  func show(title: String, body: String) {
    // UNUserNotificationCenter.current() throws an NSInternalInconsistencyException
    // if invoked from an unbundled process without a bundle identifier.
    guard Bundle.main.bundleIdentifier != nil else { return }
    let center = UNUserNotificationCenter.current()
    if !delegateInstalled {
      center.delegate = self
      delegateInstalled = true
    }
    center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      let request = UNNotificationRequest(
        identifier: UUID().uuidString,
        content: content,
        trigger: nil)
      center.add(request, withCompletionHandler: nil)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }
}
