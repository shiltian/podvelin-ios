import SwiftUI
import UIKit

struct NowPlayingPresentation: UIViewControllerRepresentable {
  @Binding var isPresented: Bool
  let model: PodvelinModel

  func makeUIViewController(context: Context) -> Presenter { Presenter() }

  func updateUIViewController(_ presenter: Presenter, context: Context) {
    presenter.onDismiss = { isPresented = false }
    if isPresented {
      presenter.presentPlayer(model)
    } else {
      presenter.closePlayer()
    }
  }

  final class Presenter: UIViewController, UIViewControllerTransitioningDelegate {
    var onDismiss: (() -> Void)?
    private weak var player: UIViewController?
    private var dismissal: UIPercentDrivenInteractiveTransition?
    private var lastPanUpdate: CFTimeInterval = 0

    func presentPlayer(_ model: PodvelinModel) {
      guard player == nil, viewIfLoaded?.window != nil else { return }
      let screen = NowPlayingScreen(
        closePlayer: { [weak self] in self?.closePlayer() },
        dismissalPan: PlayerDismissPan { [weak self] in self?.trackDismissal($0) }
      )
      .environment(model)
      let controller = PlayerHost(rootView: screen)
      controller.modalPresentationStyle = .custom
      controller.modalPresentationCapturesStatusBarAppearance = true
      controller.overrideUserInterfaceStyle = .dark
      controller.transitioningDelegate = self
      controller.view.accessibilityViewIsModal = true
      player = controller
      present(controller, animated: true)
    }

    func closePlayer() {
      guard let player, canDismiss(player) else { return }
      player.dismiss(animated: true)
    }

    private func canDismiss(_ player: UIViewController) -> Bool {
      player.presentingViewController != nil && player.presentedViewController == nil
        && !player.isBeingPresented && !player.isBeingDismissed
    }

    private func trackDismissal(_ pan: UIPanGestureRecognizer) {
      guard let player, let window = player.view.window else { return }
      let height = player.view.bounds.height
      guard height > 0 else { return }
      let distance = max(0, pan.translation(in: window).y)
      let progress = min(distance / height, 1)

      switch pan.state {
      case .began:
        guard canDismiss(player) else { return }
        let transition = UIPercentDrivenInteractiveTransition()
        transition.completionCurve = .easeOut
        dismissal = transition
        lastPanUpdate = CACurrentMediaTime()
        player.dismiss(animated: true)
        transition.update(progress)
      case .changed:
        lastPanUpdate = CACurrentMediaTime()
        dismissal?.update(progress)
      case .ended:
        let isMoving = CACurrentMediaTime() - lastPanUpdate < 0.12
        let velocity = isMoving ? pan.velocity(in: window).y : 0
        let projectedDistance = distance + velocity * 0.16
        if projectedDistance >= height / 3 {
          dismissal?.finish()
        } else {
          dismissal?.cancel()
        }
        dismissal = nil
      case .cancelled, .failed:
        dismissal?.cancel()
        dismissal = nil
      default:
        break
      }
    }

    func presentationController(
      forPresented presented: UIViewController, presenting: UIViewController?,
      source: UIViewController
    ) -> UIPresentationController? {
      PlayerPresentationController(presentedViewController: presented, presenting: presenting) {
        [weak self] in
        self?.player = nil
        self?.onDismiss?()
      }
    }

    func animationController(
      forPresented presented: UIViewController, presenting: UIViewController,
      source: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? {
      PlayerSlide(isPresenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController)
      -> (any UIViewControllerAnimatedTransitioning)?
    {
      PlayerSlide(isPresenting: false)
    }

    func interactionControllerForDismissal(
      using animator: any UIViewControllerAnimatedTransitioning
    )
      -> (any UIViewControllerInteractiveTransitioning)?
    {
      dismissal
    }
  }
}

struct PlayerDismissPan: UIGestureRecognizerRepresentable {
  let action: (UIPanGestureRecognizer) -> Void

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.maximumNumberOfTouches = 1
    pan.delegate = context.coordinator
    return pan
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    action(recognizer)
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
      let velocity = pan.velocity(in: pan.view?.window)
      return velocity.y > abs(velocity.x)
    }
  }
}

private final class PlayerHost<Content: View>: UIHostingController<Content> {
  override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
}

private final class PlayerPresentationController: UIPresentationController {
  private let shade = UIView()
  private let onDismiss: () -> Void

  init(
    presentedViewController: UIViewController, presenting: UIViewController?,
    onDismiss: @escaping () -> Void
  ) {
    self.onDismiss = onDismiss
    super.init(presentedViewController: presentedViewController, presenting: presenting)
    shade.backgroundColor = UIColor.black.withAlphaComponent(0.3)
  }

  override var shouldRemovePresentersView: Bool { false }

  override func adaptivePresentationStyle(for traitCollection: UITraitCollection)
    -> UIModalPresentationStyle
  {
    .none
  }

  override func presentationTransitionWillBegin() {
    guard let containerView else { return }
    shade.frame = containerView.bounds
    shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    containerView.insertSubview(shade, at: 0)
    shade.alpha = 0
    animateShade(to: 1)
  }

  override func presentationTransitionDidEnd(_ completed: Bool) {
    if !completed { endPresentation() }
  }

  override func dismissalTransitionWillBegin() { animateShade(to: 0) }

  override func dismissalTransitionDidEnd(_ completed: Bool) {
    if completed {
      endPresentation()
    } else {
      shade.alpha = 1
    }
  }

  private func endPresentation() {
    shade.removeFromSuperview()
    onDismiss()
  }

  private func animateShade(to alpha: CGFloat) {
    let animated = presentedViewController.transitionCoordinator?.animate(
      alongsideTransition: { _ in self.shade.alpha = alpha })
    if animated != true {
      shade.alpha = alpha
    }
  }
}

private final class PlayerSlide: NSObject, UIViewControllerAnimatedTransitioning {
  let isPresenting: Bool

  init(isPresenting: Bool) { self.isPresenting = isPresenting }

  func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?)
    -> TimeInterval
  {
    UIAccessibility.isReduceMotionEnabled ? 0.22 : 0.38
  }

  func animateTransition(using context: any UIViewControllerContextTransitioning) {
    let key: UITransitionContextViewKey = isPresenting ? .to : .from
    guard let view = context.view(forKey: key) else {
      context.completeTransition(false)
      return
    }
    let container = context.containerView
    let offscreen = CGAffineTransform(translationX: 0, y: container.bounds.height)
    let fades = UIAccessibility.isReduceMotionEnabled && !context.isInteractive
    let options: UIView.AnimationOptions =
      context.isInteractive
      ? [.curveLinear, .allowUserInteraction] : .curveEaseOut
    view.layer.masksToBounds = true
    view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    view.layer.cornerCurve = .continuous
    view.layer.cornerRadius = fades ? 0 : 42

    if isPresenting {
      if let controller = context.viewController(forKey: .to) {
        view.frame = context.finalFrame(for: controller)
      }
      view.transform = fades ? .identity : offscreen
      view.alpha = fades ? 0 : 1
      container.addSubview(view)
    }

    UIView.animate(
      withDuration: transitionDuration(using: context), delay: 0, options: options
    ) {
      view.transform = self.isPresenting || fades ? .identity : offscreen
      view.alpha = !self.isPresenting && fades ? 0 : 1
    } completion: { _ in
      MainActor.assumeIsolated {
        context.completeTransition(!context.transitionWasCancelled)
        view.transform = .identity
        view.alpha = 1
        view.layer.cornerRadius = 0
      }
    }
  }
}
