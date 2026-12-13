import Foundation
import SwiftUI
import UIKit

/// UI de la Share Extension: muestra lo compartido, deja elegir el canal de
/// Zia Chat y lo envía reutilizando ConvexCoreClient (misma lógica que la app).
struct ShareComposerView: View {
    let extensionItems: [NSExtensionItem]
    var onFinish: () -> Void
    var onCancel: () -> Void

    private enum Phase: Equatable {
        case loading
        case needsLogin
        case ready
        case sending
        case sent
        case failed(String)
    }

    @State private var phase: Phase = .loading
    @State private var configuration = CoreAppConfiguration()
    @State private var channels: [CoreChannel] = []
    @State private var selectedChannelId: String?
    @State private var searchText = ""
    @State private var messageText = ""
    @State private var attachments: [CorePendingAttachment] = []
    @State private var oversizedNames: [String] = []
    @State private var errorText: String?
    @State private var saveAsStickers = false

    private var imageAttachments: [CorePendingAttachment] {
        attachments.filter { $0.mimeType.hasPrefix("image/") }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Enviar a Zia")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancelar", action: cancel)
                            .disabled(phase == .sending)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if phase == .sending {
                            ProgressView()
                        } else {
                            Button(saveAsStickers ? "Guardar" : "Enviar") {
                                Task { await send() }
                            }
                            .fontWeight(.semibold)
                            .disabled(!canSend)
                        }
                    }
                }
        }
        .tint(ZenitBrand.accent)
        .task { await bootstrap() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Preparando contenido…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .needsLogin:
            statusView(
                symbol: "person.crop.circle.badge.exclamationmark",
                title: "Inicia sesión en Zia Chat",
                message: "Abre la app Zia Chat e inicia sesión para poder compartir contenido a tus canales."
            )

        case .failed(let message):
            statusView(
                symbol: "exclamationmark.triangle",
                title: "No se pudo cargar",
                message: message
            )

        case .sent:
            statusView(
                symbol: "checkmark.circle.fill",
                title: saveAsStickers ? "Stickers guardados" : "Enviado",
                message: saveAsStickers
                    ? "Los stickers ya están en tu colección de Zia."
                    : "Tu contenido se envió al canal.",
                tint: ZenitBrand.accent
            )

        case .ready, .sending:
            composer
        }
    }

    private var composer: some View {
        List {
            if let errorText {
                Section {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if !imageAttachments.isEmpty {
                Section {
                    Toggle(isOn: $saveAsStickers) {
                        Label("Guardar como stickers", systemImage: "face.smiling")
                    }
                } footer: {
                    Text("Agrega las imágenes (por ejemplo, stickers .webp compartidos desde WhatsApp) a tu colección de stickers de Zia en lugar de enviarlas a un canal.")
                }
            }

            if !attachments.isEmpty || !oversizedNames.isEmpty {
                Section("Adjuntos") {
                    ForEach(attachments) { attachment in
                        HStack(spacing: 10) {
                            Image(systemName: symbolName(for: attachment))
                                .foregroundStyle(ZenitBrand.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.fileName)
                                    .lineLimit(1)
                                Text(byteText(attachment.sizeBytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !oversizedNames.isEmpty {
                        Label(
                            "Se omitieron por tamaño: \(oversizedNames.joined(separator: ", "))",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }

            if !saveAsStickers {
            Section("Mensaje") {
                TextField("Escribe un mensaje…", text: $messageText, axis: .vertical)
                    .lineLimit(1...6)
            }

            Section("Enviar al canal") {
                if filteredChannels.isEmpty {
                    Text(searchText.isEmpty ? "No hay canales disponibles." : "Sin resultados para “\(searchText)”.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredChannels) { channel in
                        Button {
                            selectedChannelId = channel.id
                        } label: {
                            HStack(spacing: 10) {
                                ShareChannelIcon(channel: channel, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(channel.displayName)
                                        .foregroundStyle(.primary)
                                    Text(channel.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if selectedChannelId == channel.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(ZenitBrand.accent)
                                }
                            }
                        }
                    }
                }
            }
            }
        }
        .searchable(text: $searchText, prompt: "Buscar canal")
        .disabled(phase == .sending)
    }

    private func statusView(
        symbol: String,
        title: String,
        message: String,
        tint: Color = .secondary
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundStyle(tint)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("Cerrar", action: cancel)
                .buttonStyle(.bordered)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Datos

    private var filteredChannels: [CoreChannel] {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return channels }
        return channels.filter { $0.displayName.lowercased().contains(term) }
    }

    private var canSend: Bool {
        guard phase == .ready else { return false }
        if saveAsStickers { return !imageAttachments.isEmpty }
        guard selectedChannelId != nil else { return false }
        let hasText = !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasText || !attachments.isEmpty
    }

    private func bootstrap() async {
        let payload = await SharedItemLoader.load(from: extensionItems)
        messageText = payload.text
        attachments = payload.attachments
        oversizedNames = payload.oversizedFileNames

        var config = CoreConfigurationStore.load()
        guard config.isUsable else {
            phase = .needsLogin
            return
        }

        // Refresca el token si está por vencer (la extensión puede abrirse
        // mucho después del último uso de la app).
        if config.accessTokenExpires() {
            if let service = try? CoreAuthService(configuration: config),
               let refreshed = try? await service.refreshSession() {
                config = refreshed
                CoreConfigurationStore.save(config)
            }
        }
        configuration = config

        do {
            let client = try ConvexCoreClient(configuration: config)
            let loaded = try await client.listChannels()
            channels = loaded
                .filter { !$0.isArchived && !$0.isVoice && $0.conversationId != nil }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Al cancelar se borran las copias hechas en el contenedor compartido.
    private func cancel() {
        PendingUploadStorage.remove(attachments)
        onCancel()
    }

    private func send() async {
        if saveAsStickers {
            await saveStickers()
            return
        }
        guard let channel = channels.first(where: { $0.id == selectedChannelId }),
              let conversationId = channel.conversationId else { return }

        phase = .sending
        errorText = nil
        do {
            let client = try ConvexCoreClient(configuration: configuration)
            _ = try await client.sendMessage(
                empresaId: channel.empresaId,
                conversationId: conversationId,
                channelId: channel.id,
                parentMessageId: nil,
                content: messageText.trimmingCharacters(in: .whitespacesAndNewlines),
                attachments: attachments
            )
            PendingUploadStorage.remove(attachments)
            phase = .sent
            try? await Task.sleep(for: .milliseconds(700))
            onFinish()
        } catch {
            phase = .ready
            errorText = error.localizedDescription
        }
    }

    /// Guarda las imágenes compartidas (p. ej. stickers de WhatsApp) en la
    /// colección de stickers de Zia, detectando el formato real (.webp, .png…).
    private func saveStickers() async {
        phase = .sending
        errorText = nil
        do {
            let client = try ConvexCoreClient(configuration: configuration)
            for (index, attachment) in imageAttachments.enumerated() {
                let data: Data
                if attachment.isFileBacked, let url = attachment.fileURL {
                    data = try Data(contentsOf: url)
                } else {
                    data = attachment.data
                }
                guard !data.isEmpty else { continue }
                let format = StickerImageFormat.detect(data)
                let base = (attachment.fileName as NSString).deletingPathExtension
                let name = base.isEmpty ? "Sticker \(index + 1)" : base
                let fileName = "sticker-\(Int(Date().timeIntervalSince1970 * 1000))-\(index).\(format.fileExtension)"
                _ = try await client.uploadSticker(name: name, data: data, fileName: fileName, mimeType: format.mimeType)
            }
            PendingUploadStorage.remove(attachments)
            phase = .sent
            try? await Task.sleep(for: .milliseconds(900))
            onFinish()
        } catch {
            phase = .ready
            errorText = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private func symbolName(for attachment: CorePendingAttachment) -> String {
        if attachment.mimeType.hasPrefix("image/") { return "photo" }
        if attachment.mimeType.hasPrefix("video/") { return "video" }
        if attachment.mimeType.hasPrefix("audio/") { return "waveform" }
        if attachment.mimeType.contains("pdf") { return "doc.richtext" }
        return "paperclip"
    }

    private func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Icono de canal con la misma lógica que ChannelLogoView de la app:
/// soporta `metadata.iconImage` como data:URL base64 (subido desde la web)
/// o URL remota, con fallback al símbolo SF + tinte del canal.
private struct ShareChannelIcon: View {
    let channel: CoreChannel
    let size: CGFloat

    @State private var decoded: UIImage?

    /// Máximo en píxeles: la extensión tiene ~120 MB, así que nunca se
    /// decodifica el icono completo.
    private nonisolated static let maxPixel: CGFloat = 90

    private var rawIcon: String? { channel.metadata?.iconImage }

    private var dataIcon: UIImage? {
        decoded ?? ChannelIconDecoder.cached(channelId: channel.id, rawValue: rawIcon, size: Self.maxPixel, scale: 1)
    }

    var body: some View {
        Group {
            if let image = dataIcon {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if let url = ChannelIconDecoder.remoteURL(from: rawIcon) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: min(10, size * 0.24), style: .continuous))
        .task(id: rawIcon) {
            guard ChannelIconDecoder.isDataURL(rawIcon) else {
                decoded = nil
                return
            }
            let channelId = channel.id
            let raw = rawIcon
            if let hit = ChannelIconDecoder.cached(channelId: channelId, rawValue: raw, size: Self.maxPixel, scale: 1) {
                decoded = hit
                return
            }
            decoded = nil
            let image = await Task.detached(priority: .userInitiated) {
                ChannelIconDecoder.decode(channelId: channelId, rawValue: raw, size: Self.maxPixel, scale: 1)
            }.value
            guard !Task.isCancelled else { return }
            decoded = image
        }
    }

    private var fallback: some View {
        ZStack {
            RoundedRectangle(cornerRadius: min(10, size * 0.24), style: .continuous)
                .fill(channel.tint)
            Image(systemName: channel.symbolName)
                .foregroundStyle(channel.isVoice || channel.visibility == .private ? Color.white : ZenitBrand.orange)
                .font(.system(size: max(13, size * 0.4), weight: .semibold))
        }
    }
}
