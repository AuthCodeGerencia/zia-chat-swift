import SwiftUI

/// Reportar un mensaje y bloquear a su autor (guía 1.2 de App Store).
/// Las vistas ponen el mensaje en `reportTarget` o `blockTarget` y este
/// modificador pide el motivo o la confirmación y llama al store.
struct ModerationActionsModifier: ViewModifier {
    let store: CoreChannelsStore
    @Binding var reportTarget: CoreMessage?
    @Binding var blockTarget: CoreMessage?
    @State private var resultMessage: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "¿Por qué reportas este mensaje?",
                isPresented: Binding(
                    get: { reportTarget != nil },
                    set: { if !$0 { reportTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: reportTarget
            ) { message in
                ForEach(CoreReportReason.allCases) { reason in
                    Button(reason.title) { report(message, reason: reason) }
                }
                Button("Cancelar", role: .cancel) {}
            } message: { _ in
                Text("Los administradores de tu empresa revisarán el reporte.")
            }
            .alert(
                "¿Bloquear a \(blockTarget?.authorName ?? "esta persona")?",
                isPresented: Binding(
                    get: { blockTarget != nil },
                    set: { if !$0 { blockTarget = nil } }
                ),
                presenting: blockTarget
            ) { message in
                Button("Bloquear", role: .destructive) { block(message) }
                Button("Cancelar", role: .cancel) {}
            } message: { _ in
                Text("Dejarás de ver sus mensajes y su chat directo. Puedes desbloquearla en Ajustes › Personas bloqueadas.")
            }
            .alert(
                resultMessage ?? "",
                isPresented: Binding(
                    get: { resultMessage != nil },
                    set: { if !$0 { resultMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            }
    }

    private func report(_ message: CoreMessage, reason: CoreReportReason) {
        Task {
            let sent = await store.reportMessage(message, reason: reason)
            resultMessage = sent
                ? "Gracias. Enviamos el reporte a los administradores."
                : (store.lastError ?? "No se pudo enviar el reporte.")
        }
    }

    private func block(_ message: CoreMessage) {
        Task {
            let blocked = await store.blockUser(message.userId)
            if !blocked {
                resultMessage = store.lastError ?? "No se pudo bloquear a esta persona."
            }
        }
    }
}

extension View {
    func moderationActions(
        store: CoreChannelsStore,
        reportTarget: Binding<CoreMessage?>,
        blockTarget: Binding<CoreMessage?>
    ) -> some View {
        modifier(ModerationActionsModifier(store: store, reportTarget: reportTarget, blockTarget: blockTarget))
    }
}

/// Ajustes › Personas bloqueadas: lista para desbloquear.
struct BlockedUsersView: View {
    let store: CoreChannelsStore

    private var blockedUsers: [CoreUserLite] {
        let known = Dictionary(
            (store.mentionableUsers + store.directMessages.map(\.peer)).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return store.blockedUserIds
            .map { known[$0] ?? CoreUserLite(id: $0, fullName: nil) }
            .sorted { ($0.fullName ?? "") < ($1.fullName ?? "") }
    }

    var body: some View {
        List {
            if blockedUsers.isEmpty {
                Text("No has bloqueado a nadie.")
                    .foregroundStyle(.secondary)
            }
            ForEach(blockedUsers) { user in
                HStack {
                    Text(user.fullName ?? "Persona sin nombre")
                    Spacer()
                    Button("Desbloquear") {
                        Task { await store.unblockUser(user.id) }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .navigationTitle("Personas bloqueadas")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum ZiaLegal {
    static let privacyPolicyURL = URL(string: "https://agenciadevio.com/privacy")!
}
