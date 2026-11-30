import Contacts
import SwiftUI
import UIKit

struct ContactsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openURL) private var openURL
    @ObservedObject var gateway: GatewayClient
    @State private var searchText = ""

    private var filteredContacts: [CNContact] {
        guard !searchText.isEmpty else { return model.contacts }
        return model.contacts.filter { contact in
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            return name.localizedCaseInsensitiveContains(searchText)
                || contact.phoneNumbers.contains {
                    $0.value.stringValue.localizedCaseInsensitiveContains(searchText)
                }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.contactsPermission {
                case .authorized:
                    contactsList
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
                @unknown default:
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
            .navigationTitle("Contacts")
            .searchable(text: $searchText, prompt: "Search contacts")
            .onAppear(perform: model.requestContactsAccess)
        }
    }

    private var contactsList: some View {
        Group {
            if let error = model.contactsError {
                EmptyStateView(
                    title: "Could not load contacts",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    detail: error
                )
            } else if model.contacts.isEmpty {
                EmptyStateView(
                    title: "No phone contacts",
                    systemImage: "person.crop.circle",
                    detail: "Contacts with phone numbers will appear here."
                )
            } else {
                List(filteredContacts, id: \.identifier) { contact in
                    Section(CNContactFormatter.string(from: contact, style: .fullName) ?? "Contact") {
                        ForEach(contact.phoneNumbers, id: \.identifier) { phone in
                            Button {
                                model.placeCall(number: phone.value.stringValue)
                            } label: {
                                HStack {
                                    Label(phone.value.stringValue, systemImage: "phone")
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
                }
            }
        }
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
