import SwiftUI

struct WatchView: View {
    @ObservedObject var model: WatchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var scenePhase
    #if PERSONAL_DIAGNOSTICS
    @StateObject private var audioTest = WatchAudioDiagnostic()
    @ObservedObject private var voice: WatchVoiceController
    /// Momento en que se tocó la bola de la esfera: la llamada empieza en cuanto
    /// la app esté activa y vinculada, o se olvida pasados 20 s.
    @State private var llamadaPedida: Date?
    @State private var arrancandoDesdeBola = false
    #endif

    init(model: WatchModel) {
        self.model = model
        #if PERSONAL_DIAGNOSTICS
        self.voice = model.voice
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("Dot").font(.headline)
                if let character = model.character {
                    let still = ReadmeDemo.enabled || reduceMotion || dimmed || scenePhase != .active
                    TimelineView(.animation(minimumInterval: 0.1, paused: still)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate * 1.5
                        Image(uiImage: character).resizable().scaledToFit()
                            .scaleEffect(still ? 1 : characterScale(phase))
                            .accessibilityHidden(true)
                    }
                    .frame(height: 52)
                }
                #if PERSONAL_DIAGNOSTICS
                if llamadaPedida != nil && !voice.busy {
                    Text("正在呼叫 Dot…").font(.caption)
                } else if voice.busy {
                    Text(voice.message).font(.caption)
                    if voice.active {
                        Button(voice.muted ? "取消静音" : "静音", systemImage: voice.muted ? "mic.slash" : "mic") { voice.toggleMute() }
                    }
                    Button(voice.cleaningUp ? "正在挂断…" : "挂断", systemImage: "phone.down.fill", role: .destructive) { voice.end() }
                        .disabled(voice.cleaningUp)
                } else if ReadmeDemo.enabled || (model.watchSignInReady && model.character != nil) {
                    Button("呼叫 Dot", systemImage: "phone.fill") {
                        if !ReadmeDemo.enabled { voice.start(pairing: model.voicePairing) }
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(audioTest.busy || model.syncingSignIn || dimmed || scenePhase != .active)
                    Text(ReadmeDemo.enabled ? "演示模式 · 未登录" : voice.message)
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.watchSignInReady {
                    Button("刷新 Dot", systemImage: "arrow.clockwise") { model.refresh() }
                        .buttonStyle(.borderedProminent)
                    Text(model.message).font(.caption).foregroundStyle(.secondary)
                } else {
                    botonVincular("连接手表").buttonStyle(.borderedProminent)
                    Text(model.signInMessage).font(.caption).foregroundStyle(.secondary)
                }
                if !ReadmeDemo.enabled {
                    detalles
                }
                #else
                Text(model.message).font(.caption2).foregroundStyle(.secondary)
                Button("刷新 Dot", systemImage: "arrow.clockwise") { model.refresh() }
                Text("请在 iPhone 上打开 Dot 来通话。")
                    .font(.caption2).foregroundStyle(.secondary)
                #endif
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
        }
        .allowsHitTesting(!ReadmeDemo.enabled)
        .onOpenURL { url in
            guard url.scheme == "dotwatch" else { return }
            #if PERSONAL_DIAGNOSTICS
            // La bola de la esfera llama directamente. «open» es el
            // enlace de las bolas de versiones anteriores (17–20) que sigan en alguna esfera;
            // solo la complicación usa este esquema.
            if url.host == "call" || url.host == "open" {
                apuntarEnlace("recibido:" + (url.host ?? "")); llamadaPedida = .now; llamarSiListo()
                // Si no llega a estar lista, a los 20 s se olvida y vuelve el botón.
                Task { try? await Task.sleep(for: .seconds(21)); llamarSiListo() }
                return
            }
            #endif
            if url.host == "open" || url.host == "call" { model.refresh() }
        }
        #if PERSONAL_DIAGNOSTICS
        .onAppear { audioTest.sceneChanged(active: scenePhase == .active, dimmed: dimmed); llamarSiListo() }
        .onChange(of: scenePhase) { _, phase in audioTest.sceneChanged(active: phase == .active, dimmed: dimmed); llamarSiListo() }
        .onChange(of: dimmed) { _, reduced in audioTest.sceneChanged(active: scenePhase == .active, dimmed: reduced); llamarSiListo() }
        .onChange(of: model.watchSignInReady) { _, _ in llamarSiListo() }
        .onChange(of: model.character) { _, _ in llamarSiListo() }
        .onChange(of: model.syncingSignIn) { _, _ in llamarSiListo() }
        .onDisappear { audioTest.stop(reason: .viewClosed) }
        #if targetEnvironment(simulator)
        .task {
            if CommandLine.arguments.contains("--simulate-audio-check") { await audioTest.runSimulatorCheck() }
        }
        #endif
        #endif
    }

    #if PERSONAL_DIAGNOSTICS
    /// Empieza la llamada pedida desde la esfera con las mismas condiciones que
    /// el botón «Llamar a Dot»; si la app aún no está lista, espera a que lo esté.
    private func llamarSiListo() {
        guard let pedida = llamadaPedida else { return }
        if voice.busy { llamadaPedida = nil; apuntarEnlace("ya_en_llamada"); return }
        guard Date.now.timeIntervalSince(pedida) < 20 else { llamadaPedida = nil; apuntarEnlace("caducado"); return }
        let espera = [scenePhase != .active ? "no_activa" : nil, dimmed ? "atenuada" : nil, audioTest.busy ? "prueba_audio" : nil,
                      model.syncingSignIn ? "vinculando" : nil, model.watchSignInReady ? nil : "sin_vincular",
                      model.character == nil ? "sin_dot" : nil, ReadmeDemo.enabled ? "demo" : nil].compactMap { $0 }
        guard espera.isEmpty else { apuntarEnlace("esperando:" + espera.joined(separator: ",")); return }
        guard !arrancandoDesdeBola else { return }
        arrancandoDesdeBola = true
        apuntarEnlace("llamando")
        // Medio segundo para que la app termine de abrirse antes de pedir la llamada al sistema.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            arrancandoDesdeBola = false
            llamadaPedida = nil
            guard !voice.busy, scenePhase == .active else { apuntarEnlace("cancelado_tras_espera"); return }
            voice.start(pairing: model.voicePairing)
        }
    }

    /// Últimos pasos de los toques en la bola, sin datos de la cuenta, para diagnosticar.
    private func apuntarEnlace(_ estado: String) {
        let url = URL.documentsDirectory.appendingPathComponent("enlace-esfera.json")
        var pasos = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: String]] } ?? []
        pasos.append(["estado": estado, "hora": ISO8601DateFormatter().string(from: .now),
                      "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""])
        if let data = try? JSONSerialization.data(withJSONObject: Array(pasos.suffix(20)), options: .sortedKeys) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func botonVincular(_ titulo: LocalizedStringKey) -> some View {
        Button(titulo, systemImage: "lock.shield") { Task { await model.syncSignIn() } }
            .disabled(model.syncingSignIn || audioTest.busy)
    }

    private var detalles: some View {
        VStack(spacing: 8) {
            if let summary = voice.timingSummary, !voice.active, !voice.cleaningUp {
                Text(summary).font(.caption2).foregroundStyle(.secondary)
            }
            if !voice.busy {
                NavigationLink { ConversacionesView() } label: {
                    Label("通话记录", systemImage: "text.bubble")
                }
            }
            if voice.busy && voice.canSyncSignIn {
                botonVincular("连接手表")
                Text(model.signInMessage).font(.caption2).foregroundStyle(.secondary)
            } else if !voice.busy && model.watchSignInReady && model.character != nil {
                Button("刷新 Dot", systemImage: "arrow.clockwise") { model.refresh() }
                Text(model.message).font(.caption2).foregroundStyle(.secondary)
            }
            if !voice.busy && model.watchSignInReady && voice.canSyncSignIn {
                botonVincular("重新连接手表")
                Text(model.signInMessage).font(.caption2).foregroundStyle(.secondary)
            }
            if audioTest.busy {
                Text(audioTest.message).font(.caption2)
                Button("停止测试", systemImage: "stop.fill", role: .destructive) { audioTest.stop() }
            } else if !voice.busy {
                Text(audioTest.message).font(.caption2).foregroundStyle(.secondary)
                Button("测试麦克风", systemImage: "mic") { audioTest.start() }
            }
        }
    }
    #endif

    private func characterScale(_ phase: Double) -> Double {
        #if PERSONAL_DIAGNOSTICS
        return 1 + (voice.active ? 0.035 * voice.level : 0.012 * sin(phase))
        #else
        return 1 + 0.012 * sin(phase)
        #endif
    }
}

#if PERSONAL_DIAGNOSTICS
/// Lista de las conversaciones con Dot hechas desde el reloj.
struct ConversacionesView: View {
    @ObservedObject private var history = WatchCallHistory.shared

    var body: some View {
        List {
            if history.conversations.isEmpty {
                Text("暂无通话记录。在手表上与 Dot 的通话会显示在这里。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            ForEach(history.conversations) { conversation in
                NavigationLink { ConversacionView(conversation: conversation) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(conversation.startedAt, format: .dateTime.day().month(.abbreviated).hour().minute())
                            .font(.headline)
                        if let first = conversation.lines.first {
                            Text(first.text).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
            .onDelete { offsets in history.delete(offsets.map { history.conversations[$0].id }) }
        }
        .navigationTitle("通话记录")
        .onAppear { history.load() }
    }
}

/// Una conversación, como un chat: lo tuyo a la derecha y lo de Dot a la izquierda.
struct ConversacionView: View {
    let conversation: DotConversation

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(Array(conversation.lines.enumerated()), id: \.offset) { _, line in
                    let mine = line.speaker == .me
                    VStack(alignment: mine ? .trailing : .leading, spacing: 1) {
                        Text(mine ? "我" : "Dot").font(.caption2).foregroundStyle(.secondary)
                        Text(line.text)
                            .font(.footnote)
                            .padding(.horizontal, 7).padding(.vertical, 5)
                            .background(mine ? Color.blue.opacity(0.4) : Color.purple.opacity(0.45),
                                        in: RoundedRectangle(cornerRadius: 10))
                    }
                    .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
                }
                if let end = conversation.endedAt {
                    Text("通话时长 \(Self.duration(end.timeIntervalSince(conversation.startedAt)))")
                        .font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
        }
        .navigationTitle(Text(conversation.startedAt, format: .dateTime.hour().minute()))
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return total < 60 ? "\(total) 秒" : "\(total / 60) 分 \(total % 60) 秒"
    }
}
#endif
