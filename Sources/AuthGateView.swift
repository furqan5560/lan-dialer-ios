import SwiftUI

struct AuthGateView<Content: View>: View {
    @ObservedObject var auth: AuthManager
    @ViewBuilder let content: () -> Content

    @State private var email = ""
    @State private var password = ""

    var body: some View {
        Group {
            switch auth.state {
            case .checking:
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Checking session…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground).ignoresSafeArea())

            case .signedOut:
                signInView

            case .signedIn:
                content()
            }
        }
        .task {
            await auth.startIfNeeded()
        }
    }

    private var signInView: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 48)

                VStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(Color.accentColor)
                    Text("LAN Dialer")
                        .font(.largeTitle.weight(.bold))
                    Text("Sign in with your account to access calling and OTP sync.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.bottom, 8)

                if !auth.isConfigured {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Firebase configuration missing (`GoogleService-Info.plist`). Add it to the app bundle before signing in.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                VStack(spacing: 12) {
                    TextField("Email", text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .padding(14)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onSubmit(submitSignIn)
                }

                if let errorMessage = auth.errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button(action: submitSignIn) {
                    Group {
                        if auth.isBusy {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Text("Sign in")
                                .font(.headline)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(auth.isBusy || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private func submitSignIn() {
        let currentEmail = email
        let currentPassword = password
        Task {
            await auth.signIn(email: currentEmail, password: currentPassword)
            if auth.isSignedIn {
                password = ""
            }
        }
    }
}
