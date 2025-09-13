//
//  AccountView.swift
//  SteadyStreak
//
//  Created by Randall Ridley on 8/29/25.
//

import Foundation
import SwiftData
import SwiftUI

struct AccountView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                if CloudSyncService.isSignedIn() {
                    Section("Account") {
                        LabeledContent("User ID", value: CloudSyncService.currentUserId ?? "—")
                        Button(role: .destructive) {
                            CloudSyncService.signOut()
                            message = "Signed out."
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                } else {
                    Section("Email & Password") {
                        TextField("Email", text: $email)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)

                        HStack {
                            Button {
                                Task { await signUp() }
                            } label: { Text("Create Account") }
                                .disabled(!validInputs || busy)

                            Spacer()

                            Button {
                                Task { await signIn() }
                            } label: { Text("Sign In") }
                                .disabled(!validInputs || busy)
                        }
                    }

                    Section {
                        Button {
                            Task { await signInWithGoogle() }
                        } label: {
                            Label("Sign in with Google", systemImage: "g.circle")
                        }
                        .disabled(busy)
                    }
//                    footer: {
//                        Text("We’ll store your snapshot in DynamoDB under your user ID.")
//                    }
                }

                if let msg = message {
                    Section {
                        Text(msg).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { if busy { ProgressView() } }
            }
        }
    }

    private var validInputs: Bool {
        email.contains("@") && password.count >= 6
    }

    private func signUp() async {
        await run {
            try await CloudSyncService.signUp(email: email.trimmingCharacters(in: .whitespaces), password: password)

//            try await CloudSyncService.signUp(email: email, password: password)

            message = "Account created & signed in."
        }
    }

    private func signIn() async {
        await run {
            try await CloudSyncService.signIn(email: email.trimmingCharacters(in: .whitespaces), password: password)

//            try await CloudSyncService.signIn(email: email, password: password)

            message = "Signed in."
        }
    }

    private func signInWithGoogle() async {
        await run {
            // Find a presenter (required by GoogleSignIn). If you present AccountView modally, this works:
            let top = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?.rootViewController
            try await CloudSyncService.signInWithGoogle(presenting: top as AnyObject)

//            try await CloudSyncService.signInWithGoogleProtected(presenting: top as AnyObject)

            message = "Signed in with Google."
        }
    }

    @MainActor
    private func run(_ op: @escaping () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do { try await op() } catch { message = error.localizedDescription }
    }
}
