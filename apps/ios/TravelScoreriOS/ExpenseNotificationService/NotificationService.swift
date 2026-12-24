import Foundation
import UserNotifications
import UIKit

/// Displays the expense author's profile image in the rich notification.
/// If the image is missing or unavailable the original text still arrives.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    private var task: URLSessionDataTask?
    private let lock = NSLock()

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        content = request.content.mutableCopy() as? UNMutableNotificationContent
        guard let content,
              let rawURL = content.userInfo["actor_avatar_url"] as? String,
              let url = URL(string: rawURL), url.scheme?.lowercased() == "https" else {
            finish(fallback: request.content)
            return
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        task = URLSession(configuration: configuration).dataTask(with: url) { [weak self] data, response, _ in
            guard let self else { return }
            if let data, data.count <= 5_000_000,
               let response = response as? HTTPURLResponse,
               (200..<300).contains(response.statusCode),
               let image = UIImage(data: data),
               let jpeg = image.jpegData(compressionQuality: 0.8) {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let file = directory.appendingPathComponent("avatar.jpg")
                if (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
                   (try? jpeg.write(to: file)) != nil,
                   let attachment = try? UNNotificationAttachment(identifier: "expense-author", url: file) {
                    self.lock.lock()
                    self.content?.attachments = [attachment]
                    self.lock.unlock()
                }
            }
            self.finish(fallback: request.content)
        }
        task?.resume()
    }

    override func serviceExtensionTimeWillExpire() {
        task?.cancel()
        finish(fallback: UNNotificationContent())
    }

    private func finish(fallback: UNNotificationContent) {
        lock.lock()
        let callback = handler
        handler = nil
        let result = content?.copy() as? UNNotificationContent ?? fallback
        lock.unlock()
        callback?(result)
    }
}
