import SwiftUI

struct ProfileView: View {
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var loaded: User
  @State private var name: String
  @State private var country: DialCode
  @State private var phone: String
  @State private var saving = false
  @State private var error: String?

  init(user: User) {
    let number = Self.field(user.phone)
    _loaded = State(initialValue: user)
    _name = State(initialValue: user.displayName ?? "")
    _country = State(initialValue: number.country)
    _phone = State(initialValue: number.text)
  }

  private static func field(_ saved: String?) -> (country: DialCode, text: String) {
    guard let saved else { return (.local, "") }
    if let split = DialCode.split(saved) { return (split.country, split.national) }
    return (.local, saved)
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
  private var hasPhone: Bool { !DialCode.digits(phone).isEmpty }
  private var nameChanged: Bool { trimmedName != (loaded.displayName ?? "") }
  private var phoneUntouched: Bool {
    let number = Self.field(loaded.phone)
    return country == number.country && phone == number.text
  }
  private var phoneRemoved: Bool { !hasPhone && loaded.phone != nil }
  private var phoneChanged: Bool {
    !phoneUntouched && (hasPhone ? country.number(phone) != loaded.phone : phoneRemoved)
  }
  private var untouched: Bool { name == (loaded.displayName ?? "") && phoneUntouched }
  private var canSave: Bool {
    !saving && !trimmedName.isEmpty && (nameChanged || phoneChanged)
  }

  var body: some View {
    Form {
      Section("Name") {
        TextField("Jane Doe", text: $name).textContentType(.name)
      }
      .listRowBackground(Palette.card)

      Section {
        PhoneField(country: $country, phone: $phone)
      } header: {
        Text("Phone")
      } footer: {
        if let error {
          Text(error).foregroundStyle(Palette.failed)
        } else if phoneRemoved {
          Text("Saving removes your phone number.")
        } else {
          Text("Optional.")
        }
      }
      .listRowBackground(Palette.card)

      Section {
        LabeledContent("Email", value: loaded.email)
      } footer: {
        Text("You sign in with your email. It can’t be changed here.")
      }
      .listRowBackground(Palette.card)
    }
    .scrollContentBackground(.hidden)
    .background(Palette.ground)
    .scrollDismissesKeyboard(.interactively)
    .navigationTitle("Profile")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(saving)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") { Task { await save() } }.disabled(!canSave)
      }
    }
    .task { await refresh() }
  }

  private func refresh() async {
    await app.refreshProfile()
    guard let fresh = app.session?.user, fresh != loaded else { return }
    let fill = untouched
    loaded = fresh
    guard fill else { return }
    let number = Self.field(fresh.phone)
    name = fresh.displayName ?? ""
    country = number.country
    phone = number.text
  }

  private enum PhoneEdit {
    case keep
    case remove
    case set(String)

    var sent: String? {
      switch self {
      case .keep: nil
      case .remove: ""
      case .set(let number): number
      }
    }
  }

  private func save() async {
    guard !saving else { return }
    var edit = PhoneEdit.keep
    if hasPhone, !phoneUntouched {
      guard let number = country.number(phone) else {
        error = DialCode.refusal
        Haptics.error()
        return
      }
      if number != loaded.phone { edit = .set(number) }
    } else if phoneRemoved {
      edit = .remove
    }
    saving = true
    error = nil
    defer { saving = false }
    do {
      try await app.updateProfile(name: nameChanged ? trimmedName : nil, phone: edit.sent)
      Haptics.success()
      dismiss()
    } catch is URLError {
      error = "Can’t connect to Memory Dump. Check your connection and try again."
    } catch {
      self.error = error.localizedDescription
    }
    if error != nil { Haptics.error() }
  }
}
