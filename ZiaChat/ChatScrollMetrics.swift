import SwiftUI

/// El historial se ancla por fila. El final se ancla al borde, incluso si la última
/// burbuja aún no tiene su altura definitiva.
struct ChatScrollState {
    var position = ScrollPosition(idType: String.self, edge: .bottom)
    var phase: ScrollPhase = .idle
    var followsLatest = true
    var unseenCount = 0

    mutating func showLatest() {
        followsLatest = true
        unseenCount = 0
        position.scrollTo(edge: .bottom)
    }

    mutating func reveal(_ messageId: String) {
        followsLatest = false
        position.scrollTo(id: messageId, anchor: .center)
    }
}

private struct ChatScrollMetrics: Equatable {
    let contentHeight: CGFloat
    let visibleHeight: CGFloat
    let nearBottom: Bool

    init(_ geometry: ScrollGeometry) {
        contentHeight = geometry.contentSize.height
        visibleHeight = geometry.visibleRect.height
        nearBottom = contentHeight - geometry.visibleRect.maxY < 80
    }
}

struct ChatScrollBehavior: ViewModifier {
    @Binding var scroll: ChatScrollState
    let conversationId: String
    let messages: [CoreMessage]
    let currentUserId: String

    func body(content: Content) -> some View {
        content
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(scroll.followsLatest ? .bottom : nil, for: .sizeChanges)
            .scrollPosition($scroll.position, anchor: .top)
            .onScrollPhaseChange { previous, phase, context in
                scroll.phase = phase
                if phase == .idle && (previous == .interacting || previous == .decelerating) {
                    updateReadingPosition(ChatScrollMetrics(context.geometry))
                }
            }
            .onScrollGeometryChange(for: ChatScrollMetrics.self) {
                ChatScrollMetrics($0)
            } action: { previous, current in
                // La carga de adjuntos y el teclado cambian la geometría sin
                // que el usuario haya decidido subir al historial.
                if scroll.phase == .interacting || scroll.phase == .decelerating {
                    updateReadingPosition(current)
                } else if scroll.followsLatest,
                          previous.contentHeight != current.contentHeight || previous.visibleHeight != current.visibleHeight {
                    scroll.position.scrollTo(edge: .bottom)
                }
            }
            .onChange(of: conversationId, initial: true) { _, _ in
                scroll.showLatest()
            }
            .onChange(of: messages.last?.id) { previousId, _ in
                guard let latest = messages.last else { return }
                let prefix = CoreChannelsStore.optimisticMessageIdPrefix
                let mine = latest.userId == currentUserId
                let confirmation = mine && previousId?.hasPrefix(prefix) == true && !latest.id.hasPrefix(prefix)
                if previousId == nil || (mine && !confirmation) || scroll.followsLatest {
                    scroll.showLatest()
                } else if !confirmation, let previousId,
                          let index = messages.lastIndex(where: { $0.id == previousId }) {
                    scroll.unseenCount += messages.count - index - 1
                }
            }
    }

    private func updateReadingPosition(_ metrics: ChatScrollMetrics) {
        scroll.followsLatest = metrics.nearBottom
        if metrics.nearBottom { scroll.unseenCount = 0 }
    }
}
