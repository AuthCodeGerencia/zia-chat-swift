import SwiftUI
import WidgetKit

struct ZiaPersonalItem: Decodable, Identifiable {
  let id, kind, status, text, conversationId: String
  let mine: Bool
  let person: String?
  let at: Double?
  var title: String {
    let label =
      [
        "reminder": "Recordatorio", "approval": "Aprobación", "scheduled": "Programado",
        "saved": "Guardado",
      ][kind] ?? "Zia"
    let state = [
      "rejected": "Rechazada", "approved": "Aprobada", "failed": "No disponible", "due": "Vencido",
    ][status]
    return [label, person, state].compactMap { $0 }.joined(separator: " · ")
  }
}

struct ZiaPendingTask: Decodable, Identifiable {
  let id, task: String
  let dueAt: Double?
  let conversationId: String?
}

private struct ZiaMention: Decodable, Identifiable {
  let id, text, title, conversationId: String
}

private struct ZiaSearchResult: Decodable {
  struct Match: Identifiable, Decodable {
    let id, text, author, files: String
    let created: Double
  }
  let rows: [Match]
  let cursor: String?
}

private struct ZiaQueued: Codable, Identifiable {
  let id, user, conversationId, text: String
  let parent: String?
}

@MainActor @Observable
final class ZiaMailbox {
  static let shared = ZiaMailbox()
  private let defaults = UserDefaults.standard
  private var sending = false
  var queueCount = 0
  var presence = [String: String]()
  var status = "available"
  var error: String?
  struct Pulse: Decodable {
    let user, status: String
    let at: Double
  }

  private func key(_ user: String) -> String { "zia.queue.v2." + user }
  fileprivate func read(_ user: String) -> [ZiaQueued] {
    guard let data = defaults.data(forKey: key(user)) else { return [] }
    return (try? JSONDecoder().decode([ZiaQueued].self, from: data)) ?? []
  }
  private func write(_ rows: [ZiaQueued], _ user: String) {
    defaults.set(try? JSONEncoder().encode(rows), forKey: key(user))
    queueCount = rows.count
  }
  func enqueue(user: String, text: String, conversation: String, parent: String?, id: String) {
    let list = read(user).filter { $0.id != id }
    write(
      list + [
        ZiaQueued(id: id, user: user, conversationId: conversation, text: text, parent: parent)
      ], user)
  }
  func remove(_ id: String, user: String) {
    write(read(user).filter { $0.id != id }, user)
  }
  func clearSession() {
    UserDefaults(suiteName: CoreConfigurationStore.appGroupIdentifier)?.removeObject(
      forKey: "zia.taskCount")
    WidgetCenter.shared.reloadTimelines(ofKind: "ZiaTasks")
    presence = [:]
    queueCount = 0
    status = "available"
  }
  func flush(_ store: CoreChannelsStore) async {
    guard !sending, store.configuration.isUsable, !CoreChannelsStore.isDemo else { return }
    sending = true
    defer { sending = false }
    let user = store.configuration.userId
    let rows = read(user)
    queueCount = rows.count
    for row in rows {
      do {
        let config = try await store.ensureFreshSession()
        guard config.userId == user, row.user == user,
          read(user).contains(where: { $0.id == row.id })
        else { return }
        let client = try ConvexCoreClient(configuration: config)
        var args = ["conversationId": row.conversationId, "content": row.text, "nonce": row.id]
        if let parent = row.parent { args["parentMessageId"] = parent }
        let _: String = try await client.mutation("zia:publish", args)
        remove(row.id, user: user)
        store.confirmQueuedMessage(row.id, conversation: row.conversationId)
        error = nil
      } catch {
        self.error = "Quedan envíos sin confirmar."
        break
      }
    }
  }
  func refresh(_ store: CoreChannelsStore) async {
    guard store.configuration.isUsable, !CoreChannelsStore.isDemo else { return }
    await flush(store)
    do {
      let config = try await store.ensureFreshSession()
      let client = try ConvexCoreClient(configuration: config)
      let _: Bool = try await client.mutation("zia:heartbeat", ["status": status])
      let people: [Pulse] = try await client.query("zia:presence", [:])
      guard config.userId == store.configuration.userId else { return }
      presence = Dictionary(
        people.filter { $0.at > Date().timeIntervalSince1970 * 1000 - 125000 }.map {
          ($0.user, $0.status)
        }, uniquingKeysWith: { a, _ in a })
      if let company = config.empresaId {
        let tasks: [ZiaPendingTask] = try await client.query(
          "pendientes:listMine", ["empresaId": company])
        guard config.userId == store.configuration.userId else { return }
        let shared = UserDefaults(suiteName: CoreConfigurationStore.appGroupIdentifier)
        if shared?.object(forKey: "zia.taskCount") as? Int != tasks.count {
          shared?.set(tasks.count, forKey: "zia.taskCount")
          WidgetCenter.shared.reloadTimelines(ofKind: "ZiaTasks")
        }
      }
    } catch { presence = [:] }
  }
}

struct ZiaActivity: View {
  let store: CoreChannelsStore
  var channel: CoreChannel? = nil
  var source: CoreMessage? = nil
  var composer: ComposerState? = nil
  var open: (String) -> Void = { _ in }
  @State private var inbox: [ZiaPersonalItem] = []
  @State private var mentions: [ZiaMention] = []
  @State private var tasks: [ZiaPendingTask] = []
  @State private var section = 0
  @State private var kind = "saved"
  @State private var text = ""
  @State private var recipient = ""
  @State private var date = Date().addingTimeInterval(3600)
  @State private var query = ""
  @State private var searchUser = ""
  @State private var files = false
  @State private var from = Date().addingTimeInterval(-30 * 86400)
  @State private var untilDate = Date()
  @State private var matches: [ZiaSearchResult.Match] = []
  @State private var cursor: String?
  @State private var prompt = ""
  @State private var answer = ""
  @State private var error = ""
  @State private var busy = false
  @AppStorage("zia.compact") private var compact = false
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  private var mailbox: ZiaMailbox { .shared }
  private var people: [CoreUserLite] { store.mentionableUsers }
  private var localChats: [CoreChannel] { store.channels + store.directMessages.map(\.chatTarget) }
  private var chatId: String { source?.conversationId ?? channel?.conversationId ?? "" }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if source == nil {
          Picker("Sección", selection: $section) {
            Text(channel == nil ? "Hoy" : "Redactar").tag(0)
            Text("Bandeja").tag(1)
            Text("Cora").tag(2)
            Text(channel == nil ? "Ajustes" : "Buscar").tag(3)
          }
          .pickerStyle(.segmented)
          .padding(.horizontal)
          .padding(.top, 8)
        }
        List {
          if !error.isEmpty { Text(error).foregroundStyle(.red) }
          if busy { ProgressView() }
          if source != nil {
            actions
          } else {
            switch section {
            case 1:
              personal
              if channel != nil { pendingTasks }
            case 2: assistant
            case 3:
              if channel == nil { settings } else { find }
            default:
              if channel == nil {
                overview
                recent
                pendingTasks
              } else {
                composerTools
              }
            }
          }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .listSectionSpacing(16)
        .disabled(busy)
        .refreshable { try? await load() }
      }
      .background(ZenitBrand.ground)
      .navigationTitle(
        source != nil ? "Acciones del mensaje" : channel?.displayName ?? "Ponerme al día"
      )
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } } }
      .task {
        text = composer?.draft ?? ""
        recipient = store.configuration.userId
        guard !CoreChannelsStore.isDemo, source == nil else { return }
        do { try await load() } catch { self.error = "No se pudo sincronizar la actividad." }
      }
    }
  }

  private func metric(_ number: Int, _ label: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(String(number)).font(.title2.bold().monospacedDigit()).foregroundStyle(ZenitBrand.accent)
      Text(label).font(.caption.weight(.medium)).foregroundStyle(.primary)
    }
    .accessibilityElement(children: .combine)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var overview: some View {
    HStack(spacing: 10) {
      Image(colorScheme == .dark ? "ZiaLogoOnDark" : "ZiaLogo").resizable().scaledToFit().frame(width: 50, height: 45)
        .accessibilityHidden(true)
      Spacer(minLength: 2)
      metric(localChats.filter { $0.unreadCount > 0 || $0.mentionCount > 0 }.count, "Sin leer")
      metric(tasks.count, "Tareas")
      Button {
        section = 1
      } label: {
        metric(
          inbox.filter { $0.status == "due" || (!$0.mine && $0.status == "open") }.count, "Avisos")
      }.buttonStyle(.plain)
    }
    .padding(.vertical, 4)
    .listRowBackground(ZenitBrand.surface)
  }

  private func load() async throws {
    guard !CoreChannelsStore.isDemo else { return }
    let config = try await store.ensureFreshSession()
    let client = try ConvexCoreClient(configuration: config)
    if let company = config.empresaId {
      tasks = try await client.query("pendientes:listMine", ["empresaId": company])
    }
    inbox = try await client.query("zia:inbox", [:])
    if channel == nil {
      mentions = try await client.query("zia:mentions", [:])
    }
  }

  private func perform(_ action: @escaping (ConvexCoreClient) async throws -> Void) {
    guard !busy, !CoreChannelsStore.isDemo else {
      error = "Acción disponible con tu cuenta."
      return
    }
    busy = true
    error = ""
    Task {
      defer { busy = false }
      do {
        let config = try await store.ensureFreshSession()
        try await action(ConvexCoreClient(configuration: config))
      } catch { self.error = error.localizedDescription }
    }
  }

  private func select(_ id: String) {
    if let target = localChats.first(where: { $0.conversationId == id }) {
      dismiss()
      open(target.id)
    }
  }

  @ViewBuilder private var recent: some View {
    let unread = localChats.filter { $0.unreadCount > 0 || $0.mentionCount > 0 }
    if !mentions.isEmpty {
      Section("Menciones · últimos 7 días") {
        ForEach(mentions) { item in
          Button {
            select(item.conversationId)
          } label: {
            VStack(alignment: .leading, spacing: 3) {
              Text(item.title).font(.caption.bold()).foregroundStyle(ZenitBrand.accent)
              Text(item.text).foregroundStyle(.primary).lineLimit(2)
            }
          }
        }
      }
    }
    Section("Conversaciones sin leer") {
      if unread.isEmpty { Text("Estás al día").foregroundStyle(.secondary) }
      ForEach(unread) { chat in
        Button {
          select(chat.conversationId ?? "")
        } label: {
          HStack(spacing: 12) {
            ChannelLogoView(channel: chat, size: 35)
            VStack(alignment: .leading, spacing: 3) {
              Text(chat.displayName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
              if let preview = chat.lastMessageContent, !preview.isEmpty {
                Text(preview).font(.caption).lineLimit(1).foregroundStyle(.secondary)
              }
            }
            Spacer()
            Text(chat.mentionCount > 0 ? "@\(chat.mentionCount)" : "\(chat.unreadCount)")
              .font(.caption.bold())
              .padding(.horizontal, 8).padding(.vertical, 4)
              .foregroundStyle(ZenitBrand.onOrange).background(ZenitBrand.orange, in: Capsule())
          }
        }
      }
    }
    let decisions = localChats.filter { chat in
      guard let last = chat.lastMessageAt, last.timeIntervalSinceNow > -86400,
        let text = chat.lastMessageContent
      else { return false }
      return text.range(
        of:
          #"(?i)\b(acordamos|se acordó|aprobamos|aprobada|aprobado|decidimos|se decidió|confirmado|confirmada)\b"#,
        options: .regularExpression) != nil
    }
    if !decisions.isEmpty {
      Section("Posibles acuerdos · 24 h") {
        ForEach(decisions) { chat in
          Button {
            select(chat.conversationId ?? "")
          } label: {
            VStack(alignment: .leading, spacing: 3) {
              Text(chat.displayName).font(.caption.bold()).foregroundStyle(ZenitBrand.accent)
              Text(chat.lastMessageContent ?? "").foregroundStyle(.primary).lineLimit(3)
            }
          }
        }
      }
    }
  }

  @ViewBuilder private var settings: some View {
    Section("Mi experiencia") {
      if let url = URL(string: CoreEnvironment.shared.appURL + "/dashboard/meetings") {
        Link("Reuniones en Azank", destination: url)
      }
      Toggle("Vista compacta", isOn: $compact).tint(ZenitBrand.orange)
      Picker(
        "Disponibilidad",
        selection: Binding(
          get: { mailbox.status },
          set: { value in
            mailbox.status = value
            Task { await mailbox.refresh(store) }
          })
      ) {
        Text("Disponible").tag("available")
        Text("Ocupado").tag("busy")
        Text("Ausente").tag("away")
      }
      if mailbox.queueCount > 0 {
        Button("Reintentar envíos (\(mailbox.queueCount))") { Task { await mailbox.flush(store) } }
        if let warning = mailbox.error { Text(warning).font(.caption) }
        ForEach(mailbox.read(store.configuration.userId)) { row in
          VStack(alignment: .leading, spacing: 5) {
            Text(row.text).lineLimit(2)
            Button("Cancelar envío", role: .destructive) { store.discardFailed(messageId: row.id) }
              .buttonStyle(.borderless)
          }
        }
      }
    }
  }

  @ViewBuilder private var pendingTasks: some View {
    Section("Mis pendientes") {
      if tasks.isEmpty { Text("Sin pendientes").foregroundStyle(.secondary) }
      ForEach(tasks) { t in
        Button {
          if let id = t.conversationId { select(id) }
        } label: {
          VStack(alignment: .leading) {
            Text(t.task)
            if let at = t.dueAt {
              Text(Date(timeIntervalSince1970: at / 1000).formatted()).font(.caption)
            }
          }
        }
      }
    }
  }

  @ViewBuilder private var personal: some View {
    Section("Guardados, recordatorios, envíos y aprobaciones") {
      if inbox.isEmpty { Text("Sin elementos").foregroundStyle(.secondary) }
      ForEach(inbox) { item in
        VStack(alignment: .leading, spacing: 7) {
          Text(item.title).font(.caption.bold()).foregroundStyle(ZenitBrand.accent)
          Button(item.text) { select(item.conversationId) }.buttonStyle(.plain)
          if let at = item.at {
            Text(Date(timeIntervalSince1970: at / 1000).formatted()).font(.caption)
          }
          HStack {
            if item.mine {
              Button(item.kind == "scheduled" ? "Cancelar envío" : "Quitar") {
                resolve(item, "remove")
              }
            } else if item.status == "open" {
              Button("Aprobar") { resolve(item, "approved") }
              Button("Rechazar") { resolve(item, "rejected") }
            }
          }.buttonStyle(.borderless)
        }
      }
    }
  }

  private func resolve(_ item: ZiaPersonalItem, _ action: String) {
    perform { client in
      let _: Bool = try await client.mutation("zia:resolve", ["id": item.id, "action": action])
      try await load()
    }
  }

  @ViewBuilder private var actions: some View {
    if let source {
      Section {
        Text(source.content).lineLimit(3)
        Picker("Acción", selection: $kind) {
          Text("Guardar").tag("saved")
          Text("Recordar").tag("reminder")
          Text("Tarea").tag("task")
          Text("Aprobación").tag("approval")
        }.onChange(of: kind) { _, value in
          text = value == "task" ? source.content : ""
          recipient = value == "approval" ? "" : store.configuration.userId
        }
        if kind == "task" || kind == "approval" {
          TextField("Descripción", text: $text, axis: .vertical)
          Picker("Responsable", selection: $recipient) {
            Text("Selecciona").tag("")
            if kind == "task" && !people.contains(where: { $0.id == store.configuration.userId }) {
              Text("Yo").tag(store.configuration.userId)
            }
            ForEach(people.filter { kind != "approval" || $0.id != store.configuration.userId }) {
              user in
              Text(user.displayName).tag(user.id)
            }
          }
        }
        if kind == "task" || kind == "reminder" {
          DatePicker("Fecha", selection: $date, in: Date()...)
        }
        Button("Confirmar") { create(kind) }
          .disabled(
            (kind == "task" || kind == "approval")
              && (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || recipient.isEmpty)
          )
      }
      if let audio = source.attachments?.first(where: { $0.isAudio }), let url = audio.resolvedURL {
        Section("Nota de voz") {
          Button("Transcribir con IA") {
            perform { _ in
              guard url.scheme == "https" else { throw ConvexCoreError.invalidURL }
              let (data, _) = try await URLSession.shared.data(from: url)
              guard data.count <= 24_000_000 else {
                throw ConvexCoreError.server("Audio demasiado largo")
              }
              try await ask(data, mime: audio.mimeType ?? "audio/mp4")
            }
          }
          if !answer.isEmpty {
            Text(answer).textSelection(.enabled)
            if let composer, composer.draft.isEmpty {
              Button("Usar como borrador") {
                composer.draft = answer
                dismiss()
              }
            }
          }
        }
      }
    }
  }

  private var composerTools: some View {
    Section("Programar envío de texto") {
      TextField("Mensaje", text: $text, axis: .vertical)
      DatePicker("Enviar", selection: $date, in: Date()...)
      Button("Programar") { create("scheduled") }.disabled(
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      if let composer {
        HStack {
          ForEach(["**", "*", "<u>"], id: \.self) { tag in
            Button(tag == "**" ? "Negrita" : tag == "*" ? "Cursiva" : "Subrayado") {
              composer.draft = tag + text + (tag == "<u>" ? "</u>" : tag)
              dismiss()
            }
          }
        }.buttonStyle(.borderless).disabled(text.isEmpty)
      }
    }
  }

  private func create(_ value: String) {
    perform { client in
      var args: [String: Any] = ["kind": value, "conversationId": chatId]
      if let source { args["messageId"] = source.id }
      if ["task", "scheduled", "reminder"].contains(value) {
        args["at"] = date.timeIntervalSince1970 * 1000
      }
      if ["task", "approval"].contains(value) { args["recipient"] = recipient }
      if ["task", "scheduled", "approval"].contains(value) { args["text"] = text }
      let _: String = try await client.mutation("zia:create", args)
      if value == "scheduled" && composer?.draft == text { composer?.draft = "" }
      Haptics.tap()
      dismiss()
    }
  }

  private var find: some View {
    Section("Buscar con filtros") {
      TextField("Texto o nombre de archivo", text: $query)
      Picker("Persona", selection: $searchUser) {
        Text("Todas").tag("")
        ForEach(people) { person in Text(person.displayName).tag(person.id) }
      }
      DatePicker("Desde", selection: $from, displayedComponents: .date)
      DatePicker("Hasta", selection: $untilDate, displayedComponents: .date)
      Toggle("Con archivos", isOn: $files).tint(ZenitBrand.orange)
      Button("Buscar") { search(more: false) }
      ForEach(matches) { match in
        VStack(alignment: .leading) {
          Text(Date(timeIntervalSince1970: match.created / 1000).formatted()).font(.caption)
          Text(match.text + " " + match.files).textSelection(.enabled)
        }
      }
      if cursor != nil { Button("Buscar anteriores") { search(more: true) } }
    }
  }

  private func search(more: Bool) {
    perform { client in
      let calendar = Calendar.current
      var args: [String: Any] = [
        "conversationId": chatId, "text": query, "files": files,
        "since": calendar.startOfDay(for: from).timeIntervalSince1970 * 1000,
        "before": calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: untilDate))!
          .timeIntervalSince1970 * 1000,
      ]
      if more, let cursor { args["cursor"] = cursor }
      if !searchUser.isEmpty { args["author"] = searchUser }
      let result: ZiaSearchResult = try await client.query("zia:history", args)
      matches = (more ? matches : []) + result.rows
      cursor = result.cursor
    }
  }

  private var assistant: some View {
    Section("Cora · IA") {
      Text("Se usará el contexto reciente. Revisa la respuesta antes de compartirla.").font(
        .caption
      ).foregroundStyle(.secondary)
      TextField("Pregunta o notas de la reunión", text: $prompt, axis: .vertical)
      ForEach(
        channel == nil
          ? ["Mi resumen diario"]
          : [
            "Resumir conversación", "Extraer acuerdos y responsables", "Preparar minuta",
            "Responder a mi pregunta",
          ], id: \.self
      ) { label in
        Button(label) {
          perform { _ in
            let context =
              channel == nil
              ? localChats.compactMap { chat -> [String: String]? in
                guard let date = chat.lastMessageAt, date.timeIntervalSinceNow > -86400,
                  let last = chat.lastMessageContent
                else { return nil }
                return [
                  "content": last, "author_name": chat.displayName, "created_at": date.formatted(),
                ]
              }
              : (store.messages[chatId] ?? []).filter { $0.deletedAt == nil }.suffix(40).map {
                [
                  "content": $0.content, "created_at": $0.createdAt.formatted(),
                  "author_name": $0.author?.displayName ?? "",
                ]
              }
            let body: [String: Any] = [
              "message": label + ". " + prompt
                + " Usa únicamente el contexto y señala los datos que falten.",
              "contextMessages": context,
            ]
            try await ask(JSONSerialization.data(withJSONObject: body), mime: "application/json")
          }
        }
      }
      if !answer.isEmpty {
        Text(answer).textSelection(.enabled)
        if let composer, composer.draft.isEmpty {
          Button("Usar como borrador") {
            composer.draft = answer
            dismiss()
          }
        }
      }
    }
  }

  private func ask(_ body: Data, mime: String) async throws {
    guard let url = URL(string: CoreEnvironment.shared.appURL + "/api/core/convex-ai") else {
      throw ConvexCoreError.invalidURL
    }
    var request = URLRequest(url: url)
    request.timeoutInterval = 60
    request.httpMethod = "POST"
    request.setValue(
      "Bearer " + store.configuration.accessToken, forHTTPHeaderField: "Authorization")
    request.setValue(mime, forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let (data, _) = try await URLSession.shared.data(for: request)
    let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    if let failure = result?["error"] as? String { throw ConvexCoreError.server(failure) }
    answer = (result?["answer"] ?? result?["text"]) as? String ?? "No se obtuvo respuesta"
  }
}
