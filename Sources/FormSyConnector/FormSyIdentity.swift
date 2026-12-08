import Foundation

struct FormSyAccount: Equatable, Sendable {
    let login: String
    let provider: String
    let serverOrigin: String
    let avatarURL: URL?

    var isLoopback: Bool {
        guard let host = URLComponents(string: serverOrigin)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }
}

extension FormSyService {
    func account() async -> FormSyAccount? {
        let selected = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let flags = (selected.isEmpty ? [] : ["--server", selected]) + (allowLoopbackHTTP ? ["--allow-loopback-http"] : [])
        guard let status = try? await call(["auth", "status", "--json"] + flags, timeout: 16),
              let verified = try? Self.document(status.stdout), let login = verified["login"] as? String, !login.isEmpty,
              let provider = verified["provider"] as? String, let origin = verified["origin"] as? String,
              selected.isEmpty || selected.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == origin else { return nil }

        let formsy = FormSyAccount(login: login, provider: provider, serverOrigin: origin, avatarURL: nil)
        guard !formsy.isLoopback, provider == "github", verified["provider_instance"] as? String == "https://github.com",
              let serverID = verified["server_id"] as? String, UUID(uuidString: serverID) != nil,
              let avatar = await githubAvatar(login: login, origin: origin, serverID: serverID) else { return formsy }
        return FormSyAccount(login: login, provider: provider, serverOrigin: origin, avatarURL: avatar)
    }

    private func githubAvatar(login: String, origin: String, serverID: String) async -> URL? {
        guard let output = try? await call(["native", "collector-identity", "--server", origin,
                                            "--expected-server-id", serverID], timeout: 16),
              let document = try? Self.document(output.stdout), document["upload_authorized"] as? Bool == false,
              let actor = document["actor"] as? JSON, actor["identity_source"] as? String == "formsy_login",
              actor["provider"] as? String == "github", actor["provider_instance"] as? String == "https://github.com",
              actor["login"] as? String == login, let subject = actor["id"] as? String,
              let id = Int64(subject), id > 0, String(id) == subject else { return nil }
        return URL(string: "https://avatars.githubusercontent.com/u/\(id)")
    }
}
