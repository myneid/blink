import UIKit
import UserNotifications
import UserNotificationsUI

final class NotificationContent: UIViewController, UNNotificationContentExtension {
  private let prompt = UILabel()

  override func viewDidLoad() {
    super.viewDidLoad()
    prompt.font = .preferredFont(forTextStyle: .headline)
    prompt.adjustsFontForContentSizeCategory = true
    prompt.numberOfLines = 0
    view.addSubview(prompt)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let width = max(1, view.bounds.width - 32)
    let height = ceil(prompt.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    prompt.frame = CGRect(x: 16, y: 12, width: width, height: height)
    let size = CGSize(width: view.bounds.width, height: height + 24)
    if preferredContentSize != size { preferredContentSize = size }
  }

  func didReceive(_ notification: UNNotification) {
    let content = notification.request.content
    let info = content.userInfo
    // Reset on reuse, including expired questions and unavailable shared storage.
    extensionContext?.notificationActions = [
      UNNotificationAction(identifier: "BELL_ANSWER", title: "Answer in Blink",
                           options: [.authenticationRequired, .foreground])
    ]
    prompt.text = "Open Blink to review this question."
    view.setNeedsLayout()
    guard let id = BellWireEnvelope.bellID(info),
          let ask = (info["bell"] as? [String: Any])?["ask"] as? [String: Any],
          let expiry = ask["expires_at"] as? Double, expiry > Date().timeIntervalSince1970,
          let binding = try? BellBindingStore().binding(for: id),
          let choices = BellMockPush.decode(info, contentSecret: binding.contentSecret)?.form?.quickChoices,
          choices.category == content.categoryIdentifier else { return }
    prompt.text = choices.question.question
    extensionContext?.notificationActions = choices.buttons.map {
      UNNotificationAction(identifier: $0.id, title: $0.label, options: [.authenticationRequired])
    }
  }

  func didReceive(_ response: UNNotificationResponse,
                  completionHandler completion: @escaping (UNNotificationContentExtensionResponseOption) -> Void) {
    completion(.dismissAndForwardAction)
  }
}
