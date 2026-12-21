import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

private extension EnvironmentValues {
    @Entry var ziaUnits: [Int: CoreInternalCompany] = [:]
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    // `@State` evalúa su valor inicial en CADA `ContentView.init()`, no solo
    // en el primero. Con `makeStore()` aquí, cada reevaluación de la escena
    // creaba un `CoreChannelsStore` desechable que leía la caché de disco en
    // el hilo principal y lanzaba su propio refresco de sesión; además sus
    // cambios invalidaban la escena otra vez (bucle de decenas de peticiones
    // por segundo hasta que el sistema cerraba la app). Los stores viven una
    // sola vez por proceso.
    @State private var store = ContentView.sharedStore
    @State private var voiceStore = ContentView.sharedVoiceStore
    private let pushService = PushNotificationService.shared
    @State private var showingSettings = false
    @State private var showingNewChannel = false
    @State private var navigationPath: [CoreChannel.ID] = []
    @State private var pushNavigationTask: Task<Void, Never>?
    @State private var lastScenePhase: ScenePhase?

    private var unitsById: [Int: CoreInternalCompany] {
        store.internalCompanies.reduce(into: [:]) { logos, unit in
            logos[unit.id] = unit
        }
    }

    private var sessionKey: String {
        store.configuration.userId + "-" + String(store.configuration.empresaId ?? 0)
    }

    private var navigationContent: some View {
        Group {
            if store.configuration.isUsable {
                NavigationStack(path: $navigationPath) {
                    ChannelListView(
                        store: store,
                        voiceStore: voiceStore,
                        showingSettings: $showingSettings,
                        showingNewChannel: $showingNewChannel,
                        navigationPath: $navigationPath
                    )
                    .navigationDestination(for: CoreChannel.ID.self) { channelId in
                        if let channel = store.channel(with: channelId) {
                            if channel.isVoice {
                                VoiceChannelView(
                                    store: store,
                                    voiceStore: voiceStore,
                                    channel: channel
                                )
                            } else {
                                ChatDetailView(
                                    store: store,
                                    voiceStore: voiceStore,
                                    channel: channel,
                                    navigationPath: $navigationPath
                                )
                            }
                        } else {
                            MissingChannelView()
                        }
                    }
                }
                .environment(\.ziaUnits, unitsById)
                .task(id: sessionKey) {
                    await store.loadInternalCompanies()
                }
                .onChange(of: navigationPath) { _, path in
                    if path.isEmpty {
                        store.closeActiveConversation()
                    }
                }
            } else {
                LoginView(store: store, showingSettings: $showingSettings)
            }
        }
    }

    var body: some View {
        navigationContent
        .task(id: store.configuration.userId + (scenePhase == .active ? ":active" : ":idle")) {
            guard scenePhase == .active, !CoreChannelsStore.isDemo, store.configuration.isUsable else { return }
            while !Task.isCancelled {
                if scenePhase == .active { await ZiaMailbox.shared.refresh(store) }
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(store: store)
        }
        .sheet(isPresented: $showingNewChannel) {
            ChannelSettingsView(store: store)
        }
        .onChange(of: store.configuration.isUsable) { _, isUsable in
            if !isUsable {
                navigationPath.removeAll()
                Task {
                    await voiceStore.leave()
                    await pushService.updateBadgeCount(0)
                }
            } else if !CoreChannelsStore.isDemo {
                Task {
                    await pushService.requestAuthorizationAndRegister()
                    await pushService.registerCurrentToken(configuration: store.configuration)
                    await syncAppBadge()
                    schedulePendingPushNavigation()
                }
            }
        }
        .onChange(of: pushService.deviceToken) { _, token in
            guard token != nil, !CoreChannelsStore.isDemo else { return }
            Task { await pushService.registerCurrentToken(configuration: store.configuration) }
        }
        .onChange(of: pushService.pendingDestination) { _, destination in
            guard destination != nil else { return }
            schedulePendingPushNavigation()
        }
        .onChange(of: pushService.foregroundEvent) { _, event in
            guard event != nil, scenePhase == .active, store.configuration.isUsable else { return }
            // Las suscripciones en vivo ya traen el mensaje; solo hay que
            // asegurarse de que siguen conectadas.
            Task {
                await store.reconnectRealtimeIfNeeded()
                await syncAppBadge()
            }
        }
        .onChange(of: store.channels) { _, _ in
            schedulePendingPushNavigation()
            Task { await syncAppBadge() }
        }
        .onChange(of: store.directMessages) { _, _ in
            Task { await syncAppBadge() }
        }
        .onChange(of: store.configuration.accessToken) { _, _ in
            guard !CoreChannelsStore.isDemo else { return }
            DiagnosticsReporter.shared.flush(configuration: store.configuration)
            Task { await pushService.registerCurrentToken(configuration: store.configuration) }
        }
        .onChange(of: scenePhase) { _, phase in
            handleScenePhaseChange(phase)
            if phase == .active { Task { await ZiaMailbox.shared.flush(store) } }
        }
        .task {
            guard store.configuration.isUsable else {
                await pushService.updateBadgeCount(0)
                return
            }
            if CoreChannelsStore.isDemo {
                openDemoChannelIfRequested()
                return
            }
            _ = try? await store.ensureFreshSession()
            await store.requireMFAIfNeeded()
            guard store.configuration.isUsable else { return }
            DiagnosticsReporter.shared.flush(configuration: store.configuration)
            await store.refresh()
            await pushService.requestAuthorizationAndRegister()
            await pushService.registerCurrentToken(configuration: store.configuration)
            await syncAppBadge()
            schedulePendingPushNavigation()
        }
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        store.setSceneActive(phase == .active)
        // Solo background -> active vuelve a descargar; el paso inactive -> active
        // del arranque ya está cubierto por el `.task` inicial.
        let resumedFromBackground = lastScenePhase == .background
        if phase == .active || phase == .background {
            lastScenePhase = phase
        }
        guard phase == .active else { return }
        Task {
            guard store.configuration.isUsable, !CoreChannelsStore.isDemo else {
                await pushService.updateBadgeCount(0)
                return
            }
            if resumedFromBackground {
                _ = try? await store.ensureFreshSession()
                await store.requireMFAIfNeeded()
                guard store.configuration.isUsable else { return }
                DiagnosticsReporter.shared.flush(configuration: store.configuration)
            }
            // Un refresh de arranque cancelado por un paso a inactive se retoma aquí.
            if resumedFromBackground || !store.hasCompletedRefresh {
                await store.refresh()
            }
            await store.reconnectRealtimeIfNeeded()
            await syncAppBadge()
            schedulePendingPushNavigation()
        }
    }

    static let sharedStore = makeStore()
    static let sharedVoiceStore = CoreVoiceRoomStore()

    private static func makeStore() -> CoreChannelsStore {
        #if DEBUG
        if CoreChannelsStore.isDemo {
            return CoreChannelsStore.demo()
        }
        #endif
        return CoreChannelsStore()
    }

    /// `-zia-demo-open`: abre el primer canal de texto sin tocar la lista.
    private func openDemoChannelIfRequested() {
        if ZiaDemoMode.opensNewChannelSheet { showingNewChannel = true }
        guard ZiaDemoMode.opensFirstChannel, navigationPath.isEmpty else { return }
        let requested = ZiaDemoMode.openChannelSlug.flatMap { slug in store.textChannels.first { $0.slug == slug } }
        guard let channel = requested ?? store.textChannels.first else { return }
        store.selectedChannelId = channel.id
        navigationPath = [channel.id]
    }

    private func syncAppBadge() async {
        guard !CoreChannelsStore.isDemo else { return }
        let unreadCount = store.textChannels.reduce(0) { $0 + $1.unreadCount }
            + store.directMessages.reduce(0) { $0 + $1.unreadCount }
        await pushService.updateBadgeCount(unreadCount)
    }

    private func schedulePendingPushNavigation() {
        guard scenePhase == .active,
              pushService.pendingDestination != nil,
              pushNavigationTask == nil else {
            return
        }
        pushNavigationTask = Task {
            await Task.yield()
            guard !Task.isCancelled, scenePhase == .active else {
                pushNavigationTask = nil
                return
            }
            await openPendingPushDestination()
            pushNavigationTask = nil
        }
    }

    private func openPendingPushDestination() async {
        guard let destination = pushService.pendingDestination,
              store.configuration.isUsable else {
            return
        }

        var latestError: Error?
        for attempt in 0..<3 {
            guard !Task.isCancelled,
                  pushService.pendingDestination == destination else {
                return
            }

            do {
                if let channel = try await store.channelForNotification(
                    channelId: destination.channelId,
                    conversationId: destination.conversationId
                ) {
                    // Navigate first; ChatDetailView's task loads the conversation.
                    // It does not re-run when the user is already on this channel,
                    // so refresh explicitly in that case.
                    let alreadyOpen = navigationPath == [channel.id]
                    store.selectedChannelId = channel.id
                    navigationPath = [channel.id]
                    pushService.consume(destination)
                    pushService.lastError = nil
                    if alreadyOpen {
                        Task { await store.open(channel, force: true) }
                    }
                    return
                }
            } catch {
                latestError = error
            }

            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(450 * (attempt + 1)))
            }
        }

        pushService.lastError = latestError?.localizedDescription
            ?? "The chat from this notification is not available for this account."
    }
}

private struct LoginView: View {
    let store: CoreChannelsStore
    @Binding var showingSettings: Bool
    @State private var email = ""
    @State private var password = ""
    @State private var mfaCode = ""
    @FocusState private var focusedField: LoginField?

    private enum LoginField {
        case email
        case password
        case mfaCode
    }

    private var needsMFA: Bool { store.mfaPendingConfiguration != nil }

    private var canVerifyMFA: Bool {
        mfaCode.count == 6 && !store.isVerifyingMFA
    }

    private var canLogin: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !password.isEmpty &&
        !store.isLoggingIn
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color("LaunchBackground").ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 24) {
                        VStack(spacing: 14) {
                            Image("ZiaLogoOnDark")
                                .accessibilityLabel("Zia Chat")

                            Text("Tu equipo, tus conversaciones y todo lo importante en un solo lugar.")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.78))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 310)
                        }

                        if needsMFA {
                            mfaCard
                        } else {
                        VStack(alignment: .leading, spacing: 18) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Bienvenido")
                                    .font(ZenitFont.font(size: 24, weight: .bold))
                                    .foregroundStyle(ZenitBrand.ink)
                                Text("Ingresa con tu cuenta de Azank")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            loginField(title: "Correo electrónico", systemImage: "envelope.fill") {
                                TextField("Correo electrónico", text: $email, prompt: Text(verbatim: "nombre@empresa.com"))
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.emailAddress)
                                    .textContentType(.username)
                                    .submitLabel(.next)
                                    .focused($focusedField, equals: .email)
                                    .onSubmit { focusedField = .password }
                            }

                            loginField(title: "Contraseña", systemImage: "lock.fill") {
                                SecureField("Tu contraseña", text: $password)
                                    .textContentType(.password)
                                    .submitLabel(.go)
                                    .focused($focusedField, equals: .password)
                                    .onSubmit { signIn() }
                            }

                            Button(action: signIn) {
                                HStack(spacing: 10) {
                                    if store.isLoggingIn {
                                        ProgressView()
                                            .tint(ZenitBrand.accent)
                                    }
                                    Text(store.isLoggingIn ? "Ingresando..." : "Entrar a Zia")
                                        .font(.headline)
                                    if !store.isLoggingIn {
                                        Image(systemName: "arrow.right")
                                            .font(.subheadline.weight(.bold))
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 52)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(canLogin ? ZenitBrand.onOrange : ZenitBrand.accent)
                            .background(canLogin ? ZenitBrand.orange : ZenitBrand.accentSoft)
                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                            .disabled(!canLogin)

                            if let error = store.lastError {
                                Label(error, systemImage: "exclamationmark.circle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(Color.red.opacity(0.85))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            Text("Usa las mismas credenciales con las que accedes a Azank.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)

                            Link("Política de privacidad", destination: ZiaLegal.privacyPolicyURL)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ZenitBrand.accent)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .padding(24)
                        .background(ZenitBrand.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: Color.black.opacity(0.18), radius: 24, y: 14)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 34)
                    .padding(.bottom, 30)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Circle())
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel("Configuración")
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
    }

    private func signIn() {
        guard canLogin else { return }
        focusedField = nil
        Task { await store.login(email: email, password: password) }
    }

    /// Paso 2: código de 6 dígitos de Google Authenticator.
    private var mfaCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Verificación en dos pasos")
                    .font(ZenitFont.font(size: 24, weight: .bold))
                    .foregroundStyle(ZenitBrand.ink)
                Text("Abre Google Authenticator y escribe el código de 6 dígitos de tu cuenta de Azank.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            loginField(title: "Código de verificación", systemImage: "key.fill") {
                TextField("Código", text: $mfaCode, prompt: Text(verbatim: "123456"))
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.title3.monospacedDigit())
                    .focused($focusedField, equals: .mfaCode)
                    .onChange(of: mfaCode) { _, value in
                        let digits = String(value.filter(\.isNumber).prefix(6))
                        if digits != value { mfaCode = digits }
                        if digits.count == 6 { verifyMFA() }
                    }
            }

            Button(action: verifyMFA) {
                HStack(spacing: 10) {
                    if store.isVerifyingMFA {
                        ProgressView()
                            .tint(ZenitBrand.accent)
                    }
                    Text(store.isVerifyingMFA ? "Verificando..." : "Verificar")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
            }
            .buttonStyle(.plain)
            .foregroundStyle(canVerifyMFA ? ZenitBrand.onOrange : ZenitBrand.accent)
            .background(canVerifyMFA ? ZenitBrand.orange : ZenitBrand.accentSoft)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .disabled(!canVerifyMFA)

            if let error = store.lastError {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(Color.red.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button("Entrar con otra cuenta") {
                mfaCode = ""
                store.cancelMFA()
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .disabled(store.isVerifyingMFA)
        }
        .padding(24)
        .background(ZenitBrand.surface)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: Color.black.opacity(0.18), radius: 24, y: 14)
        .onAppear { focusedField = .mfaCode }
    }

    private func verifyMFA() {
        guard canVerifyMFA else { return }
        let code = mfaCode
        Task {
            await store.verifyMFA(code: code)
            if store.mfaPendingConfiguration != nil { mfaCode = "" }
        }
    }

    private func loginField<Field: View>(
        title: String,
        systemImage: String,
        @ViewBuilder field: () -> Field
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ZenitBrand.ink)

            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundStyle(ZenitBrand.accent)
                    .frame(width: 20)
                field()
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(ZenitBrand.surfaceMuted)
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(ZenitBrand.hairline, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Filtros del index de canales (chips estilo WhatsApp). El orden de los
/// casos es el orden de los chips.
enum ChannelListFilter: String, CaseIterable {
    case todos
    /// Solo canales de texto, sin directos.
    case canales
    case directos
    case hilos
    case favoritos
    case archivados
    case noLeidos
    case voz

    var title: String {
        switch self {
        case .todos: return "Todos"
        case .canales: return "Canales"
        case .directos: return "Directos"
        case .hilos: return "Hilos"
        case .archivados: return "Archivados"
        case .favoritos: return "Favoritos"
        case .noLeidos: return "No leídos"
        case .voz: return "Voz"
        }
    }

    var systemImage: String? {
        switch self {
        case .todos: return nil
        case .canales: return "number"
        case .directos: return "person.2.fill"
        case .hilos: return "bubble.left.and.bubble.right.fill"
        case .archivados: return "archivebox"
        case .favoritos: return "star.fill"
        case .noLeidos: return "circlebadge.fill"
        case .voz: return "speaker.wave.2.fill"
        }
    }

    /// Último chip abierto, por usuario, para reabrir el index donde se dejó.
    private static func defaultsKey(userId: String) -> String {
        "zia.channelList.lastFilter.\(userId)"
    }

    static func lastUsed(userId: String) -> ChannelListFilter {
        UserDefaults.standard.string(forKey: defaultsKey(userId: userId))
            .flatMap(ChannelListFilter.init(rawValue:)) ?? .todos
    }

    func remember(userId: String) {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey(userId: userId))
    }
}

/// Fila del index con sus claves de orden ya resueltas para ordenar en una
/// sola pasada.
private struct ChannelListItem: Identifiable {
    enum Kind {
        case channel(CoreChannel)
        case direct(CoreDirectMessage)
    }

    let kind: Kind
    let id: String
    let sortDate: Date
    let sortName: String
    let isUnread: Bool

    nonisolated static func activityOrder(_ first: ChannelListItem, _ second: ChannelListItem) -> Bool {
        if first.sortDate != second.sortDate {
            return first.sortDate > second.sortDate
        }
        return first.sortName.localizedCaseInsensitiveCompare(second.sortName) == .orderedAscending
    }
}

/// Listas derivadas del store, calculadas una sola vez por evaluación del
/// body de `ChannelListView` en vez de en cada chip, sección y badge.
private struct ChannelListSnapshot {
    let chatItems: [ChannelListItem]
    let textChannelItems: [ChannelListItem]
    let unreadItems: [ChannelListItem]
    let favoriteItems: [ChannelListItem]
    let directMessages: [CoreDirectMessage]
    let threadItems: [ChannelThreadItem]
    let unreadThreadItems: [ChannelThreadItem]
    let readThreadItems: [ChannelThreadItem]
    let totalUnreadCount: Int
    let channelsUnreadCount: Int
}

/// Un thread mostrado en el filtro "Hilos" del index, junto con su canal.
struct ChannelThreadItem: Identifiable {
    let channel: CoreChannel
    let summary: CoreThreadSummary

    var id: String { summary.id }
}

private struct ChannelListView: View {
    let store: CoreChannelsStore
    let voiceStore: CoreVoiceRoomStore
    @Binding var showingSettings: Bool
    @Binding var showingNewChannel: Bool
    @Binding var navigationPath: [CoreChannel.ID]
    @FocusState private var searchFocused: Bool
    @State private var searchText = ""
    @State private var showActivity = false
    @State private var archived = Set<String>()

    private func archive(_ id: String) {
        if !archived.insert(id).inserted { archived.remove(id) }
        UserDefaults.standard.set(Array(archived), forKey:"zia.archived."+store.configuration.userId)
    }
    @State private var channelToEdit: CoreChannel?
    @State private var channelFilter: ChannelListFilter
    @State private var showNewDM = false
    @State private var showingNotificationSettings = false
    @State private var selectedThreadItem: ChannelThreadItem?
    private let threadReads = ThreadReadTracker.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: CoreChannelsStore,
        voiceStore: CoreVoiceRoomStore,
        showingSettings: Binding<Bool>,
        showingNewChannel: Binding<Bool>,
        navigationPath: Binding<[CoreChannel.ID]>
    ) {
        self.store = store
        self.voiceStore = voiceStore
        _showingSettings = showingSettings
        _showingNewChannel = showingNewChannel
        _navigationPath = navigationPath
        _channelFilter = State(initialValue: ChannelListFilter.lastUsed(userId: store.configuration.userId))
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var activeFilter: ChannelListFilter { channelFilter }

    var body: some View {
        let snapshot = makeSnapshot()
        return List {
            if !store.configuration.isUsable {
                ConfigurationBanner {
                    showingSettings = true
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            if isSearching {
                channelSearchContent
            } else {
                filterChipsRow(snapshot)
                defaultChannelContent(snapshot)
            }
        }
        .onAppear {
            archived = Set(UserDefaults.standard.stringArray(forKey: "zia.archived." + store.configuration.userId) ?? [])
            #if DEBUG
            if CoreChannelsStore.isDemo && ProcessInfo.processInfo.arguments.contains("-zia-activity") {
                showActivity = true
            }
            #endif
        }
        .sheet(isPresented:$showActivity) {
            ZiaActivity(store:store) { id in
                store.selectedChannelId = id
                navigationPath = [id]
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ZenitBrand.surface)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .listSectionSpacing(0)
        .overlay {
            if store.channels.isEmpty && store.directMessages.isEmpty
                && (store.isLoading || !store.hasLoadedChatList || !store.configuration.isUsable) {
                ProgressView("Cargando chats")
            } else if store.channels.isEmpty && store.directMessages.isEmpty && store.configuration.isUsable {
                ContentUnavailableView(
                    "No hay chats",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Crea un canal o inicia un mensaje directo.")
                )
            }
        }
        .refreshable {
            await store.refresh(force: true)
            if activeFilter == .hilos {
                await store.loadAllChannelThreads(force: true)
            }
        }
        .task(id: store.configuration.userId) {
            // Precarga los threads para que el chip "Hilos" muestre su badge
            // de nuevos mensajes sin tener que entrar al filtro. Espera al
            // refresh inicial para no competir con la lista de chats.
            guard store.configuration.isUsable else { return }
            await store.refresh()
            guard !Task.isCancelled, !store.textChannels.isEmpty else { return }
            await store.loadAllChannelThreads()
        }
        .sheet(item: $selectedThreadItem) { item in
            ThreadView(store: store, channel: item.channel, root: item.summary.root)
        }
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                chatsHeader
                channelSearchBar
            }
            .background(ZenitBrand.surface)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: searchText) { _, newValue in
            store.updateChannelSearch(newValue)
        }
        .onChange(of: channelFilter) { _, filter in
            filter.remember(userId: store.configuration.userId)
        }
        .sheet(item: $channelToEdit) { channel in
            ChannelSettingsView(store: store, editing: channel)
        }
        .sheet(isPresented: $showingNotificationSettings) {
            NotificationSettingsView(store: store)
        }
        .sheet(isPresented: $showNewDM) {
            NewDirectMessageView(store: store) { channel in
                showNewDM = false
                store.selectedChannelId = channel.id
                navigationPath = [channel.id]
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if let channel = voiceStore.connectedChannel {
                    ConnectedVoiceBar(
                        voiceStore: voiceStore,
                        channel: channel,
                        onOpen: {
                            store.selectedChannelId = channel.id
                            navigationPath = [channel.id]
                        }
                    )
                }

                ChannelBottomBar(
                    onActivity: { showActivity = true },
                    onNotifications: { showingNotificationSettings = true },
                    onSettings: { showingSettings = true },
                    onSignOut: {
                        let configuration = store.configuration
                        Task {
                            await PushNotificationService.shared.unregisterCurrentUser(
                                configuration: configuration
                            )
                            store.signOut()
                        }
                    }
                )
            }
        }
    }

    private var chatsHeader: some View {
        HStack(spacing: 12) {
            Image(colorScheme == .dark ? "ZiaLogoOnDark" : "ZiaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 56, height: 44, alignment: .leading)
                .accessibilityLabel("Zia, chats")
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button {
                showingNewChannel = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(ZenitBrand.onOrange)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(ZenitBrand.orange, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!store.configuration.isUsable)
            .accessibilityLabel("Nuevo canal")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var channelSearchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Buscar canales y mensajes", text: $searchText,
                          prompt: Text("Buscar canales y mensajes").foregroundStyle(ZenitBrand.ink.opacity(0.62)))
                    .foregroundStyle(.primary)
                    .tint(ZenitBrand.orange)
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 44)
                    }
                    .accessibilityLabel("Borrar búsqueda")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(ZenitBrand.surfaceMuted, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            if searchFocused {
                Button("Cancelar") {
                    searchText = ""
                    searchFocused = false
                }
                .foregroundStyle(ZenitBrand.orange)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func makeSnapshot() -> ChannelListSnapshot {
        let userId = store.configuration.userId
        let channelItems = store.channels.filter { !archived.contains($0.id) }.map(channelItem)
        let directItems = store.directMessages.filter { !archived.contains($0.id) && !store.isBlocked($0.peer.id) }.map(directItem)
        let chatItems = (channelItems + directItems)
            .sorted(by: ChannelListItem.activityOrder)
        let favoriteIds = store.favoriteChannelIds
        let textChannels = store.textChannels.filter { !archived.contains($0.id) }

        let threadItems = textChannels
            .flatMap { channel -> [ChannelThreadItem] in
                guard let conversationId = channel.conversationId else { return [] }
                return (store.channelThreads[conversationId] ?? []).map {
                    ChannelThreadItem(channel: channel, summary: $0)
                }
            }
            .sorted { $0.summary.lastReplyAt > $1.summary.lastReplyAt }
        var unreadThreadItems: [ChannelThreadItem] = []
        var readThreadItems: [ChannelThreadItem] = []
        for item in threadItems {
            if threadReads.isUnread(item.summary, currentUserId: userId) {
                unreadThreadItems.append(item)
            } else {
                readThreadItems.append(item)
            }
        }

        let channelsUnreadCount = textChannels.reduce(0) { $0 + $1.unreadCount }
        return ChannelListSnapshot(
            chatItems: chatItems,
            textChannelItems: textChannels.map(channelItem).sorted(by: ChannelListItem.activityOrder),
            unreadItems: chatItems.filter(\.isUnread),
            favoriteItems: chatItems.filter { favoriteIds.contains($0.id) },
            directMessages: directItems.sorted(by: ChannelListItem.activityOrder).compactMap { item in
                if case let .direct(dm) = item.kind { dm } else { nil }
            },
            threadItems: threadItems,
            unreadThreadItems: unreadThreadItems,
            readThreadItems: readThreadItems,
            totalUnreadCount: channelsUnreadCount
                + store.directMessages.reduce(0) { $0 + $1.unreadCount },
            channelsUnreadCount: channelsUnreadCount
        )
    }

    private func channelItem(_ channel: CoreChannel) -> ChannelListItem {
        ChannelListItem(
            kind: .channel(channel),
            id: channel.id,
            sortDate: channel.conversationId.flatMap { store.channelPreviews[$0]?.createdAt }
                ?? channel.updatedAt
                ?? channel.createdAt
                ?? .distantPast,
            sortName: channel.displayName,
            isUnread: channel.unreadCount > 0 || channel.mentionCount > 0
        )
    }

    private func directItem(_ dm: CoreDirectMessage) -> ChannelListItem {
        ChannelListItem(
            kind: .direct(dm),
            id: dm.id,
            sortDate: dm.lastMessageAt ?? .distantPast,
            sortName: dm.peer.displayName,
            isUnread: dm.unreadCount > 0 || dm.mentionCount > 0
        )
    }

    private func filterChipsRow(_ snapshot: ChannelListSnapshot) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ChannelListFilter.allCases, id: \.self) { filter in
                    filterChip(filter, snapshot: snapshot)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(ZenitBrand.surface)
    }

    private func filterChip(_ filter: ChannelListFilter, snapshot: ChannelListSnapshot) -> some View {
        let isSelected = activeFilter == filter
        let chipBackground: Color = isSelected ? ZenitBrand.accentSoft : ZenitBrand.surfaceMuted
        let chipForeground: Color = isSelected ? ZenitBrand.accent : .primary
        let badgeCount: Int = switch filter {
        case .noLeidos: snapshot.totalUnreadCount
        case .canales: snapshot.channelsUnreadCount
        case .hilos: snapshot.unreadThreadItems.count
        default: 0
        }
        return Button {
            withAnimation(reduceMotion ? nil : .snappy) { channelFilter = filter }
            if filter == .hilos {
                Task { await store.loadAllChannelThreads() }
            }
        } label: {
            HStack(spacing: 4) {
                if let icon = filter.systemImage {
                    Image(systemName: icon)
                        .font(.caption2)
                }
                Text(filter.title)
                    .font(.caption.weight(.semibold))
                if badgeCount > 0 {
                    Text(CoreFormat.badgeCount(badgeCount))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(ZenitBrand.onOrange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(ZenitBrand.orange)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(chipBackground)
            .foregroundStyle(chipForeground)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badgeCount > 0 ? "\(filter.title), \(badgeCount) sin leer" : filter.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private func defaultChannelContent(_ snapshot: ChannelListSnapshot) -> some View {
        switch activeFilter {
        case .archivados:
            if archived.isEmpty { Text("No hay conversaciones archivadas").foregroundStyle(.secondary) }
            ForEach(store.channels.filter { archived.contains($0.id) }) { channel in channelRow(channel) }
            ForEach(store.directMessages.filter { archived.contains($0.id) }) { dm in directMessageRow(dm) }
        case .todos:
            allChannelsContent(snapshot)
        case .canales:
            textChannelsContent(snapshot)
        case .directos:
            directMessagesContent(snapshot)
        case .hilos:
            threadsContent(snapshot)
        case .favoritos:
            favoritesContent(snapshot)
        case .noLeidos:
            unreadContent(snapshot)
        case .voz:
            voiceContent
        }
    }

    // MARK: - Filtro Hilos

    @ViewBuilder
    private func threadsContent(_ snapshot: ChannelListSnapshot) -> some View {
        if store.isLoadingAllThreads && snapshot.threadItems.isEmpty {
            HStack {
                Spacer()
                ProgressView("Cargando hilos…")
                Spacer()
            }
            .padding(.top, 32)
            .listRowSeparator(.hidden)
            .listRowBackground(ZenitBrand.surface)
        } else if snapshot.threadItems.isEmpty {
            ContentUnavailableView(
                "Sin hilos",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Todavía no hay conversaciones en threads en tus canales.")
            )
            .listRowSeparator(.hidden)
        } else {
            if !snapshot.unreadThreadItems.isEmpty {
                Section {
                    ForEach(snapshot.unreadThreadItems) { item in
                        indexThreadRow(item, isUnread: true)
                    }
                } header: {
                    Label("Nuevos mensajes", systemImage: "circlebadge.fill")
                }
            }

            if !snapshot.readThreadItems.isEmpty {
                Section {
                    ForEach(snapshot.readThreadItems) { item in
                        indexThreadRow(item, isUnread: false)
                    }
                } header: {
                    if !snapshot.unreadThreadItems.isEmpty {
                        Label("Todos", systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
        }
    }

    private func indexThreadRow(_ item: ChannelThreadItem, isUnread: Bool) -> some View {
        IndexThreadRow(item: item, isUnread: isUnread)
            .contentShape(Rectangle())
            .onTapGesture { selectedThreadItem = item }
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
            .listRowBackground(ZenitBrand.surface)
    }

    @ViewBuilder
    private func directMessagesContent(_ snapshot: ChannelListSnapshot) -> some View {
        Section {
            Button {
                showNewDM = true
            } label: {
                Label("Nuevo mensaje directo", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ZenitBrand.accent)
            }
            .listRowBackground(ZenitBrand.surface)
        }

        if snapshot.directMessages.isEmpty {
            ContentUnavailableView(
                "Sin mensajes directos",
                systemImage: "person.2",
                description: Text("Inicia una conversación 1:1 con alguien de tu empresa.")
            )
            .listRowSeparator(.hidden)
        } else {
            Section {
                ForEach(snapshot.directMessages) { dm in
                    directMessageRow(dm)
                }
            }
        }
    }

    private func openDM(_ dm: CoreDirectMessage) {
        store.selectedChannelId = dm.id
        navigationPath = [dm.id]
    }

    @ViewBuilder
    private func allChannelsContent(_ snapshot: ChannelListSnapshot) -> some View {
        Section {
            ForEach(snapshot.chatItems) { item in
                chatRow(item)
            }
        }
    }

    @ViewBuilder
    private func textChannelsContent(_ snapshot: ChannelListSnapshot) -> some View {
        if snapshot.textChannelItems.isEmpty {
            if store.hasLoadedChatList && !(store.channels.isEmpty && store.directMessages.isEmpty) {
                ContentUnavailableView(
                    "Sin canales",
                    systemImage: "number",
                    description: Text("Crea un canal desde el botón de nuevo canal.")
                )
                .listRowSeparator(.hidden)
            }
        } else {
            Section {
                ForEach(snapshot.textChannelItems) { item in
                    chatRow(item)
                }
            }
        }
    }

    @ViewBuilder
    private func favoritesContent(_ snapshot: ChannelListSnapshot) -> some View {
        if snapshot.favoriteItems.isEmpty {
            ContentUnavailableView(
                "Sin favoritos",
                systemImage: "star",
                description: Text("Mantén presionado un canal (o deslízalo a la derecha) y elige Fijar para verlo aquí.")
            )
            .listRowSeparator(.hidden)
        } else {
            Section {
                ForEach(snapshot.favoriteItems) { item in
                    chatRow(item)
                }
            }
        }
    }

    @ViewBuilder
    private func unreadContent(_ snapshot: ChannelListSnapshot) -> some View {
        if snapshot.unreadItems.isEmpty {
            ContentUnavailableView(
                "Todo leído",
                systemImage: "checkmark.circle",
                description: Text("No tienes mensajes pendientes.")
            )
            .listRowSeparator(.hidden)
        } else {
            Section {
                ForEach(snapshot.unreadItems) { item in
                    chatRow(item)
                }
            }
        }
    }

    @ViewBuilder
    private var voiceContent: some View {
        if store.voiceChannels.isEmpty {
            ContentUnavailableView(
                "Sin canales de voz",
                systemImage: "speaker.wave.2",
                description: Text("Crea un canal de voz desde el botón de nuevo canal.")
            )
            .listRowSeparator(.hidden)
        } else {
            Section {
                ForEach(store.voiceChannels) { channel in
                    channelRow(channel)
                }
            }
        }
    }

    @ViewBuilder
    private func chatRow(_ item: ChannelListItem) -> some View {
        switch item.kind {
        case let .channel(channel):
            channelRow(channel)
        case let .direct(message):
            directMessageRow(message)
        }
    }

    private func directMessageRow(_ dm: CoreDirectMessage) -> some View {
        DirectMessageNavigationRow(
            dm: dm,
            currentUserId: store.configuration.userId,
            isFavorite: store.favoriteChannelIds.contains(dm.id),
            isMuted: store.isMuted(dm.id),
            draft: store.drafts[dm.id]?.previewText,
            onSelect: { openDM(dm) },
            onToggleFavorite: { store.toggleFavorite(dm.id) },
            onToggleMuted: { store.toggleMuted(dm.id) },
            archived: archived.contains(dm.id),
            onArchive: { archive(dm.id) },
            onMarkRead: { Task { await store.markChannelAsRead(dm.chatTarget) } }
        )
    }

    /// La fila recibe valores planos: solo se re-evalúa cuando cambia su propio
    /// canal, no con cada cambio del store.
    private func channelRow(_ channel: CoreChannel) -> some View {
        ChannelNavigationRow(
            channel: channel,
            preview: channel.conversationId.flatMap { store.channelPreviews[$0] },
            currentUserId: store.configuration.userId,
            isFavorite: store.favoriteChannelIds.contains(channel.id),
            isMuted: store.isMuted(channel.id),
            draft: channel.conversationId.flatMap { store.drafts[$0]?.previewText },
            onSelect: {
                store.selectedChannelId = channel.id
                navigationPath = [channel.id]
            },
            onToggleFavorite: { store.toggleFavorite(channel.id) },
            onToggleMuted: { store.toggleMuted(channel.id) },
            archived: archived.contains(channel.id),
            onArchive: { archive(channel.id) },
            onMarkRead: { Task { await store.markChannelAsRead(channel) } },
            onSettings: { channelToEdit = channel }
        )
    }

    @ViewBuilder
    private var channelSearchContent: some View {
        if store.isSearchingChannels {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Buscando incidencias…")
                        .foregroundStyle(.secondary)
                }
            }
        } else if store.channelSearchResults.isEmpty {
            Section {
                ContentUnavailableView(
                    "Sin resultados",
                    systemImage: "magnifyingglass",
                    description: Text("No hay incidencias de \"\(searchText)\" en tus canales.")
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        } else {
            Section {
                ForEach(store.channelSearchResults) { hit in
                    ChannelSearchResultRow(hit: hit) {
                        store.selectedChannelId = hit.channel.id
                        navigationPath = [hit.channel.id]
                        searchText = ""
                        store.clearChannelSearch()
                    }
                }
            } header: {
                Label("\(store.channelSearchResults.count) canales con incidencias", systemImage: "text.magnifyingglass")
            }
        }
    }
}

private struct ChannelBottomBar: View {
    let onActivity: () -> Void
    let onNotifications: () -> Void
    let onSettings: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        HStack {
            VStack(spacing: 3) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.title3.weight(.semibold))
                Text("Chats")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity)

            Button(action:onActivity) {
                VStack(spacing:3) {
                    Image(systemName:"tray.full").font(.title3.weight(.semibold))
                    Text("Al día").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(Color(uiColor:.secondaryLabel))
                .frame(maxWidth:.infinity)
            }
            .accessibilityLabel("Ponerme al día")
            Menu {
                Button(action: onNotifications) {
                    Label("Notificaciones", systemImage: "bell")
                }
                Button(action: onSettings) {
                    Label("Ajustes", systemImage: "gearshape")
                }
                Button(role: .destructive, action: onSignOut) {
                    Label("Cerrar sesión", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "person.crop.circle")
                        .font(.title2.weight(.semibold))
                    Text("Perfil")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 49)
        .padding(.horizontal, 28)
        .background(ZenitBrand.surface)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}

private struct DirectMessageRow: View {
    let dm: CoreDirectMessage
    let currentUserId: String
    var isFavorite: Bool = false
    var isMuted: Bool = false
    var draft: String? = nil

    private var isUnread: Bool {
        dm.unreadCount > 0 || dm.mentionCount > 0
    }

    var body: some View {
        HStack(spacing: 11) {
            AvatarView(name: dm.peer.displayName, avatarURL: dm.peer.avatarURL, size: 40)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(dm.peer.displayName)
                        .font(.body.weight(isUnread ? .bold : .regular))
                        .lineLimit(1)

                    if isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Silenciado")
                    }
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    if isFavorite {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Fijado")
                    }
                    if dm.unreadCount > 0 {
                        CountBadge(
                            text: CoreFormat.badgeCount(dm.unreadCount),
                            color: dm.mentionCount > 0 ? .red : ZenitBrand.orange
                        )
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isUnread ? "\(dm.unreadCount) sin leer" : "")
    }
}

/// Fila de DM con las mismas acciones que un canal: leído (swipe completo),
/// fijar y silenciar. `markChannelAsRead` ya acepta el canal fantasma del DM.
private struct DirectMessageNavigationRow: View {
    let dm: CoreDirectMessage
    let currentUserId: String
    let isFavorite: Bool
    let isMuted: Bool
    var draft: String? = nil
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onToggleMuted: () -> Void
    let archived: Bool
    let onArchive: () -> Void
    let onMarkRead: () -> Void

    private var isUnread: Bool {
        dm.unreadCount > 0 || dm.mentionCount > 0
    }

    var body: some View {
        DirectMessageRow(
            dm: dm,
            currentUserId: currentUserId,
            isFavorite: isFavorite,
            isMuted: isMuted,
            draft: draft
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
        .listRowBackground(ZenitBrand.surface)
        .contextMenu {
            Button(action: onToggleFavorite) {
                Label(
                    isFavorite ? "Quitar pin" : "Fijar",
                    systemImage: isFavorite ? "pin.slash.fill" : "pin.fill"
                )
            }
            if isUnread {
                Button(action: onMarkRead) {
                    Label("Marcar como leído", systemImage: "checkmark.circle")
                }
            }
            Button(action: onToggleMuted) {
                Label(
                    isMuted ? "Activar notificaciones" : "Silenciar",
                    systemImage: isMuted ? "bell" : "bell.slash"
                )
            }
        }
        .overlay(alignment:.leading) {
            if let status = ZiaMailbox.shared.presence[dm.peer.id] {
                Circle().fill(status == "busy" ? Color.red : status == "away" ? Color.orange : Color.green)
                    .frame(width:11,height:11).offset(x:31,y:15).allowsHitTesting(false)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: isUnread) {
            if isUnread {
                Button(action: onMarkRead) {
                    Label("Leído", systemImage: "checkmark.circle.fill")
                }
                .tint(ZenitBrand.accent)
            }
            Button(action: onToggleFavorite) {
                Label(
                    isFavorite ? "Quitar pin" : "Fijar",
                    systemImage: isFavorite ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(action:onArchive) {
                Label(archived ? "Restaurar" : "Archivar", systemImage:"archivebox")
            }.tint(ZenitBrand.accent)
            Button(action: onToggleMuted) {
                Label(
                    isMuted ? "Activar" : "Silenciar",
                    systemImage: isMuted ? "bell" : "bell.slash"
                )
            }
            .tint(ZenitBrand.graphite)
        }
    }
}

private struct NewDirectMessageView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    let onOpen: (CoreChannel) -> Void

    @State private var search = ""
    @State private var startingUserId: String?

    private var people: [CoreUserLite] {
        let candidates = store.mentionableUsers.filter { $0.id != store.configuration.userId }
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return candidates }
        return candidates.filter { $0.displayName.lowercased().contains(trimmed) }
    }

    var body: some View {
        NavigationStack {
            List(people) { person in
                Button {
                    startDM(with: person)
                } label: {
                    HStack(spacing: 12) {
                        AvatarView(name: person.displayName, avatarURL: person.avatarURL)
                        Text(person.displayName)
                            .foregroundStyle(.primary)
                        Spacer()
                        if startingUserId == person.id {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(startingUserId != nil)
            }
            .searchable(text: $search, prompt: "Buscar personas")
            .navigationTitle("Nuevo mensaje directo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
            }
            .task {
                await store.loadMentionableUsersIfNeeded()
            }
            .overlay {
                if store.mentionableUsers.isEmpty {
                    ContentUnavailableView(
                        "Sin personas",
                        systemImage: "person.2",
                        description: Text("No se pudieron cargar los usuarios de la empresa.")
                    )
                }
            }
        }
    }

    private func startDM(with person: CoreUserLite) {
        startingUserId = person.id
        Task {
            if let channel = await store.startDirectMessage(with: person) {
                onOpen(channel)
            }
            startingUserId = nil
        }
    }
}

private struct ChannelSearchResultRow: View {
    let hit: CoreChannelSearchHit
    let onOpen: () -> Void

    private var incidenceLabel: String {
        hit.incidenceCount == 1 ? "1 incidencia" : "\(hit.incidenceCount) incidencias"
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                ChannelLogoView(channel: hit.channel, size: 42)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(hit.channel.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if hit.channel.visibility == .private {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let preview = hit.previewSnippet, !preview.isEmpty {
                        Text(preview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                Text(incidenceLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ZenitBrand.onOrange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ZenitBrand.orange)
                    .clipShape(Capsule())
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

private struct ChannelNavigationRow: View {
    let channel: CoreChannel
    let preview: CoreMessage?
    let currentUserId: String
    let isFavorite: Bool
    let isMuted: Bool
    var draft: String? = nil
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onToggleMuted: () -> Void
    let archived: Bool
    let onArchive: () -> Void
    let onMarkRead: () -> Void
    let onSettings: () -> Void

    private var isUnread: Bool {
        channel.unreadCount > 0 || channel.mentionCount > 0
    }

    var body: some View {
        ChannelRowView(
            channel: channel,
            preview: preview,
            currentUserId: currentUserId,
            isFavorite: isFavorite,
            isMuted: isMuted,
            draft: draft
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityAddTraits(.isButton)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
        .listRowBackground(ZenitBrand.surface)
        .contextMenu {
            // Solo owner/admin del canal: el servidor rechaza los cambios del resto.
            if channel.canManage {
                Button(action: onSettings) {
                    Label("Configurar canal", systemImage: "gearshape")
                }
            }
            Button(action: onToggleFavorite) {
                Label(
                    isFavorite ? "Quitar pin" : "Fijar",
                    systemImage: isFavorite ? "pin.slash.fill" : "pin.fill"
                )
            }
            if isUnread {
                Button(action: onMarkRead) {
                    Label("Marcar como leído", systemImage: "checkmark.circle")
                }
            }
            Button(action: onToggleMuted) {
                Label(
                    isMuted ? "Activar notificaciones" : "Silenciar",
                    systemImage: isMuted ? "bell" : "bell.slash"
                )
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: isUnread) {
            if isUnread {
                Button(action: onMarkRead) {
                    Label("Leído", systemImage: "checkmark.circle.fill")
                }
                .tint(ZenitBrand.accent)
            }
            Button(action: onToggleFavorite) {
                Label(
                    isFavorite ? "Quitar pin" : "Fijar",
                    systemImage: isFavorite ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(action: onArchive) {
                Label(archived ? "Restaurar" : "Archivar", systemImage: "archivebox")
            }
            .tint(ZenitBrand.accent)
            Button(action: onToggleMuted) {
                Label(isMuted ? "Activar" : "Silenciar", systemImage: isMuted ? "bell" : "bell.slash")
            }
            .tint(.indigo)
            if channel.canManage {
                Button(action: onSettings) {
                    Label("Configurar", systemImage: "gearshape.fill")
                }
                .tint(ZenitBrand.graphite)
            }
        }
    }
}

private struct ChannelRowView: View {
    let channel: CoreChannel
    let preview: CoreMessage?
    let currentUserId: String
    let isFavorite: Bool
    var isMuted: Bool = false
    var draft: String? = nil

    private var isUnread: Bool {
        channel.unreadCount > 0 || channel.mentionCount > 0
    }

    var body: some View {
        HStack(spacing: 11) {
            ChannelLogoView(channel: channel, size: 40)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(channel.displayName)
                        .font(.body.weight(isUnread ? .bold : .regular))
                        .lineLimit(1)

                    if channel.visibility == .private {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Silenciado")
                    }
                }

                ChannelPreviewText(
                    preview: preview,
                    fallback: channel.subtitle,
                    currentUserId: currentUserId,
                    isUnread: isUnread,
                    draft: draft
                )
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 4) {
                if let preview {
                    Text(CoreFormat.conversationTime(preview.createdAt))
                        .font(.caption2)
                        .foregroundStyle(channel.unreadCount > 0 ? ZenitBrand.accent : .secondary)
                }

                HStack(spacing: 6) {
                    if isFavorite {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Fijado")
                    }

                    if channel.mentionCount > 0 {
                        CountBadge(text: "@\(CoreFormat.badgeCount(channel.mentionCount))", color: .red)
                    } else if channel.unreadCount > 0 {
                        CountBadge(text: CoreFormat.badgeCount(channel.unreadCount), color: ZenitBrand.orange)
                    }
                }

                if channel.visibleAsSuperAdmin {
                    Text("admin")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isUnread ? "\(max(channel.unreadCount, channel.mentionCount)) sin leer" : "")
    }
}

private struct ChannelPreviewText: View {
    let preview: CoreMessage?
    let fallback: String
    let currentUserId: String
    var isUnread: Bool = false
    var draft: String? = nil

    private var authorPrefix: String {
        guard let preview else { return "" }
        if preview.userId == currentUserId {
            return "Tú: "
        }
        let displayName = preview.author?.displayName ?? "Usuario"
        let name = displayName.split(whereSeparator: \.isWhitespace).first.map(String.init)
            ?? displayName
        return "\(name): "
    }

    var body: some View {
        if let draft, !draft.isEmpty {
            HStack(spacing: 5) {
                Text("Borrador:")
                    .fontWeight(.semibold)
                    .foregroundStyle(.red)
                Text(draft)
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .lineLimit(1)
        } else if let preview {
            HStack(spacing: 5) {
                Text(authorPrefix)
                    .fontWeight(.semibold)
                if preview.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let attachment = preview.attachments?.first {
                    Image(systemName: attachment.isGIF ? "sparkles.rectangle.stack" : attachment.systemImage)
                        .font(.caption)
                    Text(attachment.isGIF ? "GIF" : attachment.isImage ? "Photo" : attachment.fileName)
                } else {
                    Text(
                        preview.metadata?.isCommandCard == true
                            ? "/\(preview.metadata?.command ?? "comando")"
                            : preview.content
                    )
                }
            }
            .font(.subheadline)
            .foregroundStyle(isUnread ? .primary : .secondary)
            .lineLimit(1)
        } else {
            Text(fallback)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct MessageRowModel: Identifiable {
    let message: CoreMessage
    let showAuthorInfo: Bool
    let showsDayBoundary: Bool
    let showsNewMessagesDivider: Bool
    var id: String { message.id }

    /// Mensajes del mismo autor separados por más de este intervalo vuelven a
    /// mostrar avatar y nombre (misma regla que Slack).
    static let groupingWindow: TimeInterval = 5 * 60
}

/// Valores resueltos una sola vez por render de la lista para que cada fila
/// no repita búsquedas lineales sobre miembros, lecturas, pins e hilos.
private struct MessageListContext {
    let currentUserId: String
    let members: [CoreUserLite]
    let reads: [String: Date]
    let unreadThreadIds: Set<String>
    let pinnedMessageIds: Set<String>
    let oldestMessageId: String?
}

private struct ChatDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    let voiceStore: CoreVoiceRoomStore
    let channel: CoreChannel
    @Binding var navigationPath: [CoreChannel.ID]
    @State private var showVoicePanel = false
    @State private var composerState = ComposerState()
    @State private var typingService = CoreTypingService()
    @State private var showChannelSearch = false
    @State private var channelSearchText = ""
    @State private var channelSearchHits: [CoreMessage] = []
    @State private var isSearchingInChannel = false
    @State private var didSearchInChannel = false
    @State private var highlightedMessageId: String?
    @State private var pendingJumpId: String?
    @State private var selectedMessage: CoreMessage?
    @State private var reportTarget: CoreMessage?
    @State private var blockTarget: CoreMessage?
    @State private var toolsMessage: CoreMessage?
    @State private var showTools = false
    @AppStorage("zia.compact") private var compact = false
    @State private var threadRoot: CoreMessage?
    @State private var messageToForward: CoreMessage?
    @State private var messageInfoTarget: CoreMessage?
    @State private var showThreadsOverview = false
    @State private var showChannelDetails = false
    @State private var errorBanner: String?
    @State private var errorBannerTask: Task<Void, Never>?
    private let threadReads = ThreadReadTracker.shared
    @FocusState private var isComposerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scroll = ChatScrollState()

    var messages: [CoreMessage] {
        store.visible(store.messages[channel.conversationId ?? ""] ?? [])
    }

    private var threadSummaries: [CoreThreadSummary] {
        store.channelThreads[channel.conversationId ?? ""] ?? []
    }

    private var unreadThreadCount: Int {
        threadSummaries.filter {
            threadReads.isUnread($0, currentUserId: store.configuration.userId)
        }.count
    }

    private var unreadThreadIds: Set<String> {
        let userId = store.configuration.userId
        return Set(threadSummaries.lazy.filter { threadReads.isUnread($0, currentUserId: userId) }.map(\.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            if let errorBanner {
                errorBannerView(errorBanner)
            }

            if let latestPin {
                pinnedMessageBar(latestPin)
            }

            if showChannelSearch {
                channelSearchBar
            }

            if showVoicePanel {
                voicePanel
            }

            if unreadThreadCount > 0 {
                unreadThreadsBanner
            }

            if channel.conversationId == nil {
                missingConversationView
            } else {
                messagesArea
            }

            typingIndicatorBar
            composer
        }
        .toolbar(.hidden, for: .navigationBar)
        // La barra de navegación oculta desactiva el swipe-back nativo;
        // este helper lo vuelve a habilitar.
        .background(InteractivePopGestureEnabler())
        .background(ZenitBrand.ground)
        .overlay {
            if let selectedMessage {
                MessageActionOverlay(
                    message: selectedMessage,
                    isMine: selectedMessage.userId == store.configuration.userId,
                    isPinned: store.isPinned(selectedMessage),
                    onDismiss: { self.selectedMessage = nil },
                    onTools: { self.selectedMessage = nil; toolsMessage = selectedMessage },
                    onReply: {
                        composerState.replyTarget = selectedMessage
                        isComposerFocused = true
                        self.selectedMessage = nil
                    },
                    onEdit: {
                        composerState.editTarget = selectedMessage
                        composerState.replyTarget = nil
                        composerState.draft = selectedMessage.content
                        isComposerFocused = true
                        self.selectedMessage = nil
                    },
                    onDelete: {
                        let target = selectedMessage
                        self.selectedMessage = nil
                        if target.localState != nil {
                            store.discardFailed(messageId: target.id)
                        } else {
                            Task { await store.deleteMessage(target) }
                        }
                    },
                    onForward: {
                        messageToForward = selectedMessage
                        self.selectedMessage = nil
                    },
                    onCopy: {
                        UIPasteboard.general.string = selectedMessage.content
                        self.selectedMessage = nil
                    },
                    onThread: {
                        threadRoot = selectedMessage
                        self.selectedMessage = nil
                    },
                    onTogglePin: {
                        let target = selectedMessage
                        self.selectedMessage = nil
                        Haptics.snap()
                        Task { await store.togglePin(target) }
                    },
                    onInfo: {
                        messageInfoTarget = selectedMessage
                        self.selectedMessage = nil
                    },
                    onSaveSticker: selectedMessage.stickerReferences.isEmpty &&
                        selectedMessage.attachments?.first(where: { $0.isImage }) == nil ? nil : {
                        let sticker = selectedMessage.stickerReferences.first
                        let attachment = selectedMessage.attachments?.first(where: { $0.isImage })
                        self.selectedMessage = nil
                        if let sticker {
                            Task { _ = await store.saveSticker(name: sticker.name, from: sticker.url) }
                        } else if let attachment {
                            Task { _ = await store.saveStickerFromAttachment(attachment) }
                        }
                    },
                    onReport: {
                        reportTarget = selectedMessage
                        self.selectedMessage = nil
                    },
                    onBlock: {
                        blockTarget = selectedMessage
                        self.selectedMessage = nil
                    },
                    onReact: { emoji in
                        self.selectedMessage = nil
                        Task { await store.react(to: selectedMessage, emoji: emoji) }
                    }
                )
                .transition(.opacity)
                .zIndex(20)
            }
        }
        .sheet(isPresented: $showTools) {
            ZiaActivity(store: store, channel: channel, composer: composerState) { id in
                if id != channel.id { store.selectedChannelId = id; navigationPath = [id] }
            }
        }
        .sheet(item: $toolsMessage) { message in
            ZiaActivity(store: store, channel: channel, source: message)
        }
        .sheet(item: $threadRoot) { message in
            ThreadView(store: store, channel: channel, root: message)
        }
        .sheet(item: $messageToForward) { message in
            ForwardMessageView(store: store, message: message)
        }
        .moderationActions(store: store, reportTarget: $reportTarget, blockTarget: $blockTarget)
        .sheet(item: $messageInfoTarget) { message in
            MessageReadsView(store: store, channel: channel, message: message)
        }
        .sheet(isPresented: $showThreadsOverview) {
            ChannelThreadsView(store: store, channel: channel)
        }
        .sheet(isPresented: $showChannelDetails) {
            ChannelDetailsSheet(store: store, channel: channel) { messageId in
                pendingJumpId = messageId
            }
        }
        .composerDraftPersistence(
            store: store,
            key: channel.conversationId,
            state: composerState,
            replyCandidates: messages
        )
        .task(id: channel.conversationId) {
            guard let conversationId = channel.conversationId else { return }
            await store.loadConversationReads(for: channel)
            await typingService.connect(conversationId: conversationId, configuration: store.configuration)
        }
        .onAppear {
            store.setVisibleConversation(channel.conversationId)
        }
        .onDisappear {
            store.clearVisibleConversation(channel.conversationId)
            Task { await typingService.disconnect() }
        }
        .onChange(of: store.lastError) { _, newValue in
            guard let newValue, !newValue.isEmpty else { return }
            showErrorBanner(newValue)
        }
    }

    private func showErrorBanner(_ text: String) {
        errorBannerTask?.cancel()
        withAnimation(.snappy) { errorBanner = text }
        errorBannerTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { errorBanner = nil }
        }
    }

    private func errorBannerView(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            Button {
                errorBannerTask?.cancel()
                withAnimation(.snappy) { errorBanner = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cerrar aviso")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var isConnectedToChannelVoice: Bool {
        voiceStore.connectedChannel?.id == channel.id && voiceStore.isConnected
    }

    // MARK: - Secciones del body (separadas para ayudar al type-checker)

    private var topBar: some View {
        ChatTopBar(
            channel: channel,
            unreadThreads: unreadThreadCount,
            voiceActive: isConnectedToChannelVoice,
            onBack: { dismiss() },
            onShowDetails: { showChannelDetails = true },
            onTools: { showTools = true },
            onShowThreads: channel.conversationId == nil ? nil : { showThreadsOverview = true },
            // Los DMs no tienen fila en core_channels, así que no tienen sala de voz.
            onToggleVoice: channel.isDirectMessage ? nil : { withAnimation(.snappy) { showVoicePanel.toggle() } },
            onToggleSearch: {
                withAnimation(.snappy) {
                    showChannelSearch.toggle()
                    if !showChannelSearch { resetChannelSearch() }
                }
            }
        )
    }

    private var latestPin: CoreMessagePin? {
        store.messagePins[channel.conversationId ?? ""]?.first
    }

    private func pinnedMessageBar(_ pin: CoreMessagePin) -> some View {
        let pinnedMessage = messages.first(where: { $0.id == pin.messageId })
        let pinCount = store.messagePins[pin.conversationId]?.count ?? 1

        return Button {
            pendingJumpId = pin.messageId
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "pin.fill")
                    .foregroundStyle(ZenitBrand.accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text(pinCount == 1 ? "Mensaje anclado" : "\(pinCount) mensajes anclados")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ZenitBrand.accent)
                    Text(pinnedMessage?.content.isEmpty == false ? pinnedMessage?.content ?? "" : "Toca para ver el mensaje")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(ZenitBrand.surface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var voicePanel: some View {
        ChannelVoiceCard(
            voiceStore: voiceStore,
            channel: channel,
            onJoin: { Task { await joinChannelVoice() } }
        )
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var missingConversationView: some View {
        ContentUnavailableView(
            "No conversation",
            systemImage: "exclamationmark.bubble",
            description: Text("This channel does not have a Core conversation attached.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unreadThreadsBanner: some View {
        Button {
            showThreadsOverview = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .foregroundStyle(ZenitBrand.onOrange)
                    .frame(width: 30, height: 30)
                    .background(ZenitBrand.orange)
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(unreadThreadCount == 1 ? "Hay respuestas nuevas en un hilo" : "Hay respuestas nuevas en \(unreadThreadCount) threads")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Si no ves mensajes nuevos aquí, están dentro de hilos.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
                Text("Ver")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ZenitBrand.accent)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(ZenitBrand.surface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var messagesArea: some View {
        messagesScroll
            .modifier(ChatScrollBehavior(
                scroll: $scroll,
                conversationId: channel.conversationId ?? channel.id,
                messages: messages,
                currentUserId: store.configuration.userId
            ))
            .overlay(alignment: .bottomTrailing) {
                if scroll.unseenCount > 0 {
                    newMessagesPill
                }
            }
            .animation(.snappy, value: scroll.unseenCount > 0)
            .onChange(of: pendingJumpId) { _, target in
                guard let target else { return }
                Task { await jumpToMessage(target) }
            }
            .task(id: channel.id) {
                await store.open(channel)
                async let pinsLoad: Void = store.loadMessagePins(for: channel)
                async let pollsLoad: Void = store.loadPolls(for: channel)
                async let threadsLoad: Void = store.loadChannelThreads(for: channel)
                _ = await (pinsLoad, pollsLoad, threadsLoad)
            }
    }

    private var messagesScroll: some View {
        let list = messages
        let conversationId = channel.conversationId ?? ""
        let calendar = Calendar.current
        let rows = list.indices.map { index in
            let message = list[index]
            let previous = index == list.startIndex ? nil : list[index - 1]
            return MessageRowModel(
                message: message,
                showAuthorInfo: previous.map {
                    $0.userId != message.userId
                        || message.createdAt.timeIntervalSince($0.createdAt) > MessageRowModel.groupingWindow
                } ?? true,
                showsDayBoundary: previous.map { !calendar.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true,
                showsNewMessagesDivider: message.id == store.newMessagesDividerId[conversationId]
            )
        }
        let context = MessageListContext(
            currentUserId: store.configuration.userId,
            members: store.members(for: channel),
            reads: store.conversationReads[conversationId] ?? [:],
            unreadThreadIds: unreadThreadIds,
            pinnedMessageIds: Set((store.messagePins[conversationId] ?? []).map(\.messageId)),
            oldestMessageId: list.first?.id
        )
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    messageRow(row, context: context)
                }

                if store.isLoadingMessages[conversationId] == true {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding()
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .contentShape(Rectangle())
        .onTapGesture {
            isComposerFocused = false
        }
        // Fuera del flujo para que aparecer/desaparecer no mueva las filas.
        .overlay(alignment: .top) {
            let isLoadingOlder = store.isLoadingOlderMessages[conversationId] == true
            ProgressView()
                .padding(8)
                .background(.thinMaterial, in: Capsule())
                .padding(.top, 8)
                .opacity(isLoadingOlder ? 1 : 0)
                .animation(.easeInOut(duration: 0.2), value: isLoadingOlder)
        }
        .overlay {
            if list.isEmpty && store.isLoadingMessages[conversationId] != true {
                ContentUnavailableView(
                    "No messages yet",
                    systemImage: "bubble.left",
                    description: Text(store.lastError ?? "Start the conversation in this channel.")
                )
            }
        }
    }

    private func messageRow(_ row: MessageRowModel, context: MessageListContext) -> some View {
        let message = row.message
        let isMine = message.userId == context.currentUserId
        let rowBackground: Color = message.id == highlightedMessageId ? ZenitBrand.accentSoft : Color.clear

        let isOldest = message.id == context.oldestMessageId
        return VStack(alignment: .leading, spacing: 0) {
            if row.showsDayBoundary {
                DaySeparator(date: message.createdAt)
            }
            if row.showsNewMessagesDivider {
                newMessagesDivider
            }
            messageBubble(message, isMine: isMine, showAuthorInfo: row.showAuthorInfo, context: context)
                .padding(.horizontal, 6)
                .padding(.vertical, row.showAuthorInfo ? (compact ? 2 : 6) : 1)
                .background(rowBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .id(message.id)
        .onAppear {
            guard isOldest else { return }
            requestOlderPage()
        }
    }

    /// Pide la página anterior. `scrollPosition` conserva la fila
    /// superior visible cuando las filas nuevas se insertan por encima, pero
    /// solo con el scroll quieto (un arrastre en curso impone su propio
    /// desplazamiento), así que la página se aplica al soltar.
    private func requestOlderPage() {
        guard let conversationId = channel.conversationId,
              store.hasOlderMessages[conversationId] != false,
              store.isLoadingOlderMessages[conversationId] != true else { return }
        Task {
            await store.loadOlderMessages(in: channel) {
                await waitForScrollIdle()
            }
        }
    }

    private func waitForScrollIdle() async {
        let deadline = ContinuousClock.now + .seconds(4)
        while scroll.phase != .idle, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private var newMessagesDivider: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(ZenitBrand.orange.opacity(0.65))
                .frame(height: 1)
            Text("Nuevos mensajes")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ZenitBrand.accent)
            Rectangle()
                .fill(ZenitBrand.orange.opacity(0.65))
                .frame(height: 1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .accessibilityAddTraits(.isHeader)
    }

    private func messageBubble(
        _ message: CoreMessage,
        isMine: Bool,
        showAuthorInfo: Bool,
        context: MessageListContext
    ) -> some View {
        MessageBubble(
            message: message,
            isMine: isMine,
            showAuthorInfo: showAuthorInfo,
            mentionableUsers: context.members,
            currentUserName: store.configuration.displayName,
            poll: store.polls[message.id],
            hasUnreadThread: context.unreadThreadIds.contains(message.id),
            isPinned: context.pinnedMessageIds.contains(message.id),
            receipt: isMine && message.localState == nil
                ? MessageReceipt.compute(message: message, members: context.members, reads: context.reads)
                : nil,
            currentUserId: context.currentUserId,
            onVote: { optionId in
                if let poll = store.polls[message.id] {
                    Task { await store.votePoll(poll, optionId: optionId) }
                }
            },
            onReply: {
                composerState.replyTarget = message
                isComposerFocused = true
            },
            onLongPress: { selectedMessage = message },
            onThread: { threadRoot = message },
            onMentionTap: { user in
                Task { await openDirectMessage(with: user) }
            },
            onReact: { emoji in
                Task { await store.react(to: message, emoji: emoji) }
            },
            onRetry: {
                Task { await store.retrySend(messageId: message.id) }
            }
        )
        .equatable()
    }

    private var newMessagesPill: some View {
        let unseenCount = scroll.unseenCount
        return Button {
            Haptics.tap()
            withAnimation(reduceMotion ? nil : .snappy) { scroll.showLatest() }
        } label: {
            HStack(spacing: 6) {
                Text(unseenCount == 1 ? "1 nuevo" : "\(unseenCount) nuevos")
                    .font(.caption.weight(.semibold))
                Image(systemName: "arrow.down")
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(ZenitBrand.onOrange)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ZenitBrand.orange)
            .clipShape(Capsule())
            .shadow(color: ZenitBrand.shadow(0.18), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 14)
        .padding(.bottom, 12)
        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
        .accessibilityLabel("\(unseenCount) mensajes nuevos, ir al final")
    }

    @ViewBuilder
    private var typingIndicatorBar: some View {
        if let typingLabel = typingService.typingLabel {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(typingLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .background(ZenitBrand.surface)
            .transition(.opacity)
        }
    }

    private var composer: some View {
        ComposerView(
            store: store,
            channel: channel,
            state: composerState,
            mentionableUsers: store.members(for: channel),
            isFocused: $isComposerFocused,
            onTypingChange: { isTyping in
                if isTyping {
                    typingService.userIsTyping(configuration: store.configuration)
                } else {
                    typingService.userStoppedTyping(configuration: store.configuration)
                }
            },
            onSend: handleSend
        )
    }

    private func handleSend(
        _ text: String,
        attachments: [CorePendingAttachment],
        replyTo quoted: CoreMessage?,
        editing: CoreMessage?
    ) {
        Haptics.tap()
        Task {
            if let editing {
                if await !store.editMessage(editing, newContent: text),
                   composerState.draft.isEmpty, composerState.editTarget == nil {
                    composerState.editTarget = editing
                    composerState.draft = text
                }
            } else {
                await store.send(
                    text,
                    attachments: attachments,
                    in: channel,
                    replyTo: quoted
                )
            }
        }
    }

    // MARK: - Búsqueda dentro del canal

    private var channelSearchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Buscar en este canal", text: $channelSearchText)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit { performInChannelSearch() }
                if isSearchingInChannel {
                    ProgressView().controlSize(.small)
                }
                Button {
                    withAnimation(.snappy) {
                        showChannelSearch = false
                        resetChannelSearch()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Cerrar búsqueda")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !channelSearchHits.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(channelSearchHits) { hit in
                            Button {
                                pendingJumpId = hit.id
                                withAnimation(.snappy) { showChannelSearch = false }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(hit.authorName)
                                            .font(.caption.weight(.semibold))
                                        Spacer()
                                        Text(CoreFormat.conversationTime(hit.createdAt))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(CoreChannelSearchHit.snippet(from: hit.content, keyword: channelSearchText))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .frame(maxHeight: 230)
            } else if didSearchInChannel, !isSearchingInChannel {
                Text("Sin resultados en este canal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
        }
        .background(ZenitBrand.surface)
        .overlay(alignment: .bottom) { Divider() }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func performInChannelSearch() {
        let keyword = channelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        isSearchingInChannel = true
        didSearchInChannel = false
        Task {
            var hits = await store.searchMessages(in: channel, keyword: keyword)
            if hits.isEmpty {
                // Los DMs no tienen channel_id: busca en lo cargado localmente.
                hits = messages.filter { $0.content.localizedCaseInsensitiveContains(keyword) }.reversed()
            }
            channelSearchHits = hits
            isSearchingInChannel = false
            didSearchInChannel = true
        }
    }

    private func resetChannelSearch() {
        channelSearchText = ""
        channelSearchHits = []
        didSearchInChannel = false
        isSearchingInChannel = false
    }

    /// Carga páginas antiguas hasta encontrar el mensaje y salta a él resaltándolo.
    private func jumpToMessage(_ messageId: String) async {
        guard let conversationId = channel.conversationId else {
            pendingJumpId = nil
            return
        }
        var attempts = 0
        while !messages.contains(where: { $0.id == messageId }),
              store.hasOlderMessages[conversationId] != false,
              attempts < 20 {
            await store.loadOlderMessages(in: channel)
            attempts += 1
        }
        pendingJumpId = nil
        guard messages.contains(where: { $0.id == messageId }) else {
            store.lastError = "El mensaje es muy antiguo para cargarlo aquí."
            return
        }
        highlightedMessageId = messageId
        withAnimation(.snappy) {
            scroll.reveal(messageId)
        }
        try? await Task.sleep(for: .seconds(2.5))
        if highlightedMessageId == messageId {
            withAnimation { highlightedMessageId = nil }
        }
    }

    private func joinChannelVoice() async {
        do {
            let configuration = try await store.ensureFreshSession()
            await voiceStore.join(channel: channel, configuration: configuration)
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private func openDirectMessage(with user: CoreUserLite) async {
        guard user.id != store.configuration.userId,
              let directChannel = await store.startDirectMessage(with: user) else {
            return
        }
        store.selectedChannelId = directChannel.id
        navigationPath = [directChannel.id]
    }
}

// Tarjeta "Voz del canal": réplica de la web (CoreWorkspace.tsx → "Voz del canal").
// Todo canal de texto tiene una sala de voz siempre disponible; el room lo deriva
// el backend con la misma fórmula que la web (core-voice-{empresaId}-{channelId}).
private struct ChannelVoiceCard: View {
    let voiceStore: CoreVoiceRoomStore
    let channel: CoreChannel
    let onJoin: () -> Void


    private var isConnectedHere: Bool {
        voiceStore.connectedChannel?.id == channel.id && voiceStore.isConnected
    }

    private var isJoining: Bool {
        voiceStore.connectionState == .requestingAccess || voiceStore.connectionState == .connecting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.subheadline)
                    .foregroundStyle(ZenitBrand.accent)
                    .frame(width: 36, height: 36)
                    .background(ZenitBrand.surface)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text("Voz de #\(channel.displayName)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(isConnectedHere ? "Conectado ahora." : "Siempre disponible para este canal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if isConnectedHere {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Dentro ahora")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(voiceStore.participants) { participant in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(participant.isSpeaking ? Color.green : ZenitBrand.accent)
                                .frame(width: 8, height: 8)
                            Text(participant.name)
                                .font(.caption)
                                .lineLimit(1)
                            if participant.isLocal {
                                Text("Tú")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if participant.isMuted {
                                Image(systemName: "mic.slash.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ZenitBrand.surface.opacity(0.7))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 8) {
                    Button {
                        Task { await voiceStore.toggleMute() }
                    } label: {
                        Label(
                            voiceStore.isMuted ? "Activar mic" : "Silenciar",
                            systemImage: voiceStore.isMuted ? "mic.slash.fill" : "mic.fill"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        voiceStore.toggleSpeaker()
                    } label: {
                        Label(
                            "Altavoz",
                            systemImage: voiceStore.isSpeakerEnabled ? "speaker.wave.2.fill" : "speaker.fill"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button {
                        Task { await voiceStore.leave() }
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                }

                VoiceScreenShareDock(voiceStore: voiceStore)
            } else {
                if let other = voiceStore.connectedChannel, voiceStore.isConnected {
                    Text("Estás conectado a la voz de #\(other.displayName). Al entrar aquí saldrás de esa sala.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(action: onJoin) {
                    HStack(spacing: 6) {
                        if isJoining {
                            ProgressView()
                                .controlSize(.small)
                                .tint(ZenitBrand.onOrange)
                        } else {
                            Image(systemName: "mic.fill")
                        }
                        Text(isJoining ? "Conectando…" : "Entrar y hablar")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(ZenitBrand.orange)
                .foregroundStyle(ZenitBrand.onOrange)
                .disabled(isJoining)
            }

            if let error = voiceStore.lastError, !isConnectedHere, !isJoining {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(isConnectedHere ? ZenitBrand.accentSoft : ZenitBrand.surfaceMuted)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(isConnectedHere ? ZenitBrand.accent.opacity(0.4) : ZenitBrand.hairline, lineWidth: 1)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

/// Reactiva el gesto interactivo de "deslizar desde el borde para regresar"
/// cuando la barra de navegación está oculta (UIKit lo desactiva por defecto).
struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        Controller()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enablePopGesture()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enablePopGesture()
        }

        private func enablePopGesture() {
            guard let gesture = navigationController?.interactivePopGestureRecognizer else { return }
            gesture.delegate = self
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }
    }
}

private struct ChatTopBar: View {
    let channel: CoreChannel
    var unreadThreads: Int = 0
    var voiceActive: Bool = false
    let onBack: () -> Void
    let onShowDetails: () -> Void
    let onTools: () -> Void
    var onShowThreads: (() -> Void)? = nil
    var onToggleVoice: (() -> Void)? = nil
    var onToggleSearch: (() -> Void)? = nil

    private static let controlSize: CGFloat = 44

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.title3.weight(.semibold))
                    .frame(width: Self.controlSize, height: Self.controlSize)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel("Atrás")

            Button(action: onShowDetails) {
                HStack(spacing: 8) {
                    ChannelLogoView(channel: channel, size: 32)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(channel.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(
                            channel.isDirectMessage
                                ? "Mensaje directo"
                                : (channel.visibility == .private ? "Canal privado" : "Canal")
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: Self.controlSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(channel.isDirectMessage ? "Detalles de la conversación" : "Detalles del canal")

            Spacer(minLength: 0)

            Button(action:onTools) {
                Image(systemName:"tray.full").frame(width:44, height:44)
            }.accessibilityLabel("Herramientas de Zia")
            if let onShowThreads {
                Button(action: onShowThreads) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.body.weight(.semibold))
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .overlay(alignment: .topTrailing) {
                            if unreadThreads > 0 {
                                Text(CoreFormat.badgeCount(unreadThreads))
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(ZenitBrand.onOrange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(ZenitBrand.orange)
                                    .clipShape(Capsule())
                                    .offset(x: -2, y: 6)
                            }
                        }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel(
                    unreadThreads > 0 ? "Ver threads del canal, \(unreadThreads) sin leer" : "Ver threads del canal"
                )
            }

            if let onToggleSearch {
                Button(action: onToggleSearch) {
                    Image(systemName: "magnifyingglass")
                        .font(.body.weight(.semibold))
                        .frame(width: Self.controlSize, height: Self.controlSize)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel("Buscar en el canal")
            }

            if let onToggleVoice {
                Button(action: onToggleVoice) {
                    Image(systemName: voiceActive ? "speaker.wave.2.fill" : "speaker.wave.2")
                        .font(.title3.weight(.semibold))
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .overlay(alignment: .topTrailing) {
                            if voiceActive {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 9, height: 9)
                                    .offset(x: -7, y: 9)
                            }
                        }
                }
                .buttonStyle(.plain)
                .foregroundStyle(voiceActive ? ZenitBrand.accent : .primary)
                .accessibilityLabel(voiceActive ? "Voz del canal, conectado" : "Voz del canal")
            }

        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(ZenitBrand.surface)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

private struct VoiceChannelView: View {
    let store: CoreChannelsStore
    let voiceStore: CoreVoiceRoomStore
    let channel: CoreChannel

    var body: some View {
        VStack(spacing: 0) {
            VoiceChannelHeader(channel: channel)

            Group {
                if voiceStore.connectedChannel?.id == channel.id, voiceStore.isConnected {
                    VStack(spacing: 0) {
                        VoiceScreenShareDock(voiceStore: voiceStore)
                            .padding(.horizontal)
                            .padding(.top, 10)
                        participantList
                    }
                } else if voiceStore.connectionState == .requestingAccess ||
                            voiceStore.connectionState == .connecting {
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text(voiceStore.connectionState == .requestingAccess
                             ? "Requesting microphone access"
                             : "Connecting to voice")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("Voice unavailable", systemImage: "waveform.slash")
                    } description: {
                        Text(voiceStore.lastError ?? "Join this channel to start talking.")
                    } actions: {
                        Button("Try Again") {
                            Task { await joinVoiceChannel() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ZenitBrand.orange)
                        .foregroundStyle(ZenitBrand.onOrange)
                    }
                }
            }

            if voiceStore.connectedChannel?.id == channel.id, voiceStore.isConnected {
                VoiceControls(voiceStore: voiceStore)
            }
        }
        .navigationTitle(channel.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: channel.id) {
            await joinVoiceChannel()
        }
    }

    private func joinVoiceChannel() async {
        do {
            let configuration = try await store.ensureFreshSession()
            await voiceStore.join(channel: channel, configuration: configuration)
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private var participantList: some View {
        List {
            Section {
                ForEach(voiceStore.participants) { participant in
                    VoiceParticipantRow(participant: participant)
                }
            } header: {
                Text("\(voiceStore.participants.count) connected")
            }
        }
        .listStyle(.plain)
        .overlay {
            if voiceStore.participants.isEmpty {
                ProgressView("Loading participants")
            }
        }
    }
}

// Réplica del dock de pantalla compartida de la web ("Pantalla de {nombre}"):
// visible solo cuando alguien comparte; tocar abre la vista completa.
private struct VoiceScreenShareDock: View {
    let voiceStore: CoreVoiceRoomStore
    @State private var showFullScreen = false

    var body: some View {
        if voiceStore.isScreenSharing {
            VStack(spacing: 0) {
                HStack {
                    Text("Pantalla de \(voiceStore.screenShareOwnerName ?? "participante")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(red: 0.11, green: 0.11, blue: 0.11))

                VoiceScreenShareView(voiceStore: voiceStore)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(Color.black)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .onTapGesture { showFullScreen = true }
            .accessibilityLabel("Abrir pantalla compartida")
            .fullScreenCover(isPresented: $showFullScreen) {
                VoiceScreenShareFullScreenView(voiceStore: voiceStore)
                    .restoresWindowSafeArea()
            }
        }
    }
}

private struct VoiceScreenShareFullScreenView: View {
    @Environment(\.dismiss) private var dismiss
    let voiceStore: CoreVoiceRoomStore

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            VoiceScreenShareView(voiceStore: voiceStore)
                .ignoresSafeArea(edges: .bottom)

            HStack {
                Text("Pantalla de \(voiceStore.screenShareOwnerName ?? "participante")")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .accessibilityLabel("Cerrar")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .onChange(of: voiceStore.isScreenSharing) { _, sharing in
            if !sharing { dismiss() }
        }
    }
}

private struct VoiceChannelHeader: View {
    let channel: CoreChannel

    var body: some View {
        HStack(spacing: 10) {
            ChannelLogoView(channel: channel, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.displayName)
                    .font(.subheadline.weight(.semibold))
                Text("Canal de voz")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(ZenitBrand.surface)
    }
}

private struct VoiceParticipantRow: View {
    let participant: CoreVoiceParticipant

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                Text(initials)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.accentColor)
            }
            .overlay {
                Circle()
                    .stroke(participant.isSpeaking ? Color.green : Color.clear, lineWidth: 3)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(participant.name)
                        .font(.body.weight(.semibold))
                    if participant.isLocal {
                        Text("You")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                Text(participant.isSpeaking ? "Speaking" : "Connected")
                    .font(.caption)
                    .foregroundStyle(participant.isSpeaking ? Color.green : .secondary)
            }

            Spacer()

            Image(systemName: participant.isMuted ? "mic.slash.fill" : "mic.fill")
                .foregroundStyle(participant.isMuted ? .secondary : Color.green)
                .frame(width: 28, height: 28)
                .accessibilityLabel(participant.isMuted ? "Muted" : "Microphone on")
        }
        .padding(.vertical, 4)
    }

    private var initials: String {
        let parts = participant.name.split(separator: " ").prefix(2)
        let value = parts.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "?" : value.uppercased()
    }
}

private struct VoiceControls: View {
    let voiceStore: CoreVoiceRoomStore

    var body: some View {
        HStack(spacing: 24) {
            VoiceControlButton(
                title: voiceStore.isMuted ? "Unmute" : "Mute",
                systemImage: voiceStore.isMuted ? "mic.slash.fill" : "mic.fill",
                isActive: voiceStore.isMuted
            ) {
                Task { await voiceStore.toggleMute() }
            }

            VoiceControlButton(
                title: "Speaker",
                systemImage: voiceStore.isSpeakerEnabled ? "speaker.wave.2.fill" : "speaker.fill",
                isActive: voiceStore.isSpeakerEnabled
            ) {
                voiceStore.toggleSpeaker()
            }

            VoiceControlButton(
                title: "Leave",
                systemImage: "phone.down.fill",
                color: .red,
                isActive: true
            ) {
                Task { await voiceStore.leave() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
        .padding(.vertical, 14)
        .background(.bar)
    }
}

private struct VoiceControlButton: View {
    let title: String
    let systemImage: String
    var color: Color = ZenitBrand.voiceFill
    var isActive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .frame(width: 48, height: 48)
                    .background(isActive ? color : Color(.tertiarySystemFill))
                    .foregroundStyle(isActive ? .white : .primary)
                    .clipShape(Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
            .frame(width: 68)
        }
        .buttonStyle(.plain)
    }
}

private struct ConnectedVoiceBar: View {
    let voiceStore: CoreVoiceRoomStore
    let channel: CoreChannel
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    ChannelLogoView(channel: channel, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.displayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                Task { await voiceStore.toggleMute() }
            } label: {
                Image(systemName: voiceStore.isMuted ? "mic.slash.fill" : "mic.fill")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(voiceStore.isMuted ? "Activar micrófono" : "Silenciar micrófono")

            Button(role: .destructive) {
                Task { await voiceStore.leave() }
            } label: {
                Image(systemName: "phone.down.fill")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Salir del canal de voz")
        }
        .padding(.horizontal)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var statusText: String {
        switch voiceStore.connectionState {
        case .reconnecting:
            return "Reconnecting"
        case .connected:
            return "\(voiceStore.participants.count) connected"
        default:
            return "Canal de voz"
        }
    }
}

private struct MessageStickerReference: Identifiable, Hashable {
    let name: String
    let url: URL

    var id: String { "\(name)|\(url.absoluteString)" }
}

private extension String {
    static let stickerReferenceRegex = try! NSRegularExpression(
        pattern: #"\[sticker:([^\]]+)\]\s+(https?://\S+)"#
    )

    var stickerReferences: [MessageStickerReference] {
        parseStickers().refs
    }

    /// Una sola pasada del regex: devuelve los stickers y el texto sin sus marcas.
    func parseStickers() -> (text: String, refs: [MessageStickerReference]) {
        let fullRange = NSRange(startIndex..<endIndex, in: self)
        let matches = Self.stickerReferenceRegex.matches(in: self, range: fullRange)
        guard !matches.isEmpty else {
            return (trimmingCharacters(in: .whitespacesAndNewlines), [])
        }
        let refs = matches.compactMap { match -> MessageStickerReference? in
            guard
                let nameRange = Range(match.range(at: 1), in: self),
                let urlRange = Range(match.range(at: 2), in: self),
                let url = URL(string: String(self[urlRange]))
            else {
                return nil
            }

            return MessageStickerReference(
                name: String(self[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines),
                url: url
            )
        }
        let stripped = NSMutableString(string: self)
        for match in matches.reversed() {
            stripped.replaceCharacters(in: match.range, with: "")
        }
        return ((stripped as String).trimmingCharacters(in: .whitespacesAndNewlines), refs)
    }
}

private extension CoreMessage {
    var stickerReferences: [MessageStickerReference] {
        content.stickerReferences
    }
}

private struct StickerMessageView: View {
    let stickers: [MessageStickerReference]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(stickers) { sticker in
                AnimatedImageView(url: sticker.url, contentMode: .scaleAspectFit, targetSize: CGSize(width: 170, height: 170))
                .frame(width: 170, height: 170)
                .contentShape(Rectangle())
                .accessibilityLabel("Sticker \(sticker.name)")
            }
        }
    }
}

private struct MessageBubble: View {
    let message: CoreMessage
    let isMine: Bool
    let showAuthorInfo: Bool
    let mentionableUsers: [CoreUserLite]
    let currentUserName: String
    var poll: CorePoll? = nil
    var hasUnreadThread: Bool = false
    var isPinned: Bool = false
    var receipt: MessageReceipt? = nil
    var currentUserId: String = ""
    var onVote: (String) -> Void = { _ in }
    let onReply: () -> Void
    let onLongPress: () -> Void
    let onThread: () -> Void
    let onMentionTap: (CoreUserLite) -> Void
    let onReact: (String) -> Void
    var onRetry: () -> Void = {}
    // Derivados del mensaje una sola vez (regex de stickers y detector de
    // enlaces) en vez de en cada evaluación del body.
    private let isVoiceNoteOnly: Bool
    private let textContent: String
    private let stickers: [MessageStickerReference]
    private let linkURL: URL?

    init(
        message: CoreMessage,
        isMine: Bool,
        showAuthorInfo: Bool,
        mentionableUsers: [CoreUserLite],
        currentUserName: String,
        poll: CorePoll? = nil,
        hasUnreadThread: Bool = false,
        isPinned: Bool = false,
        receipt: MessageReceipt? = nil,
        currentUserId: String = "",
        onVote: @escaping (String) -> Void = { _ in },
        onReply: @escaping () -> Void,
        onLongPress: @escaping () -> Void,
        onThread: @escaping () -> Void,
        onMentionTap: @escaping (CoreUserLite) -> Void,
        onReact: @escaping (String) -> Void,
        onRetry: @escaping () -> Void = {}
    ) {
        self.message = message
        self.isMine = isMine
        self.showAuthorInfo = showAuthorInfo
        self.mentionableUsers = mentionableUsers
        self.currentUserName = currentUserName
        self.poll = poll
        self.hasUnreadThread = hasUnreadThread
        self.isPinned = isPinned
        self.receipt = receipt
        self.currentUserId = currentUserId
        self.onVote = onVote
        self.onReply = onReply
        self.onLongPress = onLongPress
        self.onThread = onThread
        self.onMentionTap = onMentionTap
        self.onReact = onReact
        self.onRetry = onRetry
        let isVoiceNoteOnly = message.content == "Nota de voz"
            && (message.attachments?.contains { $0.isAudio } ?? false)
        let (textContent, stickers) = message.content.parseStickers()
        self.isVoiceNoteOnly = isVoiceNoteOnly
        self.textContent = textContent
        self.stickers = stickers
        self.linkURL = isVoiceNoteOnly ? nil : textContent.firstDetectedURL
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if isMine {
                Spacer(minLength: 52)
            } else {
                // Se mantiene en el árbol (en vez de alternar con Color.clear)
                // para que la fila no vuelva a pedir el avatar al agruparse.
                AvatarView(name: message.authorName, avatarURL: message.author?.avatarURL)
                    .opacity(showAuthorInfo ? 1 : 0)
                    .accessibilityHidden(!showAuthorInfo)
            }

            VStack(alignment: isMine ? .trailing : .leading, spacing: 5) {
                if !isMine, showAuthorInfo {
                    Text(message.authorName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(authorColor)
                }

                if let quote = message.metadata?.replyTo {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Respondiendo a \(quote.displayAuthor)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ZenitBrand.accent)
                        Text(quote.preview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ZenitBrand.surface.opacity(0.75))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(ZenitBrand.accent)
                            .frame(width: 3)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if let parent = message.parent {
                    Text("Replying to \(parent.authorName): \(parent.content)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                }

                if message.metadata?.isCommandCard == true {
                    CommandCardView(message: message)
                } else if !textContent.isEmpty, !isVoiceNoteOnly {
                    EmojiAwareText(
                        textContent,
                        font: .body,
                        color: .primary,
                        mentionableUsers: mentionableUsers,
                        currentUserName: currentUserName,
                        onMentionTap: onMentionTap
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(isMine ? ZenitBrand.bubbleMine : ZenitBrand.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        if !isMine {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(ZenitBrand.hairline, lineWidth: 1)
                        }
                    }
                    .shadow(color: ZenitBrand.shadow(isMine ? 0.03 : 0.06), radius: 1, y: 1)
                }

                if !stickers.isEmpty {
                    StickerMessageView(stickers: stickers)
                }

                if let linkURL {
                    LinkPreviewCard(url: linkURL)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    AttachmentStrip(attachments: attachments)
                        .overlay {
                            if message.localState == .sending {
                                ProgressView()
                                    .padding(10)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                        }
                }

                if let poll {
                    PollVotingView(poll: poll, onVote: onVote)
                }

                HStack(spacing: 6) {
                    if let reactions = message.reactions, !reactions.isEmpty {
                        ForEach(reactions.groupedByEmoji, id: \.emoji) { item in
                            reactionChip(item)
                        }
                    }

                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(ZenitBrand.accent)
                            .accessibilityLabel("Mensaje anclado")
                    }

                    Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if message.editedAt != nil {
                        Text("(editado)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if isMine, message.localState == .sending {
                        Image(systemName: "clock")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Enviando")
                    } else if isMine, let receipt {
                        ReceiptTicks(receipt: receipt)
                    }
                }

                if message.localState == .failed {
                    Button(action: onRetry) {
                        Label("No se envió · Toca para reintentar", systemImage: "exclamationmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }

                if let replyCount = message.replyCount, replyCount > 0 {
                    Button(action: onThread) {
                        HStack(spacing: 5) {
                            Label(
                                "\(replyCount) \(replyCount == 1 ? "reply" : "replies")",
                                systemImage: "bubble.left.and.bubble.right"
                            )
                            .font(.caption.weight(.semibold))

                            if hasUnreadThread {
                                Circle()
                                    .fill(ZenitBrand.orange)
                                    .frame(width: 8, height: 8)
                                    .accessibilityLabel("Respuestas sin leer")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityActions {
                Button("Responder", action: onReply)
                Button("Reaccionar", action: onLongPress)
                Button("Ver hilo", action: onThread)
                Button("Más opciones", action: onLongPress)
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                Haptics.press()
                onLongPress()
            }
            // Deslizar el mensaje hacia la derecha = responder (estilo WhatsApp).
            .simultaneousGesture(
                DragGesture(minimumDistance: 35)
                    .onEnded { value in
                        if value.translation.width > 60, abs(value.translation.height) < 40 {
                            Haptics.press()
                            onReply()
                        }
                    }
            )

            if !isMine {
                Spacer(minLength: 52)
            }
        }
    }

    private func reactionChip(_ item: (emoji: String, count: Int, userIds: [String])) -> some View {
        let mine = !currentUserId.isEmpty && item.userIds.contains(currentUserId)
        return Button {
            Haptics.select()
            onReact(item.emoji)
        } label: {
            HStack(spacing: 3) {
                EmojiGlyph(item.emoji, size: 14)
                Text(String(item.count))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(mine ? ZenitBrand.accent : .primary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(mine ? AnyShapeStyle(ZenitBrand.accentSoft) : AnyShapeStyle(.thinMaterial))
            .clipShape(Capsule())
            .overlay {
                if mine {
                    Capsule().stroke(ZenitBrand.accent, lineWidth: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.emoji) \(item.count)")
    }

    /// Con `children: .combine` el texto de la burbuja se anexa solo; aquí va
    /// el contexto que VoiceOver no puede inferir del contenido.
    private var accessibilityLabel: String {
        var parts = [isMine ? "Tú" : message.authorName, message.createdAt.formatted(date: .omitted, time: .shortened)]
        if let attachments = message.attachments, !attachments.isEmpty {
            parts.append(attachments.count == 1 ? "1 adjunto" : "\(attachments.count) adjuntos")
        }
        if let replyCount = message.replyCount, replyCount > 0 {
            parts.append(replyCount == 1 ? "1 respuesta" : "\(replyCount) respuestas")
        }
        return parts.joined(separator: ", ")
    }

    private var authorColor: Color {
        let colors: [Color] = [
            ZenitBrand.ink,
            ZenitBrand.accent,
            Color(zenitLight: 0x7C381B, dark: 0xFFBA85),
            Color(zenitLight: 0x5A524C, dark: 0xD6C6B9)
        ]
        let value = message.userId.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return colors[value % colors.count]
    }
}

/// Solo los datos que pintan la burbuja cuentan para el diff; las closures
/// cambian en cada render y no deben invalidarla.
extension MessageBubble: Equatable {
    static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message == rhs.message
            && lhs.isMine == rhs.isMine
            && lhs.showAuthorInfo == rhs.showAuthorInfo
            && lhs.poll == rhs.poll
            && lhs.hasUnreadThread == rhs.hasUnreadThread
            && lhs.isPinned == rhs.isPinned
            && lhs.receipt == rhs.receipt
            && lhs.currentUserId == rhs.currentUserId
            && lhs.currentUserName == rhs.currentUserName
            && lhs.mentionableUsers == rhs.mentionableUsers
    }
}

private struct CommandCardView: View {
    let message: CoreMessage

    private var metadata: CoreMessageMetadata? { message.metadata }
    private var payload: [String: CoreJSONValue] { metadata?.payload ?? [:] }
    private var command: String { metadata?.command ?? "comando" }
    private var isError: Bool { metadata?.status == "error" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("/\(command)", systemImage: command == "dado" ? "die.face.5.fill" : "sparkles")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(statusLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isError ? .red : ZenitBrand.accent)
            }

            Divider()

            if command == "dado", let result = payload["result"]?.numberValue {
                HStack(spacing: 14) {
                    Image(systemName: "die.face.\(Int(result)).fill")
                        .font(.system(size: 48))
                        .foregroundStyle(ZenitBrand.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sacaste \(Int(result))")
                            .font(.title3.weight(.bold))
                        if let xp = payload["xp"]?.numberValue {
                            Text("+\(Int(xp)) XP")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ZenitBrand.accent)
                        }
                        if let flavor = payload["flavor"]?.stringValue {
                            Text(flavor).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } else if command == "xp" {
                xpContent
            } else if command == "poll" {
                pollContent
            } else {
                genericContent
            }
        }
        .padding(14)
        .frame(maxWidth: 320, alignment: .leading)
        .background(isError ? Color.red.opacity(0.08) : ZenitBrand.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isError ? Color.red.opacity(0.35) : ZenitBrand.accent.opacity(0.2))
        }
    }

    private var statusLabel: String {
        switch metadata?.status {
        case "finished": return "Finalizado"
        case "error": return "Error"
        case "active": return "Activo"
        case "expired": return "Expirado"
        default: return "Comando"
        }
    }

    @ViewBuilder
    private var xpContent: some View {
        let user = payload["user"]?.objectValue
        VStack(alignment: .leading, spacing: 5) {
            Text(user?["full_name"]?.stringValue ?? "Usuario Core")
                .font(.headline)
            if let total = payload["totalXp"]?.numberValue {
                Text("\(Int(total)) XP")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(ZenitBrand.accent)
            }
            HStack {
                if let level = payload["level"]?.numberValue {
                    Text("Nivel \(Int(level))")
                }
                if let rank = payload["rank"]?.numberValue {
                    Text("Ranking #\(Int(rank))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var pollContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(payload["question"]?.stringValue ?? "Encuesta")
                .font(.headline)
            ForEach(Array((payload["options"]?.arrayValue ?? []).enumerated()), id: \.offset) { index, option in
                HStack {
                    Text("\(index + 1).")
                        .foregroundStyle(.secondary)
                    Text(option.stringValue ?? "Opción")
                }
                .font(.subheadline)
            }
        }
    }

    @ViewBuilder
    private var genericContent: some View {
        if let title = payload["title"]?.stringValue {
            Text(title)
                .font(.headline)
                .foregroundStyle(isError ? .red : .primary)
        } else if let task = payload["task"]?.stringValue {
            Text(task).font(.headline)
        } else {
            Text("Comando /\(command) creado")
                .font(.headline)
        }
        if let description = payload["description"]?.stringValue {
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

/// Detalle de lectura de un mensaje (similar a "Info" de WhatsApp/Meta):
/// quiénes ya lo leyeron (✓✓ azul) y a quiénes les falta (✓✓ gris).
private struct MessageReadsView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    let channel: CoreChannel
    let message: CoreMessage

    private var readers: [CoreUserLite] {
        store.readers(of: message, in: channel)
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var pending: [CoreUserLite] {
        let readerIds = Set(readers.map(\.id))
        return store.members(for: channel)
            .filter { $0.id != message.userId && !readerIds.contains($0.id) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var reads: [String: Date] {
        store.conversationReads[message.conversationId] ?? [:]
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    MessageContextPreview(message: message, isMine: message.userId == store.configuration.userId)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowBackground(Color.clear)
                }

                Section {
                    if readers.isEmpty {
                        Text("Aún nadie lo ha leído.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(readers) { member in
                            HStack(spacing: 10) {
                                AvatarView(name: member.displayName, avatarURL: member.avatarURL)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.displayName)
                                    if let readAt = reads[member.id] {
                                        Text("Visto \(CoreFormat.relativeTime(readAt))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                ReceiptTicks(receipt: .readByAll)
                            }
                        }
                    }
                } header: {
                    Label("Leído por", systemImage: "checkmark.circle.fill")
                }

                if !pending.isEmpty {
                    Section {
                        ForEach(pending) { member in
                            HStack(spacing: 10) {
                                AvatarView(name: member.displayName, avatarURL: member.avatarURL)
                                Text(member.displayName)
                                Spacer()
                                ReceiptTicks(receipt: .sent)
                            }
                        }
                    } header: {
                        Label("Pendientes", systemImage: "clock")
                    }
                }
            }
            .navigationTitle("Vistos por")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .task {
                await store.loadConversationReads(for: channel)
            }
            .refreshable {
                await store.loadConversationReads(for: channel)
            }
        }
    }
}

/// Palomitas de estado de un mensaje propio (estilo WhatsApp):
/// ✓ enviado · ✓✓ gris leído por algunos · ✓✓ azul leído por todos.
struct ReceiptTicks: View {
    let receipt: MessageReceipt

    private var color: Color {
        receipt == .readByAll ? ZenitBrand.accent : .secondary
    }

    var body: some View {
        HStack(spacing: -5) {
            Image(systemName: "checkmark")
            if receipt != .sent {
                Image(systemName: "checkmark")
            }
        }
        .font(.caption2.weight(.bold))
        .foregroundStyle(color)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch receipt {
        case .sent: return "Enviado"
        case .readBySome: return "Leído por algunos"
        case .readByAll: return "Leído por todos"
        }
    }
}

private struct MessageActionOverlay: View {
    let message: CoreMessage
    let isMine: Bool
    let isPinned: Bool
    let onDismiss: () -> Void
    let onTools: () -> Void
    let onReply: () -> Void
    var onEdit: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    let onForward: () -> Void
    let onCopy: () -> Void
    let onThread: () -> Void
    let onTogglePin: () -> Void
    var onInfo: (() -> Void)? = nil
    var onSaveSticker: (() -> Void)? = nil
    var onReport: (() -> Void)? = nil
    var onBlock: (() -> Void)? = nil
    let onReact: (String) -> Void
    @State private var showAllReactions = false

    private let reactions = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    var body: some View {
        ZStack {
            Color.black.opacity(0.46)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            VStack(alignment: isMine ? .trailing : .leading, spacing: 8) {
                if message.localState == nil {
                    HStack(spacing: 4) {
                        ForEach(reactions, id: \.self) { emoji in
                            Button {
                                Haptics.select()
                                onReact(emoji)
                            } label: {
                                EmojiGlyph(emoji, size: 28)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Reaccionar con \(emoji)")
                        }
                        Button {
                            withAnimation(.snappy) { showAllReactions.toggle() }
                        } label: {
                            Image(systemName: showAllReactions ? "xmark.circle.fill" : "plus.circle.fill")
                                .font(.title)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showAllReactions ? "Cerrar emojis" : "Más reacciones")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.regularMaterial)
                    .clipShape(Capsule())
                }

                if showAllReactions {
                    WhatsAppEmojiPicker(
                        onSelect: { emoji in
                            Haptics.select()
                            onReact(emoji)
                        },
                        onDelete: {}
                    )
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    MessageContextPreview(message: message, isMine: isMine)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(spacing: 0) {
                        if message.localState != nil {
                            // Un mensaje aún no confirmado no existe en el servidor:
                            // solo copiar, y descartar si falló.
                            MessageActionRow(title: "Copiar", systemImage: "doc.on.doc", action: onCopy)
                            if message.localState == .failed, let onDelete {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Eliminar", systemImage: "trash", tint: .red, action: onDelete)
                            }
                        } else {
                            MessageActionRow(title: "Guardar, recordar o asignar", systemImage: "tray.full", action: onTools)
                            Divider()
                            MessageActionRow(title: "Responder", systemImage: "arrowshape.turn.up.left", action: onReply)
                            Divider().padding(.leading, 16)
                            MessageActionRow(title: "Responder en thread", systemImage: "bubble.left.and.bubble.right", action: onThread)
                            Divider().padding(.leading, 16)
                            MessageActionRow(title: "Reenviar", systemImage: "arrowshape.turn.up.right", action: onForward)
                            Divider().padding(.leading, 16)
                            MessageActionRow(title: "Copiar", systemImage: "doc.on.doc", action: onCopy)
                            Divider().padding(.leading, 16)
                            MessageActionRow(
                                title: isPinned ? "Desanclar" : "Anclar",
                                systemImage: isPinned ? "pin.slash" : "pin",
                                action: onTogglePin
                            )
                            if let onInfo {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Vistos por", systemImage: "checkmark.circle", action: onInfo)
                            }
                            if let onSaveSticker {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Guardar sticker", systemImage: "square.and.arrow.down", action: onSaveSticker)
                            }
                            if isMine, let onEdit {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Editar", systemImage: "pencil", action: onEdit)
                            }
                            if isMine, let onDelete {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Eliminar", systemImage: "trash", tint: .red, action: onDelete)
                            }
                            if !isMine, let onReport {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Reportar mensaje", systemImage: "exclamationmark.bubble", tint: .red, action: onReport)
                            }
                            if !isMine, let onBlock {
                                Divider().padding(.leading, 16)
                                MessageActionRow(title: "Bloquear a \(message.authorName)", systemImage: "hand.raised", tint: .red, action: onBlock)
                            }
                        }
                    }
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .frame(maxWidth: 300, alignment: isMine ? .trailing : .leading)
            .padding(.horizontal, 24)
        }
        .animation(nil, value: message.id)
    }
}

private struct MessageActionRow: View {
    let title: String
    let systemImage: String
    var tint: Color = .primary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: systemImage)
                    .font(.title3)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 16)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MessageContextPreview: View {
    let message: CoreMessage
    let isMine: Bool

    var body: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 6) {
            if !isMine {
                Text(message.authorName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            if !message.content.isEmpty {
                EmojiAwareText(
                    message.content,
                    font: .body,
                    color: .primary
                )
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(isMine ? ZenitBrand.bubbleMine : ZenitBrand.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            if let attachment = message.attachments?.first,
               attachment.isImage,
               let url = attachment.resolvedURL {
                AttachmentMediaView(url: url, isGIF: attachment.isGIF)
                    .frame(width: 220, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            Text(CoreFormat.relativeTime(message.createdAt))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: 280, alignment: isMine ? .trailing : .leading)
        .background(Color(.systemBackground))
    }
}

private struct ForwardMessageView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    let message: CoreMessage

    var body: some View {
        NavigationStack {
            List(store.textChannels) { channel in
                Button {
                    Task {
                        await store.forward(message, to: channel)
                        if store.lastError == nil {
                            dismiss()
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        ChannelLogoView(channel: channel, size: 38)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(channel.displayName)
                                .foregroundStyle(.primary)
                            Text(channel.descriptionText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .disabled(store.isSending)
            }
            .navigationTitle("Forward to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct ChannelLogoView: View {
    let channel: CoreChannel
    let size: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var decoded: UIImage?

    @Environment(\.ziaUnits) private var units

    private var rawIcon: String? { channel.metadata?.iconImage }
    private var unit: CoreInternalCompany? {
        guard !channel.isDirectMessage, let id = channel.metadata?.businessUnitId else { return nil }
        return units[id]
    }

    private var dataIcon: UIImage? {
        decoded ?? ChannelIconDecoder.cached(channelId: channel.id, rawValue: rawIcon, size: size, scale: displayScale)
    }

    private func logo(_ image: Image) -> some View {
        image.resizable().scaledToFit()
            .frame(width: size, height: size)
            .background(Color.white)
    }

    @ViewBuilder private var unitFallback: some View {
        if let unit, let asset = CoreInternalCompany.bundledLogo(for: unit.name) {
            logo(Image(asset))
        } else {
            fallback
        }
    }

    @ViewBuilder private var alternateLogo: some View {
        if let asset = CoreInternalCompany.bundledLogo(for: channel.name), !channel.isDirectMessage {
            logo(Image(asset))
        } else if let url = unit?.logoURL, url != ChannelIconDecoder.remoteURL(from: rawIcon) {
            RemoteImage(url: url, targetSize: CGSize(width: size, height: size)) { image in
                logo(image)
            } placeholder: {
                fallback
            } failure: {
                unitFallback
            }
        } else {
            unitFallback
        }
    }

    var body: some View {
        Group {
            if let image = dataIcon {
                logo(Image(uiImage: image))
            } else if let url = ChannelIconDecoder.remoteURL(from: rawIcon) {
                RemoteImage(url: url, targetSize: CGSize(width: size, height: size)) { image in
                    logo(image)
                } placeholder: {
                    fallback
                } failure: {
                    alternateLogo
                }
            } else {
                alternateLogo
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
            let size = size
            let scale = displayScale
            if let hit = ChannelIconDecoder.cached(channelId: channelId, rawValue: raw, size: size, scale: scale) {
                decoded = hit
                return
            }
            decoded = nil
            let image = await Task.detached(priority: .userInitiated) {
                ChannelIconDecoder.decode(channelId: channelId, rawValue: raw, size: size, scale: scale)
            }.value
            guard !Task.isCancelled else { return }
            decoded = image
        }
    }

    private var fallback: some View {
        ZStack {
            RoundedRectangle(cornerRadius: min(10, size * 0.24), style: .continuous)
                .fill(channel.isVoice ? ZenitBrand.accentSoft : ZenitBrand.surfaceMuted)
            Image(systemName: channel.symbolName)
                .foregroundStyle(channel.isVoice ? ZenitBrand.accent : Color.secondary)
                .font(.system(size: max(13, size * 0.4), weight: .semibold))
        }
    }
}

private struct ThreadView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    let channel: CoreChannel
    let root: CoreMessage

    @State private var composerState = ComposerState()
    @FocusState private var isFocused: Bool
    @State private var scroll = ChatScrollState()
    @State private var reportTarget: CoreMessage?
    @State private var blockTarget: CoreMessage?

    private var replies: [CoreMessage] {
        store.visible(store.threadReplies[root.id] ?? [])
    }

    var body: some View {
        let members = store.members(for: channel)
        let currentUserName = store.configuration.displayName
        return NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ThreadMessageRow(
                            message: root,
                            isRoot: true,
                            mentionableUsers: members,
                            currentUserName: currentUserName
                        )
                        .equatable()
                        .contextMenu { moderationMenu(for: root) }

                        if store.isLoadingThread[root.id] == true {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding()
                        } else if replies.isEmpty {
                            Text("Be the first to reply in this thread.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                        } else {
                            ForEach(replies) { reply in
                                ThreadMessageRow(
                                    message: reply,
                                    isRoot: false,
                                    mentionableUsers: members,
                                    currentUserName: currentUserName,
                                    onRetry: { Task { await store.retrySend(messageId: reply.id) } }
                                )
                                .equatable()
                                .contextMenu { moderationMenu(for: reply) }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding()
                }
                .modifier(ChatScrollBehavior(
                    scroll: $scroll,
                    conversationId: root.id,
                    messages: replies,
                    currentUserId: store.configuration.userId
                ))

                ComposerView(
                    store: store,
                    channel: channel,
                    threadParentId: root.id,
                    state: composerState,
                    mentionableUsers: members,
                    isFocused: $isFocused,
                    onSend: { text, pending, _, _ in
                        Haptics.tap()
                        Task {
                            await store.sendThreadReply(
                                text,
                                attachments: pending,
                                to: root,
                                in: channel
                            )
                        }
                    }
                )
            }
            .composerDraftPersistence(store: store, key: root.id, state: composerState)
            .moderationActions(store: store, reportTarget: $reportTarget, blockTarget: $blockTarget)
            .navigationTitle("Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: root.id) {
                await store.loadThread(for: root)
                markThreadRead()
            }
            .onChange(of: replies.last?.id) { _, _ in
                markThreadRead()
            }
        }
    }

    /// Reportar o bloquear: solo en mensajes ajenos ya confirmados.
    @ViewBuilder
    private func moderationMenu(for message: CoreMessage) -> some View {
        if message.userId != store.configuration.userId, message.localState == nil {
            Button(role: .destructive) { reportTarget = message } label: {
                Label("Reportar mensaje", systemImage: "exclamationmark.bubble")
            }
            Button(role: .destructive) { blockTarget = message } label: {
                Label("Bloquear a \(message.authorName)", systemImage: "hand.raised")
            }
        }
    }

    private func markThreadRead() {
        let lastReplyAt = replies.last?.createdAt ?? Date()
        ThreadReadTracker.shared.markRead(root.id, at: max(lastReplyAt, Date()))
    }
}

private struct ThreadMessageRow: View {
    let message: CoreMessage
    let isRoot: Bool
    let mentionableUsers: [CoreUserLite]
    let currentUserName: String
    var onRetry: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(name: message.authorName, avatarURL: message.author?.avatarURL)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(message.authorName)
                        .font(.subheadline.weight(.semibold))
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        Text(CoreFormat.relativeTime(message.createdAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if message.localState == .sending {
                        Image(systemName: "clock")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Enviando")
                    }
                }

                if !message.content.isEmpty {
                    EmojiAwareText(
                        message.content,
                        font: .body,
                        color: .primary,
                        mentionableUsers: mentionableUsers,
                        currentUserName: currentUserName
                    )
                }

                if message.localState == .failed {
                    Button(action: onRetry) {
                        Label("No se envió · Toca para reintentar", systemImage: "exclamationmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }

                if let linkURL = message.content.firstDetectedURL {
                    LinkPreviewCard(url: linkURL)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    AttachmentStrip(attachments: attachments)
                }

                if isRoot {
                    Text("Thread")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }

            Spacer()
        }
        .padding(.bottom, isRoot ? 12 : 0)
        .overlay(alignment: .bottom) {
            if isRoot { Divider() }
        }
    }
}

extension ThreadMessageRow: Equatable {
    static func == (lhs: ThreadMessageRow, rhs: ThreadMessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.isRoot == rhs.isRoot
            && lhs.currentUserName == rhs.currentUserName
            && lhs.mentionableUsers == rhs.mentionableUsers
    }
}

private struct ChannelThreadsView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    private let threadReads = ThreadReadTracker.shared
    let channel: CoreChannel

    @State private var selectedThread: CoreMessage?

    private var summaries: [CoreThreadSummary] {
        store.channelThreads[channel.conversationId ?? ""] ?? []
    }

    private var isLoading: Bool {
        store.isLoadingChannelThreads[channel.conversationId ?? ""] == true
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && summaries.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if summaries.isEmpty {
                    ContentUnavailableView(
                        "Sin threads",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Todavía no hay conversaciones en threads en este canal.")
                    )
                } else {
                    List(summaries) { summary in
                        Button {
                            selectedThread = summary.root
                        } label: {
                            ThreadSummaryRow(
                                summary: summary,
                                isUnread: threadReads.isUnread(summary, currentUserId: store.configuration.userId)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Threads · \(channel.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .task {
                await store.loadChannelThreads(for: channel, force: true)
            }
            .refreshable {
                await store.loadChannelThreads(for: channel, force: true)
            }
            .sheet(item: $selectedThread) { root in
                ThreadView(store: store, channel: channel, root: root)
            }
        }
    }
}

/// Fila del filtro "Hilos" del index: título del thread arriba y, debajo,
/// el icono + nombre del canal al que pertenece.
private struct IndexThreadRow: View {
    let item: ChannelThreadItem
    let isUnread: Bool

    private var title: String {
        let content = item.summary.root.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty { return content }
        if let attachment = item.summary.root.attachments?.first {
            if attachment.isAudio { return "🎤 Nota de voz" }
            if attachment.isGIF { return "GIF" }
            if attachment.isImage { return "📷 Foto" }
            return attachment.fileName
        }
        return "Mensaje"
    }

    private var replyText: String {
        item.summary.replyCount == 1 ? "1 respuesta" : "\(item.summary.replyCount) respuestas"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(isUnread ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    ChannelLogoView(channel: item.channel, size: 18)
                    Text(item.channel.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(replyText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                Text(CoreFormat.relativeTime(item.summary.lastReplyAt))
                    .font(.caption2)
                    .foregroundStyle(isUnread ? ZenitBrand.accent : .secondary)
                if isUnread {
                    Text("Nuevo")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(ZenitBrand.onOrange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ZenitBrand.orange)
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private struct ThreadSummaryRow: View {
    let summary: CoreThreadSummary
    let isUnread: Bool

    private var preview: String {
        let content = summary.root.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty { return content }
        if let attachment = summary.root.attachments?.first {
            if attachment.isAudio { return "🎤 Nota de voz" }
            if attachment.isGIF { return "GIF" }
            if attachment.isImage { return "📷 Foto" }
            return attachment.fileName
        }
        return "Mensaje"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(name: summary.root.authorName, avatarURL: summary.root.author?.avatarURL)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(summary.root.authorName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(CoreFormat.relativeTime(summary.lastReplyAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(isUnread ? .primary : .secondary)
                    .fontWeight(isUnread ? .medium : .regular)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Label(
                        summary.replyCount == 1 ? "1 respuesta" : "\(summary.replyCount) respuestas",
                        systemImage: "bubble.left.and.bubble.right"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                    if isUnread {
                        Text("Nuevo")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(ZenitBrand.onOrange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ZenitBrand.orange)
                            .clipShape(Capsule())
                    }
                }
            }

            if isUnread {
                Circle()
                    .fill(ZenitBrand.orange)
                    .frame(width: 10, height: 10)
                    .padding(.top, 6)
                    .accessibilityLabel("Respuestas sin leer")
            }
        }
        .padding(.vertical, 4)
    }
}

private enum ComposerPanel: Equatable {
    case none
    case menu
    case command
    case poll
    case gif
    case sticker
    case emoji
}

#if DEBUG
extension ComposerPanel {
    init?(demoName: String) {
        switch demoName {
        case "menu": self = .menu
        case "command": self = .command
        case "poll": self = .poll
        case "gif": self = .gif
        case "sticker": self = .sticker
        case "emoji": self = .emoji
        default: return nil
        }
    }
}
#endif

private struct ComposerView: View {
    let store: CoreChannelsStore
    let channel: CoreChannel
    var threadParentId: String? = nil
    @Bindable var state: ComposerState
    let mentionableUsers: [CoreUserLite]
    var isFocused: FocusState<Bool>.Binding
    var onTypingChange: ((Bool) -> Void)? = nil
    /// (texto, adjuntos, mensaje citado, mensaje en edición)
    let onSend: (String, [CorePendingAttachment], CoreMessage?, CoreMessage?) -> Void
    @State private var activePanel: ComposerPanel = .none
    private let keyboard = KeyboardObserver.shared
    @State private var mentionSuggestions: [CoreUserLite] = []
    @State private var showFileImporter = false
    @State private var showPhotoPicker = false
    @StateObject private var voiceRecorder = VoiceNoteRecorder()
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var isLoadingPhotos = false
    @State private var attachmentError: String?
    @State private var mediaEditorItems: [MediaEditorItem] = []
    @State private var showMediaEditor = false

    // Nota de voz con el botón del micrófono: mantener = grabar y soltar para
    // enviar (deslizar a la izquierda cancela); toque corto = grabar con las
    // manos libres y enviar desde la barra.
    @State private var micPressStartedAt: Date?
    @State private var micHoldTask: Task<Void, Never>?
    @State private var isHoldingMic = false
    @State private var micDragOffset: CGFloat = 0
    /// Nota de voz detenida con «Escuchar», esperando enviar o descartar.
    @State private var voiceReview: VoiceNoteReview?
    @State private var isPreparingVoiceReview = false

    private static let micHoldDelay: Duration = .milliseconds(280)
    private static let micCancelDistance: CGFloat = 90
    private static let minimumVoiceNoteSeconds: TimeInterval = 0.7

    var canSend: Bool {
        (!state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.attachments.isEmpty) &&
        !isLoadingPhotos
    }

    /// Sin texto ni adjuntos, el botón de enviar se vuelve micrófono.
    private var showsMicButton: Bool {
        isHoldingMic || voiceRecorder.isRecording || voiceReview != nil ||
            (state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                state.attachments.isEmpty && !isLoadingPhotos)
    }

    private var micWillCancel: Bool { micDragOffset <= -Self.micCancelDistance }

    /// Grabando con manos libres, terminando de guardar o revisando.
    private var isUsingVoiceBar: Bool {
        (voiceRecorder.isRecording && !isHoldingMic) || isPreparingVoiceReview || voiceReview != nil
    }

    private var micButton: some View {
        Image(systemName: "mic.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(isHoldingMic ? Color.white : ZenitBrand.onOrange)
            .frame(width: 44, height: 44)
            .background(isHoldingMic ? (micWillCancel ? Color.secondary : Color.red) : ZenitBrand.orange)
            .clipShape(Circle())
            .scaleEffect(isHoldingMic ? 1.35 : 1)
            .offset(x: isHoldingMic ? micDragOffset : 0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isHoldingMic)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in micPressChanged(value) }
                    .onEnded { _ in micPressEnded() }
            )
            .accessibilityElement()
            .accessibilityLabel(voiceRecorder.isRecording || voiceReview != nil ? "Enviar nota de voz" : "Grabar nota de voz")
            .accessibilityHint("Mantén presionado para grabar y suelta para enviar")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { micTapped() }
    }

    private func micPressChanged(_ value: DragGesture.Value) {
        if micPressStartedAt == nil {
            micPressStartedAt = Date()
            // Un toque en mitad de una grabación con manos libres (o al
            // revisarla) la envía.
            guard !voiceRecorder.isRecording, voiceReview == nil else { return }
            micHoldTask = Task { @MainActor in
                try? await Task.sleep(for: Self.micHoldDelay)
                guard !Task.isCancelled, micPressStartedAt != nil else { return }
                isHoldingMic = true
                Haptics.press()
                isFocused.wrappedValue = false
                activePanel = .none
                attachmentError = nil
                let started = await voiceRecorder.requestAndStart()
                if !started {
                    isHoldingMic = false
                    attachmentError = "No se pudo acceder al micrófono. Revísalo en Ajustes."
                } else if micPressStartedAt == nil {
                    // Soltó mientras se pedía el permiso: no grabar nada.
                    voiceRecorder.cancel()
                }
            }
        }
        if isHoldingMic {
            let wasCancelling = micWillCancel
            micDragOffset = min(0, max(value.translation.width, -Self.micCancelDistance - 30))
            if micWillCancel != wasCancelling { Haptics.select() }
        }
    }

    private func micPressEnded() {
        micHoldTask?.cancel()
        micHoldTask = nil
        let wasHolding = isHoldingMic
        let cancelled = micWillCancel
        micPressStartedAt = nil
        isHoldingMic = false
        micDragOffset = 0

        guard wasHolding else {
            micTapped()
            return
        }
        guard voiceRecorder.isRecording else { return }
        if cancelled {
            Haptics.tap()
            voiceRecorder.cancel()
        } else if voiceRecorder.elapsed < Self.minimumVoiceNoteSeconds {
            voiceRecorder.cancel()
            attachmentError = "Mantén presionado el micrófono para grabar."
        } else {
            Haptics.tap()
            sendVoiceRecording()
        }
    }

    private func micTapped() {
        if voiceReview != nil {
            sendReviewedVoiceNote()
        } else if voiceRecorder.isRecording {
            sendVoiceRecording()
        } else {
            startVoiceRecording()
        }
    }

    private func stopVoiceRecordingForReview() {
        Haptics.tap()
        isPreparingVoiceReview = true
        Task {
            defer { isPreparingVoiceReview = false }
            guard let data = await voiceRecorder.stopAndFetch(), let url = voiceRecorder.fileURL else {
                voiceRecorder.cancel()
                attachmentError = "No se pudo capturar el audio. Intenta grabar de nuevo."
                return
            }
            withAnimation(Self.panelAnimation) {
                voiceReview = VoiceNoteReview(url: url, data: data)
            }
        }
    }

    private func sendReviewedVoiceNote() {
        guard let review = voiceReview else { return }
        Haptics.tap()
        voiceReview = nil
        attachmentError = nil
        let quoted = threadParentId == nil ? state.replyTarget : nil
        state.replyTarget = nil
        Task {
            await store.sendVoiceNote(
                data: review.data,
                in: channel,
                parentMessageId: threadParentId,
                replyTo: quoted
            )
            try? FileManager.default.removeItem(at: review.url)
        }
    }

    private func discardReviewedVoiceNote() {
        guard let review = voiceReview else { return }
        Haptics.tap()
        withAnimation(Self.panelAnimation) { voiceReview = nil }
        try? FileManager.default.removeItem(at: review.url)
    }

    /// Los paneles que sustituyen al teclado miden lo mismo que él para que el
    /// intercambio no mueva la lista dos veces.
    private var panelHeight: CGFloat {
        keyboard.lastHeight ?? 300
    }

    private static let panelAnimation: Animation = .easeInOut(duration: 0.25)

    private static func mentionSuggestions(for draft: String, in users: [CoreUserLite]) -> [CoreUserLite] {
        guard let query = mentionQuery(in: draft) else { return [] }
        return Array(
            users
                .filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
                .prefix(6)
        )
    }

    private func send() {
        let text = state.draft
        let quoted = state.replyTarget
        let editing = state.editTarget
        let pending = state.attachments
        state.draft = ""
        state.replyTarget = nil
        state.editTarget = nil
        state.attachments = []
        onSend(text, pending, quoted, editing)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editTarget = state.editTarget {
                HStack(spacing: 10) {
                    Image(systemName: "pencil")
                        .foregroundStyle(ZenitBrand.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Editando mensaje")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ZenitBrand.accent)
                        Text(editTarget.content)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        state.editTarget = nil
                        state.draft = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Cancelar edición")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(ZenitBrand.accentSoft)
            }

            if let replyTarget = state.replyTarget {
                HStack(spacing: 10) {
                    Rectangle()
                        .fill(ZenitBrand.accent)
                        .frame(width: 4)
                        .clipShape(Capsule())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Respondiendo a \(replyTarget.authorName)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ZenitBrand.accent)
                        Text(
                            replyTarget.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (replyTarget.attachments?.isEmpty == false ? "Mensaje con adjuntos" : "Mensaje")
                                : replyTarget.content
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        state.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Cancelar respuesta")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .fixedSize(horizontal: false, vertical: true)
                .background(ZenitBrand.accentSoft)
            }

            if !state.attachments.isEmpty || isLoadingPhotos || attachmentError != nil {
                PendingAttachmentStrip(
                    attachments: state.attachments,
                    isLoading: isLoadingPhotos,
                    error: attachmentError,
                    onRemove: { id in
                        state.attachments.removeAll { $0.id == id }
                    }
                )
            }

            if !mentionSuggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(mentionSuggestions) { user in
                        Button {
                            insertMention(user)
                        } label: {
                            HStack(spacing: 10) {
                                AvatarView(name: user.displayName, avatarURL: user.avatarURL)
                                Text(user.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                        }
                        .buttonStyle(.plain)

                        if user.id != mentionSuggestions.last?.id {
                            Divider().padding(.leading, 54)
                        }
                    }
                }
                .background(ZenitBrand.surface)
                .overlay(alignment: .top) { Divider() }
            }

            HStack(alignment: .bottom, spacing: 8) {
                HStack(alignment: .bottom, spacing: 4) {
                    Button {
                        toggleToolsMenu()
                    } label: {
                        Image(systemName: activePanel == .menu ? "xmark" : "plus")
                            .font(.title2.weight(.medium))
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(activePanel == .menu ? Color.accentColor : .secondary)
                    .accessibilityLabel("Herramientas")

                    TextField("Mensaje", text: $state.draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .focused(isFocused)
                        .lineLimit(1...5)
                        .padding(.vertical, 9)
                        .submitLabel(.send)
                        .onSubmit {
                            if canSend {
                                send()
                            }
                        }
                        .onTapGesture {
                            withAnimation(Self.panelAnimation) { activePanel = .none }
                        }
                }
                .padding(.horizontal, 4)
                .background(ZenitBrand.surfaceMuted)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

                if isUsingVoiceBar {
                    // La barra de abajo ya trae Enviar/Descartar.
                    EmptyView()
                } else if showsMicButton {
                    micButton
                } else {
                    Button(action: send) {
                        Image(systemName: "paperplane.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ZenitBrand.onOrange)
                            .frame(width: 44, height: 44)
                            .background(ZenitBrand.orange)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .opacity(canSend ? 1 : 0.35)
                    .accessibilityLabel("Enviar mensaje")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(ZenitBrand.surface)

            composerPanels
        }
        .onAppear { openDemoPanelIfRequested() }
        .onChange(of: state.draft, initial: true) { _, newValue in
            mentionSuggestions = Self.mentionSuggestions(for: newValue, in: mentionableUsers)
        }
        .onChange(of: mentionableUsers) { _, users in
            mentionSuggestions = Self.mentionSuggestions(for: state.draft, in: users)
        }
        .onChange(of: state.draft) { oldValue, newValue in
            guard newValue != oldValue, let onTypingChange else { return }
            onTypingChange(!newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadPhotos(items) }
        }
        .onChange(of: isFocused.wrappedValue) { _, focused in
            if focused, activePanel == .menu || activePanel == .emoji {
                withAnimation(Self.panelAnimation) { activePanel = .none }
            }
        }
        .onChange(of: attachmentError) { _, error in
            if error != nil {
                Haptics.error()
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: max(1, 5 - state.attachments.count),
            matching: .any(of: [.images, .videos])
        )
        .fullScreenCover(isPresented: $showMediaEditor) {
            MediaEditorView(
                items: mediaEditorItems,
                onCancel: {
                    showMediaEditor = false
                    mediaEditorItems = []
                },
                onSend: { editedAttachments, caption in
                    showMediaEditor = false
                    mediaEditorItems = []
                    sendEditedMedia(editedAttachments, caption: caption)
                },
                onSaveSticker: { data in
                    let format = StickerImageFormat.detect(data)
                    let fileName = "sticker-\(Int(Date().timeIntervalSince1970 * 1000)).\(format.fileExtension)"
                    return await store.uploadSticker(
                        name: "Sticker",
                        data: data,
                        fileName: fileName,
                        mimeType: format.mimeType
                    ) != nil
                }
            )
            // En un hilo el composer vive en una hoja y el cover llega sin
            // safe area: X/recortar/HD quedaban bajo la barra de estado.
            .restoresWindowSafeArea()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
    }

    private func openDemoPanelIfRequested() {
        #if DEBUG
        guard ZiaDemoMode.isEnabled else { return }
        if ZiaDemoMode.opensMediaEditor {
            // Imagen alta (como una captura de pantalla) para ver la barra
            // superior y la del comentario contra los bordes reales.
            let size = CGSize(width: 1179, height: 2556)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.systemOrange.setFill()
                context.fill(CGRect(x: 0, y: size.height * 0.45, width: size.width, height: size.height * 0.25))
            }
            mediaEditorItems = [MediaEditorItem(image: image, fileName: "demo.jpg", mimeType: "image/jpeg")]
            showMediaEditor = true
            return
        }
        guard let name = ZiaDemoMode.composerPanel,
              let panel = ComposerPanel(demoName: name) else { return }
        activePanel = panel
        #endif
    }

    @ViewBuilder
    private var composerPanels: some View {
        if voiceRecorder.isRecording && !isPreparingVoiceReview {
            VoiceNoteBar(
                recorder: voiceRecorder,
                isHolding: isHoldingMic,
                willCancel: micWillCancel,
                onStop: { stopVoiceRecordingForReview() },
                onSend: { sendVoiceRecording() },
                onCancel: { voiceRecorder.cancel() }
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if isPreparingVoiceReview {
            HStack(spacing: 10) {
                ProgressView()
                Text("Preparando nota de voz…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 64)
            .background(ZenitBrand.surfaceElevated)
            .overlay(alignment: .top) { Divider() }
        } else if let review = voiceReview {
            VoiceNoteReviewBar(
                url: review.url,
                onSend: { sendReviewedVoiceNote() },
                onDiscard: { discardReviewedVoiceNote() }
            )
            .id(review.url)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else {
            switch activePanel {
            case .menu:
                ComposerToolsTray(
                    tools: ComposerTool.allCases.filter { threadParentId == nil || $0 != .poll }
                ) { handleToolSelection($0) }
                    .frame(maxWidth: .infinity)
                    .frame(height: panelHeight, alignment: .top)
                    .background(ZenitBrand.surfaceElevated)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            case .command:
                CommandPalettePanel { insertCommand($0) }
            case .poll:
                PollComposerPanel { question, options in submitPoll(question, options) }
            case .gif:
                GifPickerPanel(apiKey: store.giphyAPIKey) { sendGif($0) }
                    .frame(height: panelHeight)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            case .sticker:
                StickerPickerPanel(store: store) { sendSticker($0) }
                    .frame(height: panelHeight)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            case .emoji:
                WhatsAppEmojiPicker(
                    gridHeight: nil,
                    onSelect: { state.draft.append($0) },
                    onDelete: {
                        guard !state.draft.isEmpty else { return }
                        state.draft.removeLast()
                    }
                )
                .frame(height: panelHeight)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            case .none:
                EmptyView()
            }
        }
    }

    private func toggleToolsMenu() {
        Haptics.tap()
        withAnimation(Self.panelAnimation) {
            if activePanel == .menu {
                activePanel = .none
            } else {
                isFocused.wrappedValue = false
                activePanel = .menu
            }
        }
    }

    private func handleToolSelection(_ tool: ComposerTool) {
        switch tool {
        case .command:
            withAnimation(Self.panelAnimation) { activePanel = .command }
        case .file:
            activePanel = .none
            showFileImporter = true
        case .photo:
            activePanel = .none
            showPhotoPicker = true
        case .audio:
            startVoiceRecording()
        case .poll:
            withAnimation(Self.panelAnimation) { activePanel = .poll }
        case .emoji:
            showKeyboardSizedPanel(.emoji)
        case .gif:
            showKeyboardSizedPanel(.gif)
        case .sticker:
            showKeyboardSizedPanel(.sticker)
        }
    }

    /// Cierra el teclado y abre el panel en la misma animación, con la
    /// altura del teclado, para que el compositor no salte dos veces.
    private func showKeyboardSizedPanel(_ panel: ComposerPanel) {
        withAnimation(Self.panelAnimation) {
            isFocused.wrappedValue = false
            activePanel = panel
        }
    }

    private func insertCommand(_ command: String) {
        let trimmed = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        state.draft = trimmed.isEmpty ? "\(command) " : "\(state.draft) \(command) "
        activePanel = .none
        isFocused.wrappedValue = true
    }

    private func submitPoll(_ question: String, _ options: [String]) {
        activePanel = .none
        Task { await store.createPoll(question: question, options: options, in: channel) }
    }

    private func sendGif(_ gif: GiphyGif) {
        activePanel = .none
        Task {
            await store.sendRemoteMedia(
                urlString: gif.originalURL,
                fileName: "giphy-\(gif.id).gif",
                in: channel,
                parentMessageId: threadParentId
            )
        }
    }

    private func sendSticker(_ sticker: CoreSticker) {
        activePanel = .none
        Task {
            await store.send(
                "[sticker:\(sticker.name)] \(sticker.imageURL)",
                in: channel,
                parentMessageId: threadParentId
            )
        }
    }

    private func startVoiceRecording() {
        Haptics.tap()
        activePanel = .none
        isFocused.wrappedValue = false
        attachmentError = nil
        Task {
            let started = await voiceRecorder.requestAndStart()
            if !started {
                attachmentError = "No se pudo acceder al micrófono."
            }
        }
    }

    private func sendVoiceRecording() {
        Task {
            guard let data = await voiceRecorder.stopAndFetch() else {
                voiceRecorder.cancel()
                attachmentError = "No se pudo capturar el audio. Intenta grabar de nuevo."
                return
            }
            attachmentError = nil
            let quoted = threadParentId == nil ? state.replyTarget : nil
            state.replyTarget = nil
            await store.sendVoiceNote(
                data: data,
                in: channel,
                parentMessageId: threadParentId,
                replyTo: quoted
            )
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result else { return }
        let selected = urls.prefix(max(0, 5 - state.attachments.count)).map { url in
            FileImportRequest(
                url: url,
                fileName: url.lastPathComponent,
                mimeType: CoreChannelsStore.mimeType(forFileName: url.lastPathComponent)
            )
        }
        guard !selected.isEmpty else { return }
        isLoadingPhotos = true
        attachmentError = nil
        Task {
            let outcome = await Self.importFiles(selected)
            state.attachments.append(contentsOf: outcome.attachments)
            if outcome.rejectedOversized {
                attachmentError = "Cada archivo debe pesar 15 MB o menos."
            } else if outcome.unreadable {
                attachmentError = "No se pudo leer uno de los archivos."
            }
            isLoadingPhotos = false
        }
    }

    private nonisolated struct FileImportRequest: Sendable {
        let url: URL
        let fileName: String
        let mimeType: String
    }

    private nonisolated struct FileImportOutcome: Sendable {
        var attachments: [CorePendingAttachment] = []
        var rejectedOversized = false
        var unreadable = false
    }

    /// Copia los archivos elegidos a disco fuera del MainActor sin cargarlos
    /// en memoria; la subida se hace después con `fromFile:`.
    @concurrent
    private static func importFiles(_ requests: [FileImportRequest]) async -> FileImportOutcome {
        var outcome = FileImportOutcome()
        for request in requests {
            let url = request.url
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= 15 * 1_024 * 1_024 else {
                outcome.rejectedOversized = true
                continue
            }
            guard let copy = try? PendingUploadStorage.importFile(at: url, fileName: request.fileName) else {
                outcome.unreadable = true
                continue
            }
            outcome.attachments.append(
                CorePendingAttachment(
                    fileURL: copy,
                    fileName: request.fileName,
                    mimeType: request.mimeType,
                    sizeBytes: size
                )
            )
        }
        return outcome
    }

    private static func mentionQuery(in draft: String) -> String? {
        guard let atIndex = draft.lastIndex(of: "@") else { return nil }
        if atIndex > draft.startIndex {
            let previous = draft[draft.index(before: atIndex)]
            guard previous.isWhitespace else { return nil }
        }

        let query = String(draft[draft.index(after: atIndex)...])
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return query
    }

    private func insertMention(_ user: CoreUserLite) {
        guard let atIndex = state.draft.lastIndex(of: "@") else { return }
        state.draft.replaceSubrange(atIndex..<state.draft.endIndex, with: "@\(user.displayName) ")
        isFocused.wrappedValue = true
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        isLoadingPhotos = true
        attachmentError = nil
        defer {
            selectedPhotos = []
            isLoadingPhotos = false
        }

        var editorItems: [MediaEditorItem] = []

        for item in items.prefix(max(0, 5 - state.attachments.count)) {
            do {
                let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }

                if isVideo {
                    // El video se transfiere como archivo (sin cargarlo completo
                    // en memoria); el editor lo comprime/recorta y se validan
                    // 15 MB tras exportar.
                    guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { continue }
                    let fileSize = (try? FileManager.default
                        .attributesOfItem(atPath: movie.url.path)[.size] as? Int) ?? 0
                    guard fileSize <= 500 * 1_024 * 1_024 else {
                        try? FileManager.default.removeItem(at: movie.url)
                        attachmentError = "El video es demasiado grande (máx. 500 MB)."
                        continue
                    }
                    let ext = movie.url.pathExtension.lowercased()
                    editorItems.append(
                        MediaEditorItem(
                            videoURL: movie.url,
                            fileName: movie.url.lastPathComponent,
                            mimeType: ext == "mov" ? "video/quicktime" : "video/mp4"
                        )
                    )
                    continue
                }

                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let isGIF = item.supportedContentTypes.contains { $0.conforms(to: .gif) }

                if isGIF {
                    // Los GIF animados se envían tal cual (editarlos rompería la animación).
                    guard data.count <= 15 * 1_024 * 1_024 else {
                        attachmentError = "Cada GIF debe pesar 15 MB o menos."
                        continue
                    }
                    state.attachments.append(
                        CorePendingAttachment(
                            data: data,
                            fileName: "image-\(UUID().uuidString).gif",
                            mimeType: "image/gif"
                        )
                    )
                } else if let image = UIImage(data: data) {
                    guard data.count <= 60 * 1_024 * 1_024 else {
                        attachmentError = "La imagen es demasiado grande (máx. 60 MB)."
                        continue
                    }
                    editorItems.append(
                        MediaEditorItem(
                            image: image,
                            fileName: "image-\(UUID().uuidString).jpg",
                            mimeType: "image/jpeg"
                        )
                    )
                }
            } catch {
                attachmentError = error.localizedDescription
            }
        }

        // Las versiones reducidas de todas las fotos se generan en paralelo.
        let prepared = await withTaskGroup(of: (Int, MediaEditorItem).self) { group in
            for (index, item) in editorItems.enumerated() where !item.isVideo {
                group.addTask { (index, await item.preparingPreviews()) }
            }
            var results: [(Int, MediaEditorItem)] = []
            for await result in group {
                results.append(result)
            }
            return results
        }
        for (index, item) in prepared {
            editorItems[index] = item
        }

        if !editorItems.isEmpty {
            mediaEditorItems = editorItems
            showMediaEditor = true
        }
    }

    /// Envía los medios ya editados (crop/dibujo/trim/calidad) con su caption,
    /// respetando hilo y respuesta citada, igual que las notas de voz.
    private func sendEditedMedia(_ editedAttachments: [CorePendingAttachment], caption: String) {
        guard !editedAttachments.isEmpty else { return }
        attachmentError = nil
        let quoted = threadParentId == nil ? state.replyTarget : nil
        state.replyTarget = nil
        Task {
            await store.send(
                caption,
                attachments: editedAttachments,
                in: channel,
                parentMessageId: threadParentId,
                replyTo: quoted
            )
        }
    }
}

private struct ChannelThemeDraft: Equatable {
    var preset = "classic"
    var background = "#ffffff"
    var backgroundImage = ""
    var backgroundImageOpacity: Double = 28
    var accent = "#007a5a"
    var titleColor = "#1d1c1d"
    var surface = "#ffffff"
    var bubbleMine = "#d8f5e6"
    var bubbleOther = "#ffffff"

    // Mismos presets que la web (CoreWorkspace.tsx → channelThemePresets).
    static let presets: [(id: String, name: String)] = [
        ("classic", "Classic"),
        ("lagoon", "Lagoon"),
        ("sunrise", "Sunrise"),
        ("lavender", "Lavender"),
        ("graphite", "Graphite")
    ]

    static func preset(_ id: String) -> ChannelThemeDraft {
        var draft = ChannelThemeDraft()
        switch id {
        case "lagoon":
            draft.preset = "lagoon"
            draft.background = "#eef8f6"
            draft.accent = "#007a5a"
            draft.surface = "#ffffff"
            draft.bubbleMine = "#c9f0df"
            draft.bubbleOther = "#ffffff"
        case "sunrise":
            draft.preset = "sunrise"
            draft.background = "#fff7ed"
            draft.accent = "#c2410c"
            draft.surface = "#fffaf5"
            draft.bubbleMine = "#fed7aa"
            draft.bubbleOther = "#fffaf5"
        case "lavender":
            draft.preset = "lavender"
            draft.background = "#f5f3ff"
            draft.accent = "#6d28d9"
            draft.surface = "#ffffff"
            draft.bubbleMine = "#ddd6fe"
            draft.bubbleOther = "#ffffff"
        case "graphite":
            draft.preset = "graphite"
            draft.background = "#f4f4f5"
            draft.accent = "#3f3f46"
            draft.surface = "#ffffff"
            draft.bubbleMine = "#e4e4e7"
            draft.bubbleOther = "#ffffff"
        default:
            break
        }
        return draft
    }

    var coreTheme: CoreChannelTheme {
        CoreChannelTheme(
            preset: preset,
            background: background,
            backgroundImage: backgroundImage,
            backgroundImageOpacity: backgroundImageOpacity,
            accent: accent,
            titleColor: titleColor,
            surface: surface,
            bubbleMine: bubbleMine,
            bubbleOther: bubbleOther
        )
    }

    static func from(_ theme: CoreChannelTheme?) -> ChannelThemeDraft {
        guard let theme else { return ChannelThemeDraft() }
        var draft = ChannelThemeDraft()
        draft.preset = theme.preset ?? "custom"
        draft.background = theme.background ?? draft.background
        draft.backgroundImage = theme.backgroundImage ?? ""
        draft.backgroundImageOpacity = theme.backgroundImageOpacity ?? draft.backgroundImageOpacity
        draft.accent = theme.accent ?? draft.accent
        draft.titleColor = theme.titleColor ?? draft.titleColor
        draft.surface = theme.surface ?? draft.surface
        draft.bubbleMine = theme.bubbleMine ?? draft.bubbleMine
        draft.bubbleOther = theme.bubbleOther ?? draft.bubbleOther
        return draft
    }
}

private extension Color {
    init(hexString: String) {
        let clean = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        guard clean.count == 6, Scanner(string: clean).scanHexInt64(&value) else {
            self = .white
            return
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    var hexStringValue: String {
        var red: CGFloat = 1
        var green: CGFloat = 1
        var blue: CGFloat = 1
        var alpha: CGFloat = 1
        UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(
            format: "#%02x%02x%02x",
            Int(round(min(max(red, 0), 1) * 255)),
            Int(round(min(max(green, 0), 1) * 255)),
            Int(round(min(max(blue, 0), 1) * 255))
        )
    }
}

/// Reduce y codifica la imagen elegida para icono/fondo del canal. Síncrono y
/// costoso (decodifica + JPEG + base64): ejecutar en `Task.detached`.
private nonisolated enum ChannelImageProcessor {
    static func dataURL(from data: Data, maxBytes: Int) -> String? {
        if data.count <= maxBytes, let mime = detectedMime(data) {
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }
        guard let image = UIImage(data: data) else { return nil }
        var maxDimension: CGFloat = 1024
        for _ in 0..<6 {
            guard let resized = resize(image, maxDimension: maxDimension) else { return nil }
            if let jpeg = jpegData(resized, maxBytes: maxBytes) {
                return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
            }
            maxDimension *= 0.7
        }
        return nil
    }

    /// Calidad 0.8 si cabe; si no, búsqueda binaria de la mayor calidad (≥ 0.3)
    /// que quepa en `maxBytes`.
    private static func jpegData(_ image: UIImage, maxBytes: Int) -> Data? {
        guard let initial = image.jpegData(compressionQuality: 0.8) else { return nil }
        if initial.count <= maxBytes { return initial }
        var low: CGFloat = 0.3
        var high: CGFloat = 0.8
        var best: Data?
        for _ in 0..<5 {
            let mid = (low + high) / 2
            guard let candidate = image.jpegData(compressionQuality: mid) else { break }
            if candidate.count <= maxBytes {
                best = candidate
                low = mid
            } else {
                high = mid
            }
        }
        if best == nil, let floor = image.jpegData(compressionQuality: 0.3), floor.count <= maxBytes {
            best = floor
        }
        return best
    }

    private static func detectedMime(_ data: Data) -> String? {
        guard data.count > 3 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        if bytes[0] == 0x89, bytes[1] == 0x50 { return "image/png" }
        if bytes[0] == 0xFF, bytes[1] == 0xD8 { return "image/jpeg" }
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 { return "image/gif" }
        if data.count > 11, bytes[0] == 0x52, bytes[1] == 0x49 { return "image/webp" }
        return nil
    }

    private static func resize(_ image: UIImage, maxDimension: CGFloat) -> UIImage? {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let largestSide = max(pixelWidth, pixelHeight)
        guard largestSide > maxDimension, largestSide > 0 else { return image }
        let factor = maxDimension / largestSide
        return image.preparingThumbnail(
            of: CGSize(width: (pixelWidth * factor).rounded(), height: (pixelHeight * factor).rounded())
        )
    }
}

struct ChannelSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    /// nil = crear canal; con valor = configurar canal existente (paridad web).
    let editingChannel: CoreChannel?

    @State private var channelType = "text"
    @State private var name = ""
    @State private var description = ""
    @State private var visibility = CoreChannelVisibility.public
    @State private var businessUnitId: Int?
    @State private var didDefaultBusinessUnit = false
    @State private var businessUnitSearch = ""
    @State private var iconImage = ""
    @State private var iconPickerItem: PhotosPickerItem?
    @State private var backgroundPickerItem: PhotosPickerItem?
    @State private var iconPreview: UIImage?
    @State private var backgroundPreview: UIImage?
    @State private var isProcessingIcon = false
    @State private var isProcessingBackground = false
    @Environment(\.displayScale) private var displayScale
    @State private var theme = ChannelThemeDraft()
    @State private var memberSearch = ""
    @State private var memberIds: Set<String>
    @State private var adminIds: Set<String>
    @State private var imageError: String?
    @State private var isLoadingMembers = false
    @State private var inviteFeedback: String?
    @State private var isCreatingInvite = false
    @State private var showDeleteConfirm = false
    @State private var isDeleting = false

    private let currentUserId: String

    private var isEditing: Bool { editingChannel != nil }

    init(store: CoreChannelsStore, editing channel: CoreChannel? = nil) {
        self.store = store
        editingChannel = channel
        let userId = store.configuration.userId
        currentUserId = userId
        _memberIds = State(initialValue: userId.isEmpty ? [] : [userId])
        _adminIds = State(initialValue: userId.isEmpty ? [] : [userId])

        if let channel {
            _channelType = State(initialValue: channel.isVoice ? "voice" : "text")
            _name = State(initialValue: channel.name)
            _description = State(initialValue: channel.description ?? "")
            _visibility = State(initialValue: channel.visibility)
            _businessUnitId = State(initialValue: channel.metadata?.businessUnitId)
            _didDefaultBusinessUnit = State(initialValue: true)
            _iconImage = State(initialValue: channel.metadata?.iconImage ?? "")
            _theme = State(initialValue: ChannelThemeDraft.from(channel.metadata?.theme))
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredBusinessUnits: [CoreInternalCompany] {
        let search = businessUnitSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !search.isEmpty else { return store.internalCompanies }
        return store.internalCompanies.filter { $0.name.lowercased().contains(search) }
    }

    private var filteredUsers: [CoreUserLite] {
        let search = memberSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !search.isEmpty else { return store.mentionableUsers }
        return store.mentionableUsers.filter { $0.displayName.lowercased().contains(search) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if isEditing {
                    inviteLinkSection
                } else {
                    channelTypeSection
                }
                detailsSection
                businessUnitSection
                iconSection
                themeSection
                membersSection
                if let message = imageError ?? store.lastError {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                if isEditing {
                    deleteSection
                }
            }
            .navigationTitle(isEditing ? "Configurar canal" : "Crear canal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveButtonTitle) {
                        if isEditing {
                            saveChannel()
                        } else {
                            createChannel()
                        }
                    }
                    .disabled(trimmedName.isEmpty || store.isCreatingChannel || isDeleting)
                }
            }
            .task {
                await store.loadMentionableUsersIfNeeded()
                if store.internalCompanies.isEmpty {
                    await store.loadInternalCompanies()
                }
                applyDefaultBusinessUnitIfNeeded()
                await loadEditingState()
            }
            .onChange(of: store.internalCompanies) { _, _ in
                applyDefaultBusinessUnitIfNeeded()
            }
            .onChange(of: iconPickerItem) { _, item in
                guard let item else { return }
                loadPickedImage(item, maxBytes: 800_000, errorMessage: "El icono debe pesar menos de 800 KB", processing: $isProcessingIcon) { dataURL in
                    iconImage = dataURL
                }
                iconPickerItem = nil
            }
            .onChange(of: backgroundPickerItem) { _, item in
                guard let item else { return }
                loadPickedImage(item, maxBytes: 1_500_000, errorMessage: "La imagen debe pesar menos de 1.5 MB para guardarse en el tema del canal", processing: $isProcessingBackground) { dataURL in
                    theme.backgroundImage = dataURL
                    theme.preset = "custom"
                }
                backgroundPickerItem = nil
            }
            .onChange(of: iconImage, initial: true) { _, dataURL in
                refreshPreview(dataURL, size: 56) { image in
                    if iconImage == dataURL { iconPreview = image }
                }
            }
            .onChange(of: theme.backgroundImage, initial: true) { _, dataURL in
                refreshPreview(dataURL, size: 400) { image in
                    if theme.backgroundImage == dataURL { backgroundPreview = image }
                }
            }
        }
    }

    // MARK: - Secciones

    private var channelTypeSection: some View {
        Section("Tipo de canal") {
            channelTypeOption(
                type: "text",
                symbol: "number",
                title: "Texto",
                subtitle: "Chat con mensajes, archivos, threads, reacciones y herramientas Core."
            )
            channelTypeOption(
                type: "voice",
                symbol: "speaker.wave.2.fill",
                title: "Voz",
                subtitle: "Sala para hablar en vivo, compartir pantalla y ver participantes conectados."
            )
        }
    }

    private func channelTypeOption(type: String, symbol: String, title: String, subtitle: String) -> some View {
        Button {
            channelType = type
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(ZenitBrand.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: channelType == type ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(channelType == type ? ZenitBrand.accent : Color.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var detailsSection: some View {
        Section("Canal") {
            TextField("Nombre del canal", text: $name)
            Picker("Visibilidad", selection: $visibility) {
                Text("Público").tag(CoreChannelVisibility.public)
                Text("Privado").tag(CoreChannelVisibility.private)
            }
            .pickerStyle(.segmented)
            TextField("Qué se coordina en este canal", text: $description, axis: .vertical)
                .lineLimit(2...4)
        }
    }

    private var businessUnitSection: some View {
        Section("Unidad de negocio") {
            TextField("Buscar unidad por nombre", text: $businessUnitSearch)
                .textInputAutocapitalization(.never)
            Picker("Unidad", selection: $businessUnitId) {
                Text("Sin unidad asignada").tag(Int?.none)
                ForEach(filteredBusinessUnits) { company in
                    Text(company.name).tag(Int?.some(company.id))
                }
            }
            if !businessUnitSearch.trimmingCharacters(in: .whitespaces).isEmpty, filteredBusinessUnits.isEmpty {
                Text("No encontramos unidades con ese nombre.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var iconSection: some View {
        Section {
            HStack(spacing: 12) {
                Group {
                    if let image = iconPreview {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: channelType == "voice" ? "speaker.wave.2.fill" : "number")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 56, height: 56)
                .background(ZenitBrand.surfaceMuted)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                PhotosPicker(selection: $iconPickerItem, matching: .images) {
                    Text(iconImage.isEmpty ? "Elegir imagen" : "Cambiar imagen")
                }
                if isProcessingIcon {
                    ProgressView()
                }

                Spacer()

                if !iconImage.isEmpty {
                    Button {
                        iconImage = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("Icono del canal")
        } footer: {
            Text("Imagen cuadrada recomendada. Máximo 800 KB.")
        }
    }

    private var themeSection: some View {
        Section {
            Picker("Tema", selection: presetBinding) {
                ForEach(ChannelThemeDraft.presets, id: \.id) { preset in
                    Text(preset.name).tag(preset.id)
                }
                Text("Personalizado").tag("custom")
            }

            themePreview

            ColorPicker("Fondo", selection: themeColorBinding(\.background), supportsOpacity: false)
            ColorPicker("Acento", selection: themeColorBinding(\.accent), supportsOpacity: false)
            ColorPicker("Título", selection: themeColorBinding(\.titleColor), supportsOpacity: false)
            ColorPicker("Mensajes", selection: themeColorBinding(\.surface), supportsOpacity: false)
            ColorPicker("Mi burbuja", selection: themeColorBinding(\.bubbleMine), supportsOpacity: false)
            ColorPicker("Otra burbuja", selection: themeColorBinding(\.bubbleOther), supportsOpacity: false)

            HStack {
                PhotosPicker(selection: $backgroundPickerItem, matching: .images) {
                    Label(theme.backgroundImage.isEmpty ? "Imagen de fondo" : "Cambiar imagen de fondo", systemImage: "photo")
                }
                if isProcessingBackground {
                    ProgressView()
                }
                Spacer()
                if !theme.backgroundImage.isEmpty {
                    Button("Quitar") {
                        theme.backgroundImage = ""
                        theme.preset = "custom"
                    }
                    .foregroundStyle(.red)
                }
            }

            if !theme.backgroundImage.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Opacidad de imagen")
                        Spacer()
                        Text("\(Int(theme.backgroundImageOpacity))%")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                    Slider(
                        value: Binding(
                            get: { theme.backgroundImageOpacity },
                            set: { newValue in
                                theme.backgroundImageOpacity = newValue.rounded()
                                theme.preset = "custom"
                            }
                        ),
                        in: 0...100,
                        step: 1
                    )
                }
            }
        } header: {
            Text("Tema del canal")
        } footer: {
            Text("Personaliza el fondo, acento y superficie de mensajes para este canal.")
        }
    }

    private var themePreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: channelType == "voice" ? "speaker.wave.2.fill" : "number")
                Text(trimmedName.isEmpty ? "nuevo-canal" : trimmedName)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(hexString: theme.titleColor))

            VStack(alignment: .leading, spacing: 2) {
                Text("Mensaje del equipo")
                    .font(.caption.weight(.medium))
                Text("Así se verá una burbuja del equipo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(hexString: theme.bubbleOther))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: ZenitBrand.shadow(0.06), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: 2) {
                Text("Tu mensaje")
                    .font(.caption.weight(.medium))
                Text("Y así se verá tu burbuja.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(hexString: theme.bubbleMine))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: ZenitBrand.shadow(0.06), radius: 2, y: 1)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Color(hexString: theme.background)
                if let image = backgroundPreview {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .opacity(theme.backgroundImageOpacity / 100)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(hexString: theme.accent).opacity(0.4), lineWidth: 1)
        }
        // Los hex del tema son papel claro fijo (igual que en web): .primary/.secondary
        // deben resolverse en claro aunque la app esté en oscuro.
        .environment(\.colorScheme, .light)
    }

    private var membersSection: some View {
        Section {
            TextField("Buscar personas por nombre", text: $memberSearch)
                .textInputAutocapitalization(.never)

            if isLoadingMembers {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Cargando miembros…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if store.mentionableUsers.isEmpty {
                Text("No hay usuarios disponibles para seleccionar.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if filteredUsers.isEmpty {
                Text("No encontramos personas con ese nombre.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredUsers) { person in
                    memberRow(person)
                }
            }
        } header: {
            HStack {
                Text("Miembros")
                Spacer()
                Text("\(memberIds.count) en el canal")
            }
        }
    }

    private func memberRow(_ person: CoreUserLite) -> some View {
        let isMember = memberIds.contains(person.id)
        let isAdmin = adminIds.contains(person.id)
        let locked = person.id == currentUserId

        return HStack(spacing: 10) {
            Button {
                toggleMember(person.id, isMember: isMember, locked: locked)
            } label: {
                Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isMember ? ZenitBrand.accent : Color.secondary)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(locked)

            AvatarView(name: person.displayName, avatarURL: person.avatarURL)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(person.displayName)
                        .font(.subheadline)
                        .lineLimit(1)
                    if isAdmin {
                        Text("Admin")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ZenitBrand.accentSoft)
                            .foregroundStyle(ZenitBrand.accent)
                            .clipShape(Capsule())
                    }
                }
                Text(locked ? "Admin actual" : (isMember ? "Miembro del canal" : "No incluido"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isMember {
                Button(isAdmin ? "Quitar admin" : "Hacer admin") {
                    toggleAdmin(person.id, isAdmin: isAdmin, locked: locked)
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(locked && isAdmin)
            }
        }
    }

    private var inviteLinkSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .foregroundStyle(ZenitBrand.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Link de invitación")
                        .font(.subheadline.weight(.semibold))
                    Text("Cualquier usuario de esta empresa con el link puede unirse a este canal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    copyInviteLink()
                } label: {
                    if isCreatingInvite {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Copiar")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isCreatingInvite)
            }
            if let inviteFeedback {
                Text(inviteFeedback)
                    .font(.caption)
                    .foregroundStyle(ZenitBrand.accent)
            }
        }
    }

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                HStack {
                    if isDeleting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "trash")
                    }
                    Text("Eliminar canal")
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(isDeleting)
            .confirmationDialog(
                "¿Eliminar el canal #\(trimmedName)? Dejará de aparecer para todos los usuarios.",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Eliminar canal", role: .destructive) {
                    deleteChannel()
                }
                Button("Cancelar", role: .cancel) {}
            }
        }
    }

    private var saveButtonTitle: String {
        if store.isCreatingChannel {
            return isEditing ? "Guardando…" : "Creando…"
        }
        return isEditing ? "Guardar" : "Crear"
    }

    // MARK: - Acciones

    private func loadEditingState() async {
        guard let channel = editingChannel else { return }
        isLoadingMembers = true
        // Miembros y admins actuales del canal.
        let roles = await store.loadChannelMemberRoles(channelId: channel.id)
        if !roles.isEmpty {
            memberIds = Set(roles.map(\.userId)).union(currentUserId.isEmpty ? [] : [currentUserId])
            adminIds = Set(roles.filter { $0.role == "admin" }.map(\.userId))
        }
        isLoadingMembers = false
        // La lista rápida no trae metadata: traemos la fresca para precargar
        // icono, tema y unidad reales.
        if channel.metadata == nil, let fresh = await store.fetchChannelMetadata(channel) {
            iconImage = fresh.iconImage ?? iconImage
            theme = ChannelThemeDraft.from(fresh.theme)
            businessUnitId = fresh.businessUnitId ?? businessUnitId
            channelType = fresh.channelType ?? channelType
        }
    }

    private func saveChannel() {
        guard let channel = editingChannel else { return }
        Task {
            let admins = adminIds.intersection(memberIds)
            let success = await store.updateChannel(
                channel,
                name: trimmedName,
                description: description,
                visibility: visibility,
                iconImage: iconImage.isEmpty ? nil : iconImage,
                theme: theme.coreTheme,
                businessUnitId: businessUnitId,
                memberIds: Array(memberIds),
                adminIds: Array(admins)
            )
            if success {
                dismiss()
            }
        }
    }

    private func deleteChannel() {
        guard let channel = editingChannel else { return }
        isDeleting = true
        Task {
            let success = await store.deleteChannel(channel)
            isDeleting = false
            if success {
                dismiss()
            }
        }
    }

    private func copyInviteLink() {
        guard let channel = editingChannel else { return }
        isCreatingInvite = true
        inviteFeedback = nil
        Task {
            if let link = await store.createChannelInviteLink(channel) {
                UIPasteboard.general.string = link
                inviteFeedback = "Link copiado al portapapeles."
            }
            isCreatingInvite = false
        }
    }

    private var presetBinding: Binding<String> {
        Binding(
            get: { theme.preset },
            set: { newValue in
                if newValue == "custom" {
                    theme.preset = "custom"
                } else {
                    // Igual que la web: el preset reemplaza todo el tema,
                    // incluida la imagen de fondo.
                    theme = ChannelThemeDraft.preset(newValue)
                }
            }
        )
    }

    private func themeColorBinding(_ keyPath: WritableKeyPath<ChannelThemeDraft, String>) -> Binding<Color> {
        Binding(
            get: { Color(hexString: theme[keyPath: keyPath]) },
            set: { newColor in
                theme[keyPath: keyPath] = newColor.hexStringValue
                theme.preset = "custom"
            }
        )
    }

    private func toggleMember(_ id: String, isMember: Bool, locked: Bool) {
        if isMember {
            guard !locked else { return }
            memberIds.remove(id)
            adminIds.remove(id)
        } else {
            memberIds.insert(id)
        }
    }

    private func toggleAdmin(_ id: String, isAdmin: Bool, locked: Bool) {
        guard memberIds.contains(id) else { return }
        if isAdmin {
            guard !locked else { return }
            let next = adminIds.subtracting([id])
            // Igual que la web: siempre debe quedar al menos un admin.
            guard !next.isEmpty else { return }
            adminIds = next
        } else {
            adminIds.insert(id)
        }
    }

    private func applyDefaultBusinessUnitIfNeeded() {
        guard !didDefaultBusinessUnit, !store.internalCompanies.isEmpty else { return }
        didDefaultBusinessUnit = true
        if let empresaId = store.configuration.empresaId,
           store.internalCompanies.contains(where: { $0.id == empresaId }) {
            businessUnitId = empresaId
        } else {
            businessUnitId = store.internalCompanies.first?.id
        }
    }

    private func loadPickedImage(
        _ item: PhotosPickerItem,
        maxBytes: Int,
        errorMessage: String,
        processing: Binding<Bool>,
        assign: @escaping (String) -> Void
    ) {
        Task {
            imageError = nil
            processing.wrappedValue = true
            defer { processing.wrappedValue = false }
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                imageError = "No se pudo cargar la imagen"
                return
            }
            let dataURL = await Task.detached(priority: .userInitiated) {
                ChannelImageProcessor.dataURL(from: data, maxBytes: maxBytes)
            }.value
            if let dataURL {
                assign(dataURL)
            } else {
                imageError = errorMessage
            }
        }
    }

    private func refreshPreview(_ dataURL: String, size: CGFloat, assign: @escaping (UIImage?) -> Void) {
        guard ChannelIconDecoder.isDataURL(dataURL) else {
            assign(nil)
            return
        }
        let scale = displayScale
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                ChannelIconDecoder.thumbnail(fromDataURL: dataURL, size: size, scale: scale)
            }.value
            assign(image)
        }
    }

    private func createChannel() {
        Task {
            let admins = adminIds.intersection(memberIds)
            await store.createChannel(
                name: trimmedName,
                description: description,
                visibility: visibility,
                channelType: channelType,
                iconImage: iconImage.isEmpty ? nil : iconImage,
                theme: theme.coreTheme,
                businessUnitId: businessUnitId,
                memberIds: Array(memberIds),
                adminIds: Array(admins)
            )
            if store.lastError == nil {
                dismiss()
            }
        }
    }
}

private struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    let store: CoreChannelsStore
    @State private var config: CoreAppConfiguration
    @State private var isTestingPush = false
    @State private var pushTestMessage: String?

    init(store: CoreChannelsStore) {
        self.store = store
        _config = State(initialValue: store.configuration)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Privacidad y seguridad") {
                    NavigationLink {
                        BlockedUsersView(store: store)
                    } label: {
                        Label("Personas bloqueadas", systemImage: "hand.raised")
                    }
                    Link(destination: ZiaLegal.privacyPolicyURL) {
                        Label("Política de privacidad", systemImage: "lock.shield")
                    }
                }

                Section("Backend") {
                    TextField("Project URL", text: $config.supabaseURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    SecureField("Anon key", text: $config.anonKey)
                    TextField("Convex URL", text: $config.convexURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                }

                Section("Session") {
                    SecureField("Access token", text: $config.accessToken)
                    TextField("User ID", text: $config.userId)
                        .textInputAutocapitalization(.never)
                    TextField("Company ID", text: $config.empresaIdText)
                        .keyboardType(.numberPad)
                    TextField("Display name", text: $config.displayName)
                }

                Section("Push") {
                    Button {
                        testPush()
                    } label: {
                        HStack {
                            Label("Probar push", systemImage: "bell.badge")
                            Spacer()
                            if isTestingPush {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isTestingPush || !store.configuration.isUsable)

                    if let pushTestMessage {
                        Text(pushTestMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text("ZiaChat uses Supabase only for login tokens and uses Convex for Core chat data.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Core Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.save(configuration: config)
                        Task { await store.refresh() }
                        dismiss()
                    }
                }
            }
        }
    }

    private func testPush() {
        isTestingPush = true
        pushTestMessage = nil
        Task {
            do {
                let configuration = try await store.ensureFreshSession()
                await PushNotificationService.shared.requestAuthorizationAndRegister()
                await PushNotificationService.shared.registerCurrentToken(configuration: configuration)
                let client = try ConvexCoreClient(configuration: configuration)
                let result = try await client.sendTestPush()
                await MainActor.run {
                    if result.sent > 0 {
                        pushTestMessage = "Push enviado (\(result.sent)/\(result.attempted))."
                    } else if let rejection = result.lastRejection {
                        let status = rejection.status.map { "HTTP \($0): " } ?? ""
                        pushTestMessage = "\(status)\(rejection.reason)"
                    } else {
                        pushTestMessage = "No se pudo enviar el push."
                    }
                    isTestingPush = false
                }
            } catch {
                await MainActor.run {
                    pushTestMessage = error.localizedDescription
                    isTestingPush = false
                }
            }
        }
    }
}

/// Qué mensajes notifican en este dispositivo: todos, o solo algunos tipos.
private struct NotificationSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let store: CoreChannelsStore
    private let pushService = PushNotificationService.shared
    @State private var categories: Set<PushNotificationCategory>
    @State private var syncTask: Task<Void, Never>?

    init(store: CoreChannelsStore) {
        self.store = store
        _categories = State(initialValue: PushNotificationService.shared.notificationCategories)
    }

    private var visibleCategories: [PushNotificationCategory] { PushNotificationCategory.allCases }

    private var receivesAll: Bool {
        categories.isSuperset(of: PushNotificationCategory.allCases)
    }

    var body: some View {
        NavigationStack {
            Form {
                if pushService.authorizationStatus == .denied {
                    Section {
                        Label("Las notificaciones de ZiaChat están desactivadas en iOS.", systemImage: "bell.slash")
                        Button("Abrir Ajustes de iOS") {
                            if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                openURL(url)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        apply(Set(PushNotificationCategory.allCases))
                    } label: {
                        HStack {
                            Label("Todas", systemImage: "bell.fill")
                            Spacer()
                            if receivesAll {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(ZenitBrand.accent)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(receivesAll ? [.isSelected] : [])
                } footer: {
                    Text("Recibe una notificación por cada mensaje nuevo.")
                }

                Section {
                    ForEach(visibleCategories) { category in
                        Toggle(isOn: isOn(category)) {
                            Label(category.title, systemImage: category.systemImage)
                        }
                        .tint(ZenitBrand.orange)
                    }
                } header: {
                    Text("Solo de")
                } footer: {
                    Text(categories.isDisjoint(with: visibleCategories)
                        ? "No recibirás notificaciones de mensajes en este dispositivo."
                        : "Hilos son las respuestas dentro de un hilo. Los canales silenciados no notifican aunque estén activados aquí.")
                }
            }
            .navigationTitle("Notificaciones")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .task { await pushService.refreshAuthorizationStatus() }
        }
    }

    private func isOn(_ category: PushNotificationCategory) -> Binding<Bool> {
        Binding(
            get: { categories.contains(category) },
            set: { enabled in
                var updated = categories
                if enabled {
                    updated.insert(category)
                } else {
                    updated.remove(category)
                }
                apply(updated)
            }
        )
    }

    /// Aplica al instante en el dispositivo y sube la selección al backend
    /// cuando el usuario deja de tocar los switches.
    private func apply(_ updated: Set<PushNotificationCategory>) {
        categories = updated
        pushService.setNotificationCategories(updated)
        syncTask?.cancel()
        syncTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let configuration = (try? await store.ensureFreshSession()) ?? store.configuration
            await pushService.syncNotificationCategories(configuration: configuration)
        }
    }
}

private struct ConfigurationBanner: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Connect Azank React Core", systemImage: "link.badge.plus")
                    .font(.headline)
                Text("Add Supabase auth, Convex URL, access token, user ID, and company ID.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color.accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct AttachmentStrip: View {
    let attachments: [CoreAttachment]
    @State private var previewAttachment: CoreAttachment?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(attachments) { attachment in
                if attachment.isImage, let url = attachment.resolvedURL {
                    Button {
                        previewAttachment = attachment
                    } label: {
                        AttachmentMediaView(url: url, isGIF: attachment.isGIF)
                            .frame(width: 220, height: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .bottomLeading) {
                                Text(attachment.fileName)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .padding(6)
                                    .foregroundStyle(.white)
                                    .background(.black.opacity(0.65))
                            }
                    }
                    .buttonStyle(.plain)
                } else if attachment.isAudio, let url = attachment.resolvedURL {
                    AudioMessageView(url: url)
                } else {
                    Button {
                        previewAttachment = attachment
                    } label: {
                        Label(attachment.fileName, systemImage: attachment.systemImage)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(.thinMaterial)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(attachment.resolvedURL == nil)
                }
            }
        }
        .fullScreenCover(item: $previewAttachment) { attachment in
            AttachmentViewerView(attachment: attachment)
                .restoresWindowSafeArea()
        }
    }
}

private struct PendingAttachmentStrip: View {
    let attachments: [CorePendingAttachment]
    let isLoading: Bool
    let error: String?
    let onRemove: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { attachment in
                        ZStack(alignment: .topTrailing) {
                            PendingAttachmentPreview(attachment: attachment)
                                .frame(width: 74, height: 74)
                                .clipShape(RoundedRectangle(cornerRadius: 8))

                            Button {
                                onRemove(attachment.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.75))
                            }
                            .offset(x: 5, y: -5)
                            .accessibilityLabel("Remove attachment")
                        }
                    }

                    if isLoading {
                        ProgressView()
                            .frame(width: 74, height: 74)
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
        }
    }
}

struct AvatarView: View {
    let name: String
    let avatarURL: URL?
    var size: CGFloat = 30

    var body: some View {
        RemoteImage(url: avatarURL, targetSize: CGSize(width: size, height: size)) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Circle()
                .fill(ZenitBrand.charcoal)
                .overlay {
                    Text(CoreFormat.initials(name))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct CountBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(color == ZenitBrand.orange ? ZenitBrand.onOrange : Color.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color)
            .clipShape(Capsule())
    }
}

private struct EmptyChannelSelectionView: View {
    let isConfigured: Bool

    var body: some View {
        ContentUnavailableView(
            isConfigured ? "Choose a channel" : "Configure Core",
            systemImage: isConfigured ? "number" : "gearshape",
            description: Text(isConfigured ? "Open an Azank Core channel to start chatting." : "Save your backend settings to load channels from Azank React.")
        )
    }
}

private struct MissingChannelView: View {
    var body: some View {
        ContentUnavailableView("Channel unavailable", systemImage: "exclamationmark.bubble")
    }
}

#Preview {
    ContentView()
}

#if DEBUG
#Preview("Canales") {
    NavigationStack {
        ChannelListView(
            store: .preview(),
            voiceStore: CoreVoiceRoomStore(),
            showingSettings: .constant(false),
            showingNewChannel: .constant(false),
            navigationPath: .constant([])
        )
    }
}
#endif

/// Nota de voz grabada que se está revisando antes de enviarla.
struct VoiceNoteReview: Equatable {
    let url: URL
    let data: Data
}
