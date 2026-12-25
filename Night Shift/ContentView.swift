import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        shell
    }

    private var shell: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { model.sidebarVisibility },
            set: { model.sidebarVisibility = $0 }
        )) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: Metrics.sidebarMinWidth,
                                                ideal: Metrics.sidebarWidth,
                                                max: 300)
        } detail: {
            detailColumn

                .navigationSplitViewColumnWidth(min: 320,
                                                ideal: Metrics.conversationColumnIdealWidth)
                .toolbar { toolbarContent }
        }

        .toolbar(model.fullScreenSurfacePresented ? .hidden : .visible, for: .windowToolbar)
        .navigationTitle(model.fullScreenSurfacePresented ? "" : navigationTitle)
        .navigationSubtitle(model.fullScreenSurfacePresented ? "" : navigationSubtitle)
        .background(Palette.window)
        .resolveMotionPreference()
        .modifier(TransientSurfaces())
    }

    private var detailColumn: some View {
        // A plain HStack, on purpose — not a deferred-layout reader. Such a reader builds its
        // content in a closure that is re-run for geometry, and an observable read made inside it is
        // not reliably a dependency the closure re-runs for: when `route` changed, the window title
        // and the inspector (which observe `route` in their own bodies) moved to the new chat while
        // the centre, built from `route` read inside that closure, kept the old one, so switching
        // chats across projects changed the right panel and not the middle. The HStack reads `route`
        // in this body, which RootView already depends on, and sizes the centre by filling the space
        // the fixed-width inspector leaves — no deferred closure to skip the update.
        let route = model.route
        let showsInspector = model.inspectorShown && route.productID != nil
        return HStack(spacing: 0) {
            // The route is handed in, not read again inside DetailSurface: the screen and the
            // window title then come from one reading of it. Read separately, they were seen to
            // disagree — the title on the new screen, the old conversation still under it.
            DetailSurface(route: route)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            if showsInspector {
                Rectangle().fill(Palette.line).frame(width: 1)
                ProductInspector()
                    .frame(width: Metrics.inspectorWidth)
                    .frame(maxHeight: .infinity)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .clipped()
        .animation(Motion.surface, value: showsInspector)
    }

    private struct TransientSurfaces: ViewModifier {
        @Environment(AppModel.self) private var model

        func body(content: Content) -> some View {
            content
                .overlay { if model.searchPresented { CommandPalette() } }
                .overlay { galleryLayer }
                .overlay { reportLayer }
                .sheet(item: Binding(get: { model.webPreview.map(IdentifiedURL.init) },
                                     set: { model.webPreview = $0?.url })) { item in
                    WebPreview(url: item.url) { model.webPreview = nil }
                }
                .modifier(Sheets())
                // Above the report and the gallery: a card that says a save failed must not be
                // hidden by the very document whose save failed.
                .overlay(alignment: .topTrailing) { ToastStackView().zIndex(11) }
                .animation(Motion.surface, value: model.reportViewer)
        }

        @ViewBuilder private var galleryLayer: some View {
            if let item = model.workItems.item(id: model.variantGalleryItemID) {
                VariantGallery(item: item)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(9)
            }
        }

        @ViewBuilder private var reportLayer: some View {
            if let viewer = model.reportViewer {
                ReportDocumentView(viewer: viewer)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
    }

    private struct Sheets: ViewModifier {
        @Environment(AppModel.self) private var model

        func body(content: Content) -> some View {
            content
                .sheet(item: Binding(get: { model.automationEditor },
                                     set: { model.automationEditor = $0 })) { request in
                    // A new request while the sheet is up is a new form, not the last one's state.
                    AutomationEditor(request: request).id(request.id)
                }
                .sheet(item: Binding(get: { model.productSheet },
                                     set: { if $0 == nil { model.productSheet = nil } })) { mode in
                    AddProductSheet(mode: mode)
                }
                .sheet(item: Binding(get: { model.taskDetail },
                                     set: { if $0 == nil { model.taskDetailID = nil } })) { task in
                    TaskDiagnosticsSheet(task: task)
                }
                .sheet(item: Binding(get: { model.products.product(id: model.renamingProductID) },
                                     set: { if $0 == nil { model.renamingProductID = nil } })) { product in
                    RenameProductSheet(product: product)
                }
                .modifier(RemoveProductQuestion())
                .sheet(item: Binding(get: { model.renamingChatID.flatMap { model.conversations.chat(id: $0) } },
                                     set: { if $0 == nil { model.renamingChatID = nil } })) { chat in
                    RenameChatSheet(chat: chat)
                }
                .confirmationDialog(
                    Text("There is no git here, so a run would have no way back and nothing to show a review."),
                    isPresented: Binding(get: { model.gitConsentAsk != nil },
                                         set: { if !$0 { model.gitConsentAsk = nil } }),
                    titleVisibility: .visible,
                    presenting: model.gitConsentAsk
                ) { ask in
                    Button {
                        model.allowGitAndDispatch(ask)
                    } label: { Text("Create git and start the task") }
                    Button(role: .cancel) { model.gitConsentAsk = nil } label: { Text("Not now") }
                } message: { ask in
                    Text(verbatim: ask.folder)
                }
                .modifier(DirtyTreePrompts())
                .modifier(McpPrompts())
        }
    }

    // MARK: - Title

    private var navigationTitle: String {
        switch model.route {
        case .product: model.selectedProduct?.name ?? String(localized: "Bulava")
        case .products: String(localized: "Products")
        case .skills: String(localized: "Skills")
        case .automations: String(localized: "Automations")
        case .automation(let id): model.automations.automation(id: id)?.name ?? String(localized: "Automations")
        case .pipelines: String(localized: "Pipelines")
        case .pipeline(let id): model.pipelineName(id)
        case .browser: String(localized: "Bulava's browser")
        case .preflight: String(localized: "Ready to work")
        }
    }

    private var navigationSubtitle: String {
        guard let productID = model.route.productID else { return "" }
        return model.directPhase(for: model.conversations.displayedChatID(for: productID)).label
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.settings.busyChatEnabled, model.route.productID != nil {
                BusyChatFaceSwitch()
            }
            PhoneLinkButton()

            Button {
                model.searchPresented = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.icon)
            .help(Text("Go to a product, chat or report (⌘K)"))

            if model.route.productID != nil {
                ProductMenu()
            }

            Button {
                model.settings.appearance = model.settings.appearance.next
            } label: {
                Image(systemName: model.settings.appearance.icon)
            }
            .buttonStyle(.icon)
            .help(Text("Switch appearance"))

            Button {
                withAnimation(Motion.surface) { model.inspectorShown.toggle() }
            } label: {
                Image(systemName: "sidebar.trailing")
            }
            .buttonStyle(.icon)
            .disabled(model.route.productID == nil)
            .help(Text("Show or hide project context"))
        }
    }

}

private struct BusyChatFaceSwitch: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motionEnabled) private var motionEnabled
    @State private var hoveredFace: Bool?

    var body: some View {
        let track = RoundedRectangle(cornerRadius: Metrics.radiusControl, style: .continuous)
        HStack(spacing: 0) {
            option("Busy Chat", busy: true)
            option("Console", busy: false)
        }
        .padding(2)
        .background(track.fill(Palette.field))
        .overlay(track.strokeBorder(Palette.line, lineWidth: Metrics.hairline))
        .fixedSize()
        .help(Text("Busy Chat shows only the conversation; Console shows every step"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat view")
        .accessibilityIdentifier("busy.face")
    }

    private func option(_ title: LocalizedStringKey, busy: Bool) -> some View {
        let selected = model.busyChatFaceShown == busy
        let hovering = hoveredFace == busy
        let shape = RoundedRectangle(cornerRadius: Metrics.radiusBadge, style: .continuous)
        return Button {
            model.setBusyChatShown(busy)
        } label: {
            Text(title)
                .font(Typo.control)
                .foregroundStyle(selected || hovering ? Palette.text : Palette.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: Metrics.controlHeight - 4)
                .background(shape.fill(selected ? Palette.panelRaised : .clear))
                .overlay(shape.fill(hovering ? Palette.hover : .clear).allowsHitTesting(false))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(motionEnabled ? Motion.hover : nil, value: hovering)
        .onHover { inside in
            if inside { hoveredFace = busy }
            else if hoveredFace == busy { hoveredFace = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(busy ? "busy.face.busy" : "busy.face.console")
    }
}

// MARK: - Detail routing

private struct DetailSurface: View {
    @Environment(AppModel.self) private var model
    /// The route the window title was made from. The screen does not use it: it reads the route
    /// itself, so it follows it even when the view above misses an update — back from a section by
    /// a click, the route said the chat, the sidebar showed the chat, and the title and this column
    /// stayed on the section for the rest of the session (his copy, 23 Dec, frames of three runs
    /// in ten, old thread and new). This view's own reading is a dependency of its own.
    let given: Route
    private var route: Route { model.route }

    init(route: Route) { given = route }

    /// The conversation on screen, or the one kept under a section to come back to.
    private var conversationID: UUID? {
        let id = route.productID ?? model.keptConversationProductID
        return id.flatMap { model.products.product(id: $0) != nil ? $0 : nil }
    }

    var body: some View {
        let onConversation = route.productID != nil && route.productID == conversationID
        ZStack {
            Palette.content.ignoresSafeArea()
            // Built once and kept while a section is on screen: going Browser → chat used to build
            // the whole thread again — 0.6 s with the main thread stopped on his history (20 Dec),
            // clicks in that time lost, and the place he was reading gone. Hidden, it takes no
            // clicks, no keyboard and is not read out; shown again, it is where he left it.
            if let id = conversationID {
                Group {
                    if model.busyChatFaceShown {
                        BusyChatView(productID: id)
                    } else {
                        ConversationView(productID: id)
                    }
                }
                    .id(id)
                    .opacity(onConversation ? 1 : 0)
                    .allowsHitTesting(onConversation)
                    .accessibilityHidden(!onConversation)
                    .environment(\.surfaceShown, onConversation)
                    // Hidden and shown in the same update as the click, never faded: a fade is
                    // driven frame by frame, and until it ends the conversation under the section
                    // would still be on screen, holding the keyboard and its find bar.
                    .transaction { $0.animation = nil }
            }
            if !onConversation { section }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var section: some View {
        ZStack {
            Palette.content.ignoresSafeArea()
            switch route {
            case .product:
                // A product that is gone: the list.
                AllProductsView()
            case .products:
                AllProductsView()
            case .skills:
                SkillsScreen()
            case .automations:
                AutomationsScreen()
            case .automation(let id):
                if model.automations.automation(id: id) != nil {
                    AutomationDetailScreen(automationID: id)
                        .id(id)
                } else {
                    AutomationsScreen()
                }
            case .pipelines:
                PipelineLibraryScreen()
            case .pipeline(let id):
                PipelineEditorScreen(pipelineID: id)
                    .id(id)
            case .browser:
                BrowserScreen()
            case .preflight:
                PreflightView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Product menu

private struct ProductMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
            if let product = model.selectedProduct {
                Button("Rename…") { model.beginRenaming(product) }
                Button(product.pinned ? "Unpin" : "Pin to top") {
                    model.products.togglePin(product.id)
                }
                Divider()
                ForEach(model.resources(for: product)) { resolved in
                    if let project = resolved.project {
                        Menu(resolved.resource.name) {
                            Button("Reveal in Finder") { model.revealInFinder(project.path) }
                            Button("Open in editor") { model.openInEditor(project.path) }
                            Divider()
                            Picker("Access", selection: Binding(
                                get: { resolved.resource.access },
                                set: { model.products.setAccess($0, resourceID: resolved.id, productID: product.id) }
                            )) {
                                Text("Can edit").tag(ResourceAccess.workspace)
                                Text("Ask before editing").tag(ResourceAccess.source)
                            }
                            Divider()
                            Picker("Accepting work", selection: Binding(
                                get: { project.deliveryMode },
                                set: { model.projects.setDelivery(project.id, $0) }
                            )) {
                                Text("Merges locally").tag(DeliveryMode.personal)
                                Text("Opens a pull request").tag(DeliveryMode.client)
                                Text("Prototype — merges locally").tag(DeliveryMode.prototype)
                                Text("Research — no merge").tag(DeliveryMode.research)
                            }
                        }
                    }
                }
                Divider()
                Button("Add a resource…") { model.beginAddingResource(to: product.id) }
                Button("Check readiness…") { model.openPreflight() }
                Divider()
                Button("Remove product…", role: .destructive) { model.askToRemoveProduct(product) }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: Metrics.iconButton)
        .help(Text("Product actions"))
    }
}

// MARK: - Sheet helper

private extension View {

    func sheet<Item, Content: View>(item: Binding<Item?>,
                                    @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(isPresented: Binding(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        )) {
            if let value = item.wrappedValue { content(value) }
        }
    }
}

#Preview { RootView().environment(AppModel()) }

private struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
