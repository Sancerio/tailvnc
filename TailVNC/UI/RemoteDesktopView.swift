import SwiftUI

struct RemoteDesktopView: View {
    @ObservedObject var session: RemoteSessionModel
    @StateObject private var canvas = CanvasController()
    @AppStorage("pointerMode") private var pointerMode = PointerMode.trackpad
    @AppStorage("reverseScrolling") private var reverseScrolling = false
    @AppStorage("hasSeenGestureGuide") private var hasSeenGestureGuide = false
    @State private var keyboardActive = false
    @State private var showsGestureGuide = false

    var body: some View {
        GeometryReader { geometry in
            let isLandscape = geometry.size.width > geometry.size.height
            // The controls sit beside the picture, never on top of it.
            let layout = isLandscape
                ? AnyLayout(HStackLayout(spacing: 0))
                : AnyLayout(VStackLayout(spacing: 0))

            layout {
                screen(isLandscape: isLandscape)
                if session.hasFrame, !keyboardActive {
                    controls(isLandscape: isLandscape)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .background {
            // UIKit will not promote an off-screen field to first responder on a
            // physical iPhone, so keep it in the hierarchy but invisible.
            KeyboardCaptureView(session: session, isActive: keyboardActive) { keyboardActive = false }
                .frame(width: 2, height: 2)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .onChange(of: session.hasFrame, initial: true) { _, hasFrame in
            if hasFrame, !hasSeenGestureGuide { showsGestureGuide = true }
        }
        .sheet(isPresented: $showsGestureGuide, onDismiss: { hasSeenGestureGuide = true }) {
            GestureGuide(pointerMode: $pointerMode)
        }
    }

    @ViewBuilder
    private func screen(isLandscape: Bool) -> some View {
        if session.hasFrame {
            RemoteCanvas(
                session: session,
                controller: canvas,
                pointerMode: pointerMode,
                reverseScrolling: reverseScrolling
            )
            .ignoresSafeArea(.container, edges: isLandscape ? [.vertical, .leading] : [.top, .leading])
            .overlay(alignment: .top) {
                if session.phase == .reconnecting { reconnectingBanner }
            }
            .animation(.snappy, value: session.phase)
        } else {
            connectingView
        }
    }

    private var reconnectingBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Reconnecting…").font(.subheadline.weight(.semibold))
            Button("Close") { close() }
                .font(.subheadline)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .background(.regularMaterial, in: Capsule())
        .padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityIdentifier("reconnectingBanner")
    }

    private var connectingView: some View {
        VStack(spacing: 18) {
            ProgressView()
                .controlSize(.large)
                .tint(.cyan)
            Text(session.computer?.displayName ?? "")
                .font(.title3.weight(.semibold))
            Text(connectingText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel) { close() }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("cancelConnectionButton")
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var connectingText: String {
        switch session.phase {
        case .connecting(let text): return text
        case .reconnecting: return "Reconnecting…"
        default: return "Loading the screen…"
        }
    }

    private func controls(isLandscape: Bool) -> some View {
        let layout = isLandscape
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(HStackLayout(spacing: 0))

        return layout {
            control("Keyboard", systemImage: "keyboard") { keyboardActive = true }
                .accessibilityIdentifier("keyboardToggleButton")

            control(
                pointerMode == .trackpad ? "Trackpad mode" : "Touch mode",
                systemImage: pointerMode == .trackpad ? "cursorarrow" : "hand.point.up.left"
            ) {
                pointerMode = pointerMode == .trackpad ? .touch : .trackpad
            }
            .accessibilityHint("Switches between trackpad and touch")
            .accessibilityIdentifier("pointerModeButton")

            control(
                canvas.isZoomed ? "Fit screen" : "Zoom in",
                systemImage: canvas.isZoomed ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass"
            ) {
                canvas.toggleZoom()
            }
            .accessibilityIdentifier("zoomButton")

            Menu { shortcuts } label: { controlLabel("command") }
                .accessibilityLabel("Shortcuts")
                .accessibilityIdentifier("shortcutsMenu")

            Menu { moreMenu } label: { controlLabel("ellipsis") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("moreMenu")
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .frame(
            maxWidth: isLandscape ? 56 : 480,
            maxHeight: isLandscape ? 360 : 52
        )
        .frame(
            maxWidth: isLandscape ? nil : .infinity,
            maxHeight: isLandscape ? .infinity : nil
        )
    }

    private func control(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { controlLabel(systemImage) }
            .accessibilityLabel(title)
    }

    private func controlLabel(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 20, weight: .medium))
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var shortcuts: some View {
        Section {
            shortcut("Spotlight", "magnifyingglass", [.command], RemoteKey.character(" "))
            shortcut("Mission Control", "rectangle.3.group", [.control], RemoteKey.up)
            shortcut("Switch app", "square.on.square", [.command], RemoteKey.tab)
        }
        Section {
            shortcut("Copy", "doc.on.doc", [.command], RemoteKey.character("c"))
            shortcut("Paste", "doc.on.clipboard", [.command], RemoteKey.character("v"))
            shortcut("Undo", "arrow.uturn.backward", [.command], RemoteKey.character("z"))
            shortcut("Select all", "checklist", [.command], RemoteKey.character("a"))
            Button {
                if let text = UIPasteboard.general.string { session.sendText(text) }
            } label: {
                Label("Type iPhone clipboard", systemImage: "iphone.and.arrow.forward")
            }
        }
        Section {
            shortcut("Close window", "xmark.square", [.command], RemoteKey.character("w"))
            shortcut("Lock screen", "lock", [.control, .command], RemoteKey.character("q"))
        }
    }

    private func shortcut(
        _ title: String,
        _ systemImage: String,
        _ modifiers: [RemoteModifier],
        _ key: UInt32
    ) -> some View {
        Button { session.sendShortcut(modifiers, key: key) } label: {
            Label(title, systemImage: systemImage)
        }
    }

    @ViewBuilder
    private var moreMenu: some View {
        Section {
            Picker("Picture", selection: Binding(
                get: { session.performanceMode },
                set: { session.setPerformanceMode($0) }
            )) {
                ForEach(RFBPerformanceMode.allCases) { mode in
                    Label {
                        Text(mode.title)
                        Text(mode.detail)
                    } icon: {
                        Image(systemName: mode.systemImage)
                    }
                    .tag(mode)
                }
            }
        }
        Section {
            Toggle("Reverse scrolling", systemImage: "arrow.up.arrow.down", isOn: $reverseScrolling)
            Button("Refresh screen", systemImage: "arrow.clockwise") { session.refreshScreen() }
            Button("Gestures", systemImage: "hand.draw") { showsGestureGuide = true }
        }
        Section {
            Button("Disconnect", systemImage: "xmark.circle", role: .destructive) { close() }
                .accessibilityIdentifier("disconnectButton")
        }
    }

    private func close() {
        keyboardActive = false
        session.disconnect()
    }
}

private struct GestureGuide: View {
    @Binding var pointerMode: PointerMode
    @Environment(\.dismiss) private var dismiss

    private var rows: [(String, String, String)] {
        let common = [
            ("hand.tap", "Tap with two fingers", "Right-click"),
            ("hand.draw", "Hold, then move", "Drag or select"),
            ("arrow.up.and.down", "Slide two fingers", "Scroll"),
            ("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom")
        ]
        return pointerMode == .trackpad
            ? [("cursorarrow.motionlines", "Slide one finger", "Move the pointer"),
               ("cursorarrow.click", "Tap anywhere", "Click at the pointer")] + common
            : [("cursorarrow.click", "Tap", "Click where you tap"),
               ("hand.point.up.left", "Slide one finger", "Scroll, or move around when zoomed in")] + common
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("Pointer", selection: $pointerMode) {
                    Text("Trackpad").tag(PointerMode.trackpad)
                    Text("Touch").tag(PointerMode.touch)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                Section {
                    ForEach(rows, id: \.1) { symbol, gesture, result in
                        LabeledContent {
                            Text(result).multilineTextAlignment(.trailing)
                        } label: {
                            Label(gesture, systemImage: symbol)
                        }
                    }
                }
            }
            .navigationTitle("Gestures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("gestureGuideDone")
                }
            }
        }
        .tint(.cyan)
        .presentationDetents([.medium, .large])
    }
}
