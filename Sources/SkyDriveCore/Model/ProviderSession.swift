import Foundation

/// Preserve the chosen origin for model text, images, credentials and warmups.
/// A benchmark reserves one HTTP attempt at a time and follows no redirects.
package enum ProviderSession {
    package static func make(_ configuration: URLSessionConfiguration, allowSameOrigin: Bool = true) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: Redirects(allowSameOrigin), delegateQueue: nil)
    }

    static func sameOrigin(_ original: URLRequest?, _ proposed: URLRequest) -> Bool {
        guard let original, original.httpMethod == proposed.httpMethod,
              let from = original.url, let to = proposed.url, to.user == nil, to.password == nil,
              let scheme = from.scheme?.lowercased(), scheme == to.scheme?.lowercased(),
              let host = from.host?.lowercased(), host == to.host?.lowercased(),
              case .ok = ProviderCatalog.validate(baseURL: to.absoluteString) else { return false }
        let standard = scheme == "https" ? 443 : 80
        return (from.port ?? standard) == (to.port ?? standard)
    }

    final class Redirects: NSObject, URLSessionTaskDelegate {
        let allowSameOrigin: Bool
        init(_ allowSameOrigin: Bool) { self.allowSameOrigin = allowSameOrigin }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let allowed = allowSameOrigin && ProviderSession.sameOrigin(task.originalRequest, request)
            completionHandler(allowed ? request : nil)
        }
    }
}
