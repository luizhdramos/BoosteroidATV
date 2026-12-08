import SwiftUI

/// The app's very first screen — no separate splash/"tap to sign in" screen
/// in front of it. Design decision: get straight to the email/password form,
/// no extra remote click needed to reveal it.
struct LoginView: View {
    @Environment(AuthManager.self) var authManager
    @State private var email: String = ""
    @State private var password: String = ""

    var body: some View {
        ZStack {
            loginBackdrop
            switch authManager.loginPhase {
            case .credentialsEntry:
                credentialsEntry
            case .exchangingTokens:
                exchangingView
            case .failed(let message):
                failedView(message: message, isSecurityBlock: message.contains("temporarily blocked sign-in attempts"))
            }
        }
    }

    // MARK: Credentials Entry
    //
    // CONFIRMED 2026-07-27/28 by capturing the real Android TV app's traffic
    // (Frida SSL-pinning bypass + mitmproxy): a direct email/password login,
    // no Cloudflare Turnstile challenge involved (that only gates the
    // browser-facing /auth/login page, not this REST endpoint) — exactly
    // what that app's own "Sign in Manually" screen does.
    private var credentialsEntry: some View {
        HStack(spacing: 110) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Sign In")
                    .font(.system(size: 76, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Continue to your games.")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.62))
            }
            .frame(maxWidth: 600, alignment: .leading)

            VStack(alignment: .leading, spacing: 24) {
                Text("ACCOUNT")
                    .font(.caption.weight(.semibold))
                    .tracking(2.4)
                    .foregroundStyle(.secondary)

                VStack(spacing: 18) {
                    TextField("Email", text: $email)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("Password", text: $password)
                }
                .font(.title3)

                Button {
                    authManager.submitCredentials(email: email, password: password)
                } label: {
                    HStack {
                        Text("Continue")
                        Spacer()
                        Image(systemName: "arrow.right")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)

                Text("Use the email and password associated with your account.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(42)
            .frame(width: 650)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
        }
        .padding(.horizontal, 130)
        .frame(maxWidth: 1700)
    }

    private var loginBackdrop: some View {
        ZStack {
            Color.black
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.05, blue: 0.08),
                    Color(red: 0.07, green: 0.09, blue: 0.15),
                    Color.black,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Circle()
                .fill(Color.indigo.opacity(0.24))
                .frame(width: 760, height: 760)
                .blur(radius: 150)
                .offset(x: 570, y: -330)
            Circle()
                .fill(Color.blue.opacity(0.15))
                .frame(width: 620, height: 620)
                .blur(radius: 170)
                .offset(x: -700, y: 430)
        }
        .ignoresSafeArea()
    }

    // MARK: Exchanging Tokens

    private var exchangingView: some View {
        VStack(spacing: 24) {
            ProgressView()
                .scaleEffect(2)
                .tint(.white)
            Text("Signing in...")
                .font(.title2)
                .foregroundStyle(.white)
        }
    }

    // MARK: Failed

    private func failedView(message: String, isSecurityBlock: Bool) -> some View {
        VStack(spacing: 32) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 60))
                .foregroundStyle(.yellow)
            Text(isSecurityBlock ? "Sign In Temporarily Blocked" : "Sign In Failed")
                .font(.title.weight(.semibold))
                .foregroundStyle(.white)
            Text(message)
                .font(isSecurityBlock ? .body : .caption.monospaced())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 980)

            Button(isSecurityBlock ? "Back to Sign In" : "Try Again") {
                email = ""
                password = ""
                authManager.login()
            }
                .buttonStyle(.bordered)
                .tint(.gray)
        }
        .padding(80)
    }
}
