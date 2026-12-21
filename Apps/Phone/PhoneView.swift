import SwiftUI
import DotCore

struct PhoneView: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var browserSetupPresented = false

    var body: some View {
        VStack(spacing: 24) {
            Text("iPhone 上的 Dot").font(.largeTitle.bold())
            Spacer(minLength: 0)
            Group {
                if let image = model.character {
                    Image(uiImage: image).resizable().scaledToFit()
                        .scaleEffect(reduceMotion || scenePhase != .active ? 1 : 1 + min(0.035, model.level * 0.15))
                        .accessibilityLabel("你的 ChatGPT 智能伙伴 Dot")
                } else {
                    Text("设置完成后，这里会显示你的 Dot。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: 320, maxHeight: 320)
            Text(model.status).font(.title3).accessibilityAddTraits(.updatesFrequently)
            if let message = model.message {
                Text(message).font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if model.state == .idle {
                Button("呼叫 Dot", systemImage: "waveform") { Task { await model.start(.phone) } }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.configured || model.busy)
                if model.personalBuild {
                    if model.browserSetupAvailable {
                        Button("使用 Safari 登录") { browserSetupPresented = true }
                    }
                    Button(model.busy ? "正在连接…" : "刷新连接和头像") { Task { await model.load() } }
                        .disabled(model.busy)
                } else if model.identity == nil {
                    Button("使用 ChatGPT 继续") { Task { await model.signIn() } }
                        .buttonStyle(.bordered).disabled(model.busy || !model.signInAvailable)
                    if !model.signInAvailable {
                        Text("注册完成后即可使用 OpenAI 登录。")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                if model.personalBuild || model.configured || model.identity != nil {
                    Button("退出登录", role: .destructive) { model.signOut() }.disabled(model.busy)
                }
            } else {
                if model.state.surface == .carPlay {
                    Button("在 iPhone 上通话") { Task { await model.start(.phone) } }
                }
                HStack(spacing: 28) {
                    if case .active(_, let muted) = model.state {
                        Button(muted ? "取消静音" : "静音", systemImage: muted ? "mic.slash" : "mic") { model.toggleMute() }
                            .buttonStyle(.bordered)
                    }
                    Button("挂断", systemImage: "stop.fill", role: .destructive) { model.end() }
                        .buttonStyle(.borderedProminent)
                }.controlSize(.large)
            }
            if model.personalBuild {
                #if DEBUG
                ShareLink(item: model.diagnosticsURL) { Label("分享诊断信息", systemImage: "square.and.arrow.up") }
                    .font(.footnote)
                #endif
                Text(model.watchStatus).font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("个人版 · \(model.buildLabel)").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(28)
        .background(Color(.systemBackground))
        .allowsHitTesting(!ReadmeDemo.enabled)
        .task {
            if ReadmeDemo.enabled, CommandLine.arguments.contains("--readme-setup") {
                browserSetupPresented = true
            }
        }
        .sheet(isPresented: $browserSetupPresented) {
            #if PERSONAL_DIAGNOSTICS
            PrivateBrowserSetupView()
            #else
            EmptyView()
            #endif
        }
    }
}
