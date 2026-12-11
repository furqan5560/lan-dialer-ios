import SwiftUI
import UIKit

struct ContactsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openURL) private var openURL
    @ObservedObject var gateway: GatewayClient
    @State private var searchText = ""
    @State private var debouncedSearchText = ""

    private var filteredContacts: [CachedContact] {
        guard !debouncedSearchText.isEmpty else { return model.contacts }
        return model.contacts.filter { contact in
            contact.fullName.localizedCaseInsensitiveContains(debouncedSearchText)
                || contact.phoneNumbers.contains {
                    $0.localizedCaseInsensitiveContains(debouncedSearchText)
                }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.hasContactsAccess {
                    contactsList
                } else {
                    permissionContent
                }
            }
            .navigationTitle("Contacts")
            .background(Color(.systemBackground))
            .toolbarBackground(Color(.systemBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .searchable(text: $searchText, prompt: "Search contacts")
            .onAppear(perform: model.loadContactsIfNeededOnTabAppear)
            .task(id: searchText) {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                debouncedSearchText = searchText
            }
        }
    }

    @ViewBuilder
    private var permissionContent: some View {
        switch model.contactsPermission {
        case .denied, .restricted:
            permissionMessage(
                title: "Contacts access is off",
                detail: "Allow access in Settings to browse contacts and choose a number to dial."
            ) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Label("Open Settings", systemImage: "gearshape")
            }
        case .notDetermined:
            permissionMessage(
                title: "Dial from your contacts",
                detail: "Contacts are only read when you open this tab. Choose a number to place a call through your connected gateway."
            ) {
                model.requestContactsAccess()
            } label: {
                Label("Allow Contacts", systemImage: "person.crop.circle.badge.plus")
            }
        default:
            permissionMessage(
                title: "Contacts unavailable",
                detail: "The current contacts permission status could not be determined."
            ) {
                model.requestContactsAccess()
            } label: {
                Label("Check Permission", systemImage: "arrow.clockwise")
            }
        }
    }

    private var contactsList: some View {
        Group {
            if let error = model.contactsError {
                if model.contacts.isEmpty {
                    EmptyStateView(
                        title: "Could not load contacts",
                        systemImage: "person.crop.circle.badge.exclamationmark",
                        detail: error
                    )
                } else {
                    contactsScrollView(error: error)
                }
            } else if model.contacts.isEmpty {
                if model.isLoadingContacts {
                    ProgressView("Loading contacts…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyStateView(
                        title: "No phone contacts",
                        systemImage: "person.crop.circle",
                        detail: "Contacts with phone numbers will appear here."
                    )
                }
            } else if filteredContacts.isEmpty {
                EmptyStateView(
                    title: "No matching contacts",
                    systemImage: "magnifyingglass",
                    detail: "Try a different name or phone number."
                )
            } else {
                contactsScrollView(error: nil)
            }
        }
    }

    private func contactsScrollView(error: String?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                }
                if model.isLoadingContacts {
                    ProgressView("Refreshing contacts…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                ForEach(filteredContacts) { contact in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 10) {
                            Text(contact.initials.isEmpty ? "?" : contact.initials)
                                .font(.caption.weight(.semibold))
                                .frame(width: 38, height: 38)
                                .background(.ultraThinMaterial, in: Circle())
                            Text(contact.fullName)
                                .font(.headline)
                            Spacer(minLength: 0)
                        }
                        ForEach(contact.phoneNumbers, id: \.self) { number in
                            Button {
                                model.placeCall(number: number)
                            } label: {
                                HStack {
                                    Label(number, systemImage: "phone")
                                    Spacer()
                                    Image(systemName: "phone.fill")
                                        .foregroundStyle(.green)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(gateway.phase != .connected)
                        }
                    }
                    .padding(.vertical, 10)
                    Divider()
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollContentBackground(.hidden)
    }

    private func permissionMessage<Label: View>(
        title: String,
        detail: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(action: action, label: label)
                .buttonStyle(GlassButtonStyle(tint: .blue))
                .padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
