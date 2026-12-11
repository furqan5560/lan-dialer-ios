import Combine
import FirebaseAuth
import FirebaseCore
import Foundation

struct AuthSessionSnapshot: Codable, Equatable, Sendable {
    let uid: String
    let email: String
    let idToken: String
    let verifiedAt: Date
}

enum AuthState: Equatable {
    case checking
    case signedOut
    case signedIn(AuthSessionSnapshot)
}

@MainActor
final class AuthManager: ObservableObject {
    @Published private(set) var state: AuthState = .checking
    @Published private(set) var isConfigured = false
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?

    var isSignedIn: Bool {
        if case .signedIn = state {
            return true
        }
        return false
    }

    var currentEmail: String? {
        if case .signedIn(let snapshot) = state {
            return snapshot.email
        }
        return nil
    }

    private let keychain: KeychainStore
    private let sessionKey = "firebase_auth_session"
    private var didStartRestore = false

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
        configureFirebaseIfAvailable()
    }

    func startIfNeeded() async {
        guard !didStartRestore else { return }
        didStartRestore = true
        await restoreSession()
    }

    func signIn(email: String, password: String) async {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            errorMessage = "Enter both email and password."
            return
        }
        configureFirebaseIfAvailable()
        guard isConfigured else {
            errorMessage = "Missing GoogleService-Info.plist. Add your Firebase iOS configuration to sign in."
            state = .signedOut
            return
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            let result = try await Auth.auth().signIn(withEmail: trimmedEmail, password: password)
            let token = try await result.user.getIDToken()
            let snapshot = AuthSessionSnapshot(
                uid: result.user.uid,
                email: result.user.email ?? trimmedEmail,
                idToken: token,
                verifiedAt: Date()
            )
            do {
                try keychain.saveCodable(snapshot, forKey: sessionKey)
            } catch {
                AppLog.error("Unable to persist Keychain session: \(error)")
            }
            state = .signedIn(snapshot)
        } catch {
            AppLog.error("Firebase sign-in failed: \(error.localizedDescription)")
            errorMessage = friendlySignInError(error)
            state = .signedOut
        }
    }

    func signOut() {
        keychain.delete(forKey: sessionKey)
        if isConfigured {
            do {
                try Auth.auth().signOut()
            } catch {
                AppLog.error("Firebase sign-out failed: \(error.localizedDescription)")
            }
        }
        errorMessage = nil
        state = .signedOut
    }

    private func restoreSession() async {
        configureFirebaseIfAvailable()
        guard isConfigured else {
            keychain.delete(forKey: sessionKey)
            state = .signedOut
            return
        }

        guard let user = Auth.auth().currentUser else {
            keychain.delete(forKey: sessionKey)
            state = .signedOut
            return
        }

        let cached = keychain.loadCodable(AuthSessionSnapshot.self, forKey: sessionKey)
        do {
            let token = try await user.getIDToken(forcingRefresh: true)
            let snapshot = AuthSessionSnapshot(
                uid: user.uid,
                email: user.email ?? cached?.email ?? "",
                idToken: token,
                verifiedAt: Date()
            )
            try? keychain.saveCodable(snapshot, forKey: sessionKey)
            state = .signedIn(snapshot)
        } catch {
            if isNetworkError(error), let cached, cached.uid == user.uid {
                AppLog.debug("Offline startup: using Keychain-verified session")
                state = .signedIn(cached)
            } else {
                AppLog.error("Session restoration failed: \(error.localizedDescription)")
                keychain.delete(forKey: sessionKey)
                try? Auth.auth().signOut()
                errorMessage = friendlyRestoreError(error)
                state = .signedOut
            }
        }
    }

    private func configureFirebaseIfAvailable() {
        if FirebaseApp.app() != nil {
            isConfigured = true
            return
        }
        guard let plistPath = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
              let rawPlist = NSDictionary(contentsOfFile: plistPath) as? [String: Any],
              let apiKey = rawPlist["API_KEY"] as? String,
              let appId = rawPlist["GOOGLE_APP_ID"] as? String,
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !apiKey.contains("REPLACE_WITH"),
              !appId.contains("REPLACE_WITH"),
              let options = FirebaseOptions(contentsOfFile: plistPath) else {
            isConfigured = false
            return
        }
        FirebaseApp.configure(options: options)
        isConfigured = FirebaseApp.app() != nil
    }

    private func isNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == AuthErrors.domain,
           AuthErrorCode(rawValue: nsError.code) == .networkError {
            return true
        }
        return nsError.domain == NSURLErrorDomain
    }

    private func friendlySignInError(_ error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == AuthErrors.domain,
              let code = AuthErrorCode(rawValue: nsError.code) else {
            if nsError.domain == NSURLErrorDomain {
                return "Sign-in requires an internet connection. Try again when online."
            }
            return "Sign-in failed. Check your email and password, then try again."
        }
        switch code {
        case .networkError:
            return "Sign-in requires an internet connection. Try again when online."
        case .userDisabled:
            return "This account has been disabled."
        case .invalidEmail:
            return "Enter a valid email address."
        case .wrongPassword, .invalidCredential, .userNotFound:
            return "Incorrect email or password."
        case .tooManyRequests:
            return "Too many sign-in attempts. Wait a moment and try again."
        case .operationNotAllowed:
            return "Email/Password sign-in is not enabled for this Firebase project."
        default:
            return "Sign-in failed. Check your credentials and try again."
        }
    }

    private func friendlyRestoreError(_ error: Error) -> String? {
        let nsError = error as NSError
        guard nsError.domain == AuthErrors.domain,
              let code = AuthErrorCode(rawValue: nsError.code) else {
            return nil
        }
        switch code {
        case .userDisabled:
            return "This account has been disabled."
        case .userTokenExpired, .invalidUserToken, .userNotFound:
            return "Your session expired. Sign in again."
        default:
            return nil
        }
    }
}
