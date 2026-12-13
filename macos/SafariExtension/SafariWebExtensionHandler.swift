import Foundation
import SafariServices

/// Safari's counterpart of the native-messaging helper. Safari hands the popup's
/// `browser.runtime.sendNativeMessage` payload to this class, inside JobHunter.app, instead of starting a
/// separate program. The answer comes from the same `Handoff` code the other browsers use.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  func beginRequest(with context: NSExtensionContext) {
    let payload = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey]
    let reply: Reply
    if let payload, JSONSerialization.isValidJSONObject(payload),
      let data = try? JSONSerialization.data(withJSONObject: payload),
      data.count <= Handoff.maxMessageBytes,
      let message = try? JSONDecoder().decode(Message.self, from: data)
    {
      reply = Handoff.reply(to: message, dryRun: false)
    } else {
      reply = Reply(ok: false, message: "The message could not be read.", handoff: nil)
    }
    let response = NSExtensionItem()
    if let data = try? JSONEncoder().encode(reply),
      let object = try? JSONSerialization.jsonObject(with: data)
    {
      response.userInfo = [SFExtensionMessageKey: object]
    }
    context.completeRequest(returningItems: [response], completionHandler: nil)
  }
}
