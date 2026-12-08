import Foundation

enum FormSyWebState: Equatable {
    case notChecked
    case verified
    case loginRequired
    case unavailable
}

extension FormSyService {
    func checkWeb(origin: URL, receipt: FormSyGitReceipt) async -> FormSyWebState {
        guard let origin = ConnectorSettings.origin(origin.absoluteString),
              Self.identifier(receipt.projectID), Self.identifier(receipt.sessionID),
              Self.identifier(receipt.connectionID), Self.gitObjectID(receipt.oid) else { return .unavailable }

        let path = origin.appendingPathComponent("api/v1/projects")
            .appendingPathComponent(receipt.projectID)
            .appendingPathComponent("native-trace/sessions")
            .appendingPathComponent(receipt.sessionID)
        var target = URLComponents(url: path, resolvingAgainstBaseURL: false)
        target?.queryItems = [.init(name: "connection", value: receipt.connectionID), .init(name: "limit", value: "1")]
        guard let url = target?.url else { return .unavailable }

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request, delegate: FormSyWebNoRedirect()),
              let response = response as? HTTPURLResponse, response.url == url,
              response.mimeType == "application/json" else { return .unavailable }
        if response.statusCode == 401 || response.statusCode == 403 { return .loginRequired }
        guard response.statusCode == 200, let page = try? Self.document(data),
              page["session_id"] as? String == receipt.sessionID,
              page["connection_id"] as? String == receipt.connectionID,
              let activities = page["items"] as? [JSON],
              activities.contains(where: { ($0["activity_id"] as? String)?.isEmpty == false }),
              let sources = (page["sources"] as? JSON)?["items"] as? [JSON],
              sources.contains(where: { $0["oid"] as? String == receipt.oid }) else { return .unavailable }
        return .verified
    }
}

private final class FormSyWebNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
