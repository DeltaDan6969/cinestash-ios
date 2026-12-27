import SwiftUI
import SwiftData

/// Opened by scanning the code on Cinestash for LG TVs: pick accounts and send them to the TV.
struct SendToTVView: View {
    let link: TVLink
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SourceAccount.createdAt) private var accounts: [SourceAccount]
    @State private var chosen: Set<UUID> = []
    @State private var sending = false
    @State private var message: String?
    @State private var failed = false
    @State private var sent = false
    @State private var linkPhone = true
    @State private var showRemote = false

    private var sendable: [SourceAccount] { accounts.filter { TVLink.canSend($0.kind) } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if sendable.isEmpty {
                        Text("Add a Google Drive, OneDrive, Dropbox, Box, MEGA, WebDAV or S3 source in Sources first.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sendable) { account in
                        Button {
                            if chosen.contains(account.id) { chosen.remove(account.id) } else { chosen.insert(account.id) }
                        } label: {
                            HStack {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(account.name)
                                        if !account.detail.isEmpty {
                                            Text(account.detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: { Image(systemName: account.kind.symbol) }
                                Spacer()
                                Image(systemName: chosen.contains(account.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(chosen.contains(account.id) ? Color.accentColor : .secondary)
                                    .font(.title3)
                            }
                        }
                        .tint(.primary)
                    }
                } header: {
                    Text("Accounts to send")
                } footer: {
                    Text("They go straight to the TV over your Wi-Fi, encrypted with a key from the code you scanned. Box asks you to sign in once more, so the TV gets its own sign-in. Folders on this iPhone can't be reached from the TV.")
                }
                Section {
                    Toggle("Link this iPhone", isOn: $linkPhone)
                } footer: {
                    Text("Use this iPhone as a remote and keyboard for the TV (Settings, TV Remote), and carry on watching on either one: what you watch is shared with the TV's main profile.")
                }
                if let message {
                    Section {
                        Label(message, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(failed ? Color.orange : Color.green)
                        if sent && linkPhone && !LinkedTVs.shared.all.isEmpty {
                            Button { showRemote = true } label: { Label("Open TV Remote", systemImage: "av.remote") }
                        }
                    }
                }
            }
            .navigationTitle("Send to TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(sent ? "Done" : "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView() } else {
                        Button(chosen.isEmpty && linkPhone ? "Link" : "Send to TV") { Task { await send() } }
                            .disabled(chosen.isEmpty && !linkPhone)
                    }
                }
            }
            .onAppear { if chosen.isEmpty { chosen = Set(sendable.filter { $0.kind != .box }.map(\.id)) } }
            .sheet(isPresented: $showRemote) { TVRemoteView() }
        }
    }

    private func send() async {
        sending = true
        failed = false
        message = nil
        defer { sending = false }
        var payloads: [[String: Any]] = []
        var skipped: [String] = []
        for account in sendable where chosen.contains(account.id) {
            do {
                payloads.append(try await TVLink.payload(for: account))
            } catch SourceError.cancelled {
                skipped.append(account.name)
            } catch {
                skipped.append("\(account.name) (\(error.localizedDescription))")
            }
        }
        guard !payloads.isEmpty || linkPhone else {
            failed = true
            message = "Nothing was sent." + (skipped.isEmpty ? "" : " Skipped: " + skipped.joined(separator: ", "))
            return
        }
        do {
            let before = LinkedTVs.shared.all.count
            let added = try await link.send(payloads, linkAs: linkPhone ? "iPhone" : nil)
            sent = true
            let linked = linkPhone && LinkedTVs.shared.all.count >= max(1, before)
            var parts: [String] = []
            if !payloads.isEmpty { parts.append("Sent \(added) account\(added == 1 ? "" : "s") to the TV.") }
            if linked { parts.append("This iPhone is linked to the TV.") }
            message = parts.joined(separator: " ") + (skipped.isEmpty ? "" : " Skipped: " + skipped.joined(separator: ", ") + ".")
            if linked { Task { await LinkedTVs.shared.syncProgress(context: AppServices.shared.container.mainContext) } }
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .cannotConnectToHost
                    || error.code == .timedOut || error.code == .cannotFindHost {
            failed = true
            message = "Couldn't reach the TV. Check the iPhone is on the same Wi-Fi as the TV, and that Cinestash is allowed Local Network access in Settings › Privacy & Security."
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }
}
