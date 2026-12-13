import UIKit
import UserNotifications
import UserNotificationsUI

final class NotificationContent: UIViewController, UNNotificationContentExtension {
  @IBOutlet private weak var prompt: UILabel!

  override func viewDidLoad() {
    super.viewDidLoad()
    prompt.font = .preferredFont(forTextStyle: .headline)
    prompt.adjustsFontForContentSizeCategory = true
    prompt.numberOfLines = 0
    prompt.textColor = .label
  }

  private func display(_ text: String) {
    prompt.text = text
    let width = view.bounds.width
    guard width > 40 else { return }
    let height = prompt.sizeThatFits(CGSize(width: width - 40, height: .greatestFiniteMagnitude)).height
    preferredContentSize = CGSize(width: width, height: max(56, ceil(height) + 16))
  }

  func didReceive(_ notification: UNNotification) {
    loadViewIfNeeded()
    let content = notification.request.content
    let info = content.userInfo
    // Reset on reuse, including expired questions and unavailable shared storage.
    var actions = [
      UNNotificationAction(identifier: "BELL_ANSWER", title: "Answer in Blink",
                           options: [.authenticationRequired, .foreground])
    ]
    defer { extensionContext?.notificationActions = actions }
    guard let id = BellWireEnvelope.bellID(info),
          let ask = (info["bell"] as? [String: Any])?["ask"] as? [String: Any],
          let expiry = ask["expires_at"] as? Double else {
      return display("Question details unavailable. Open Blink.")
    }
    guard expiry > Date().timeIntervalSince1970 else { return display("This question expired.") }
    guard let binding = try? BellBindingStore().binding(for: id) else {
      return display("Bell unavailable. Open Blink.")
    }
    guard let choices = BellMockPush.decode(info, contentSecret: binding.contentSecret)?.form?.quickChoices,
          choices.category == content.categoryIdentifier else {
      return display("Choices unavailable. Open Blink to answer.")
    }
    display(choices.question.question)
    actions = choices.buttons.map {
      UNNotificationAction(identifier: $0.id, title: $0.label, options: [.authenticationRequired])
    }
  }

  func didReceive(_ response: UNNotificationResponse,
                  completionHandler completion: @escaping (UNNotificationContentExtensionResponseOption) -> Void) {
    completion(.dismissAndForwardAction)
  }
}
