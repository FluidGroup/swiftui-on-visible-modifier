import SwiftUI


extension View {
  
  /**
   Triggers given cloosure when the view becomes visbile on the screen.
   
   Triggers only once when the view becomes visible during its lifecycle.

   - Parameter minimumDuration: How long the view must stay visible before the closure runs.
     Leaving the screen, the window, or being hidden or covered by an opaque view resets the duration.
     Zero triggers on the first draw.
   */
  public func onVisible(
    minimumDuration: Duration = .zero,
    _ handler: @escaping () -> Void
  ) -> some View {
    modifier(OnVisibleWrapperModifier(minimumDuration: minimumDuration, onVisible: handler))
  }
  
}

public struct OnVisibleTrigger: Equatable {
  private var count: UInt64 = 0
  
  mutating func send() {
    count &+= 1
  }
}

private struct OnVisibleWrapperModifier: ViewModifier {
  
  private let minimumDuration: Duration
  private let onVisible: () -> Void
  
  @State private var trigger = OnVisibleTrigger()
  
  init(minimumDuration: Duration, onVisible: @escaping () -> Void) {
    self.minimumDuration = minimumDuration
    self.onVisible = onVisible
  }
  
  func body(content: Content) -> some View {
    content
      .modifier(OnVisibleModifier(trigger: $trigger, minimumDuration: minimumDuration))
      .onChange(of: trigger) { _ in
        onVisible()
      }
  }
}

public struct OnVisibleModifier: ViewModifier {
  
  @Binding var trigger: OnVisibleTrigger
  private let minimumDuration: Duration
  
  public init(trigger: Binding<OnVisibleTrigger>, minimumDuration: Duration = .zero) {
    self._trigger = trigger
    self.minimumDuration = minimumDuration
  }
  
  public func body(content: Content) -> some View {
    content
      .overlay(
        TiledLayerViewRepresentation(minimumDuration: minimumDuration, onVisible: {
          trigger.send()
        })
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
      )
  }
}

private struct TiledLayerViewRepresentation: UIViewRepresentable {
  
  let minimumDuration: Duration
  let onVisible: @MainActor () -> Void
  
  func makeUIView(context: Context) -> TiledLayerView {
    let view = TiledLayerView()
    view.update(minimumDuration: minimumDuration, onVisible: onVisible)
    return view
  }
  
  func updateUIView(_ uiView: TiledLayerView, context: Context) {
    uiView.update(minimumDuration: minimumDuration, onVisible: onVisible)
  }
}


/**
 Detects visibility from the draws of a tiled layer.

 Core Animation draws a tiled layer only while it is visible: inside the window, inside the bounds of clipping ancestors,
 not hidden, and not covered by an opaque layer. A redraw requested while the layer is not visible waits until it becomes
 visible.

 With a minimum duration, the first draw starts the measurement, and then the view requests a redraw at every probe
 interval. A probe that is not drawn by the next interval means the view is no longer visible. Its pending redraw arrives
 when the view becomes visible again and starts the measurement over. While waiting, the view requests the redraw again
 at every rearm interval, because a lost request would otherwise stop the measurement for the rest of the view's life.
 */
private final class TiledLayerView: UIView {

  private enum Phase {
    case waitingForDraw
    case measuring(since: ContinuousClock.Instant, isProbeDrawn: Bool)
    case finished
  }

  private static let probeInterval: Duration = .milliseconds(200)
  private static let rearmInterval: Duration = .seconds(1)
  
  override class var layerClass: AnyClass {
    TiledLayer.self
  }

  private var minimumDuration: Duration = .zero
  private var onVisible: @MainActor () -> Void = {}
  private var phase: Phase = .waitingForDraw
  private var probeTask: Task<Void, Never>?
  
  init() {
    super.init(frame: .zero)
    
    isOpaque = false
    backgroundColor = .clear
    
    (layer as! TiledLayer).drawsAsynchronously = true
    (layer as! TiledLayer).onDraw = { [weak self] in
      self?.didDraw()
    }
  }
  
  required init?(
    coder: NSCoder
  ) {
    fatalError("init(coder:) has not been implemented")
  }
  
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    
    let view = super.hitTest(point, with: event)
    
    if view == self {
      
      return nil
    }
    return view
  }
  
  func update(minimumDuration: Duration, onVisible: @escaping @MainActor () -> Void) {
    self.minimumDuration = minimumDuration
    self.onVisible = onVisible
  }

  private func didDraw() {
    guard minimumDuration > .zero else {
      onVisible()
      return
    }
    switch phase {
    case .waitingForDraw:
      phase = .measuring(since: .now, isProbeDrawn: true)
      startProbing()
    case .measuring(let since, _):
      phase = .measuring(since: since, isProbeDrawn: true)
    case .finished:
      break
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard minimumDuration > .zero else {
      return
    }
    switch phase {
    case .waitingForDraw, .measuring:
      if window == nil {
        probeTask?.cancel()
        probeTask = nil
        phase = .waitingForDraw
      } else {
        layer.setNeedsDisplay()
      }
    case .finished:
      break
    }
  }

  private func startProbing() {
    probeTask?.cancel()
    probeTask = Task { [weak self] in
      var delay = min(Self.probeInterval, self?.minimumDuration ?? .zero)
      while true {
        do {
          try await Task.sleep(for: delay)
        } catch {
          return
        }
        guard let self, let next = probe() else {
          return
        }
        delay = next
      }
    }
  }

  /// Returns the delay until the next probe, or nil to stop probing.
  private func probe() -> Duration? {
    switch phase {
    case .waitingForDraw:
      layer.setNeedsDisplay()
      return Self.rearmInterval
    case .measuring(let since, let isProbeDrawn):
      guard isProbeDrawn else {
        phase = .waitingForDraw
        layer.setNeedsDisplay()
        return Self.rearmInterval
      }
      if since.duration(to: .now) >= minimumDuration {
        phase = .finished
        onVisible()
        return nil
      }
      phase = .measuring(since: since, isProbeDrawn: false)
      layer.setNeedsDisplay()
      return min(Self.probeInterval, minimumDuration)
    case .finished:
      return nil
    }
  }
}

private final class TiledLayer: CATiledLayer {
  
  var onDraw: @MainActor () -> Void = {}
  
  override class func fadeDuration() -> CFTimeInterval {
    0
  }
  
  override func draw(in ctx: CGContext) {
    if Thread.isMainThread {
      MainActor.assumeIsolated { [onDraw] in
        onDraw()
      }
    } else {
      DispatchQueue.main.async(execute: onDraw)
    }
  }
}

#Preview("ScrollView") {
    
  struct _Book: View {
    
    @State var trigger = OnVisibleTrigger()
    
    var body: some View {    
      ScrollView {
        VStack {
          Text("Scroll down")
          Spacer(minLength: 1000)
          Text("Hello, World!")
            .onVisible {
              print("Visble")
            }
        }
       
      }
    }
  }
  
  return _Book()
}

#Preview("List") {
    
  struct _Book: View {
    
    @State var trigger = OnVisibleTrigger()
    
    var body: some View {    
      List {
        Text("Scroll down")
        ForEach(0..<100) { i in
          Text("Item \(i)")
            .onVisible {
              print("Item \(i) is visible")
            }
        }
        Text("Hello, World!")
          .onVisible {
            print("Visble")
          }
      }
    }
  }
  
  return _Book()
}


