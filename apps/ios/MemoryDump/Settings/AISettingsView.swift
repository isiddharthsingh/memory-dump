import SwiftUI

struct AISettingsView: View {
  let ai: AISettingsStore
  @State private var pending: String?
  @State private var key = ""
  @State private var region = Self.defaultRegion
  @State private var replacing = false
  @State private var keyError: String?
  @State private var confirmRemove = false
  @State private var limitOn = false
  @State private var limitText = ""
  @FocusState private var limitFocused: Bool
  @State private var error: String?

  private static let defaultRegion = "us-east-1"

  private var shown: AISettings.Provider? {
    ai.settings?.providers.first { $0.id == pending ?? ai.settings?.provider }
  }

  private var locked: Bool { ai.writing != nil }

  private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var trimmedRegion: String { region.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    Group {
      if let settings = ai.settings {
        form(settings)
      } else if let loadError = ai.loadError {
        ErrorNotice(title: "Couldn’t load your models and usage", detail: loadError) { Task { await ai.load() } }
          .padding(20)
          .frame(maxHeight: .infinity, alignment: .top)
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(Palette.ground)
    .navigationTitle("Models & usage")
    .navigationBarTitleDisplayMode(.inline)
    .task { await ai.load() }
    .onChange(of: ai.settings?.own.limit, initial: true) { _, limit in
      limitOn = limit != nil
      limitText = limit.map { String(Format.money($0, short: true).dropFirst()) } ?? ""
    }
    .confirmationDialog(
      "Remove your \(shown?.name ?? "") key?", isPresented: $confirmRemove, titleVisibility: .visible
    ) {
      Button("Remove key", role: .destructive) { removeKey() }
    } message: {
      Text("It’s deleted, and Memory Dump goes back to its own models.")
    }
    .alert("Couldn’t save that change", isPresented: .constant(error != nil)) {
      Button("OK") { error = nil }
    } message: {
      Text(error ?? "")
    }
  }

  private func form(_ settings: AISettings) -> some View {
    Form {
      usageSection(settings.usage)
      if settings.keys {
        providerSection(settings)
        if let provider = settings.inUse, pending == nil { modelsSection(provider) }
        if pending == nil, settings.inUse != nil || settings.voyage?.key != nil { limitSection(settings) }
        if pending == nil, let voyage = settings.voyage, let usage = settings.voyageUsage {
          VoyageKeySection(ai: ai, voyage: voyage, usage: usage)
        }
      }
    }
    .scrollContentBackground(.hidden)
    .scrollDismissesKeyboard(.interactively)
  }

  private func usageSection(_ usage: AISettings.Usage) -> some View {
    Section {
      VStack(alignment: .leading, spacing: 10) {
        Text(usage.text)
        if let fraction = usage.fraction {
          ProgressView(value: fraction).tint(usage.isUsedUp ? Palette.failed : Palette.accent)
        }
      }
      .padding(.vertical, 4)
    } header: {
      Text("This month")
    } footer: {
      if !usage.footer.isEmpty { Text(usage.footer) }
    }
    .listRowBackground(Palette.card)
  }

  private func providerSection(_ settings: AISettings) -> some View {
    Section {
      Picker("Provider", selection: Binding(get: { pending ?? settings.provider }, set: { pick($0) })) {
        Text("Memory Dump").tag(String?.none)
        ForEach(settings.providers) { Text($0.name).tag(String?.some($0.id)) }
      }
      .pickerStyle(.menu)
      .disabled(locked)
      if let provider = shown {
        if let saved = provider.key, !replacing {
          LabeledContent("Key", value: "•••• \(saved.hint)")
          if provider.region, let region = saved.region { LabeledContent("Region", value: region) }
          Button("Replace key") {
            clearKeyForm()
            region = saved.region ?? Self.defaultRegion
            replacing = true
          }
          Button("Remove key", role: .destructive) { confirmRemove = true }.disabled(locked)
        } else {
          keyForm(provider)
        }
      }
    } header: {
      Text("Models from")
    } footer: {
      Text(providerFooter(settings))
    }
    .listRowBackground(Palette.card)
  }

  @ViewBuilder private func keyForm(_ provider: AISettings.Provider) -> some View {
    SecureField(provider.placeholder, text: $key)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
    if provider.region {
      LabeledContent("Region") {
        TextField(verbatim(Self.defaultRegion), text: $region)
          .multilineTextAlignment(.trailing)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
      }
    }
    if let keyError { Text(keyError).font(.footnote).foregroundStyle(Palette.failed) }
    Button(ai.writing == .key(provider: provider.id) ? "Checking…" : "Save key") { Task { await saveKey(provider) } }
      .disabled(locked || trimmedKey.isEmpty || (provider.region && trimmedRegion.isEmpty))
    if replacing { Button("Cancel") { clearKeyForm() }.disabled(locked) }
  }

  private func providerFooter(_ settings: AISettings) -> String {
    guard let shown else { return "Pick a provider to use your own API key." }
    var lines = [shown.help, "Stored encrypted and never shown again."]
    if shown.key == nil, let inUse = settings.inUse {
      lines.append("Your \(inUse.name) key stays in use until this one is saved.")
    }
    return lines.joined(separator: " ")
  }

  private func modelsSection(_ provider: AISettings.Provider) -> some View {
    Section("Models") {
      ForEach(AISettings.Job.allCases) { modelPicker($0, provider) }
    }
    .listRowBackground(Palette.card)
    .disabled(locked)
  }

  private func modelPicker(_ job: AISettings.Job, _ provider: AISettings.Provider) -> some View {
    let chosen = provider.chosen[job]
    return Picker(job.title, selection: Binding(get: { chosen }, set: { choose($0, for: job, provider) })) {
      ForEach(provider.options(including: chosen)) { Text($0.name).tag($0.id) }
    }
    .pickerStyle(.menu)
  }

  private func limitSection(_ settings: AISettings) -> some View {
    Section {
      Toggle("Monthly limit", isOn: Binding(get: { limitOn }, set: { toggleLimit($0) }))
        .tint(Palette.accent)
      if limitOn {
        HStack(spacing: 6) {
          Text(verbatim("$")).foregroundStyle(Palette.ink2)
          TextField(verbatim("10"), text: $limitText)
            .keyboardType(.decimalPad)
            .focused($limitFocused)
            .onSubmit { setLimit() }
          // Borderless, or a tap anywhere on the row would press it.
          Button("Set") { setLimit() }
            .buttonStyle(.borderless)
            .disabled(AISettings.amount(limitText).map { $0 == settings.own.limit } ?? true)
        }
      }
    } header: {
      Text("Spend limit")
    } footer: {
      Text("When this month’s spend on your key reaches it, Memory Dump stops using the key until next month.")
    }
    .listRowBackground(Palette.card)
    .disabled(locked)
  }

  @discardableResult
  private func change(
    showing optimistic: AISettings? = nil, _ request: () async throws -> AISettings
  ) async -> Bool {
    do {
      return try await ai.write(showing: optimistic, request)
    } catch {
      Haptics.error()
      self.error = error.localizedDescription
      return false
    }
  }

  private func pick(_ id: String?) {
    guard let settings = ai.settings, id != pending ?? settings.provider else { return }
    Haptics.selection()
    clearKeyForm()
    if let id, settings.providers.first(where: { $0.id == id })?.key == nil {
      pending = id
      return
    }
    pending = nil
    guard id != settings.provider else { return }
    var next = settings
    next.provider = id
    Task { await change(showing: next) { try await APIClient.shared.useProvider(id) } }
  }

  private func clearKeyForm() {
    key = ""
    region = Self.defaultRegion
    keyError = nil
    replacing = false
  }

  private func saveKey(_ provider: AISettings.Provider) async {
    keyError = nil
    do {
      let saved = try await ai.write(.key(provider: provider.id)) {
        try await APIClient.shared.saveKey(
          provider: provider.id, key: trimmedKey, region: provider.region ? trimmedRegion : nil)
      }
      guard saved else { return }
      Haptics.success()
      clearKeyForm()
      pending = nil
    } catch {
      Haptics.error()
      keyError = error.localizedDescription
    }
  }

  private func removeKey() {
    guard let provider = shown else { return }
    Task { await change { try await APIClient.shared.removeKey(provider: provider.id) } }
  }

  private func choose(_ model: String, for job: AISettings.Job, _ provider: AISettings.Provider) {
    guard var next = ai.settings, let i = next.providers.firstIndex(where: { $0.id == provider.id }),
      next.providers[i].chosen[job] != model
    else { return }
    Haptics.selection()
    next.providers[i].chosen[job] = model
    let chosen = next.providers[i].chosen
    Task {
      await change(showing: next) {
        try await APIClient.shared.setModels(
          provider: provider.id, analysis: chosen.analysis, synthesis: chosen.synthesis, ask: chosen.ask)
      }
    }
  }

  private func toggleLimit(_ on: Bool) {
    limitOn = on
    guard !on, var next = ai.settings, next.own.limit != nil else { return }
    limitFocused = false
    next.own.limit = nil
    Task { await change(showing: next) { try await APIClient.shared.setSpendLimit(nil) } }
  }

  private func setLimit() {
    guard !locked, let amount = AISettings.amount(limitText), amount != ai.settings?.own.limit else { return }
    limitFocused = false
    Task {
      if await change({ try await APIClient.shared.setSpendLimit(amount) }) { Haptics.success() }
    }
  }
}

extension AISettings {
  var inUse: Provider? { providers.first { $0.id == provider } }

  private var freeLimit: Double? { admin ? nil : free.limit }

  var summary: String {
    if let inUse { return "Your \(inUse.name) key" }
    guard let limit = freeLimit else { return "No limit" }
    return "\(Format.money(min(free.spent, limit))) of \(Format.money(limit, short: true)) free"
  }

  struct Usage: Equatable {
    var text: String
    var fraction: Double?
    var isUsedUp = false
    var footer = ""
  }

  var usage: Usage {
    let resets = Format.day(free.resets)
    var usage: Usage
    if let inUse {
      let whose = voyage?.key == nil ? "\(inUse.name) key" : "\(inUse.name) and Voyage keys"
      usage = Usage(text: "\(Format.money(own.spent)) on your \(whose) this month")
      if let limit = own.limit, limit > 0 {
        usage.fraction = min(1, max(0, own.spent / limit))
        usage.isUsedUp = own.spent >= limit
        usage.footer =
          usage.isUsedUp
          ? "You’ve reached your \(Format.money(limit)) limit. Memory Dump won’t use the key again until \(resets)."
          : "Of your \(Format.money(limit)) limit. Resets \(resets)."
      } else {
        usage.footer = "Resets \(resets)."
      }
    } else if let limit = freeLimit, free.spent >= limit {
      let wait = keys ? "You can add your own API key, or wait until \(resets)." : "It’s free again on \(resets)."
      usage = Usage(text: "You’ve used this month’s free \(Format.money(limit)). \(wait)", fraction: 1, isUsedUp: true)
    } else if let limit = freeLimit {
      usage = Usage(
        text: "\(Format.money(free.spent)) of \(Format.money(limit)) free",
        fraction: limit > 0 ? max(0, free.spent / limit) : nil,
        footer: keys ? "Resets \(resets). With your own key there’s no cap." : "Resets \(resets).")
    } else {
      usage = Usage(text: "\(Format.money(free.spent)) spent this month", footer: "No limit on this account.")
    }
    if !keys {
      usage.footer += (usage.footer.isEmpty ? "" : " ") + "Using your own API keys isn’t available yet."
    }
    return usage
  }

  /// A decimal pad types a comma in some regions.
  static func amount(_ text: String) -> Double? {
    let typed = text.trimmingCharacters(in: .whitespaces).replacing(",", with: ".")
    guard let amount = Double(typed), amount.isFinite, amount > 0 else { return nil }
    return amount
  }
}

extension AISettings {
  enum Job: CaseIterable, Identifiable {
    case analysis, synthesis, ask

    var id: Self { self }

    var title: String {
      switch self {
      case .analysis: "Reading saves"
      case .synthesis: "Writing the wiki"
      case .ask: "Answering"
      }
    }
  }
}

extension AISettings.Provider.Chosen {
  subscript(job: AISettings.Job) -> String {
    get {
      switch job {
      case .analysis: analysis
      case .synthesis: synthesis
      case .ask: ask
      }
    }
    set {
      switch job {
      case .analysis: analysis = newValue
      case .synthesis: synthesis = newValue
      case .ask: ask = newValue
      }
    }
  }
}

extension AISettings.Provider {
  func options(including chosen: String) -> [Model] {
    models.contains { $0.id == chosen } ? models : models + [Model(id: chosen, name: chosen)]
  }
}
