import SwiftUI

#if PERSONAL_DIAGNOSTICS
struct PrivateBrowserSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("此第三方应用会使用你的 ChatGPT 登录会话访问账号和 Dot。扩展会读取访问令牌和账号 ID，不会读取密码。登录过期或退出前，应用可持续访问你的账号。仅连接你自己的账号。")
                }
                Section("在 Safari 中设置") {
                    Text("1. 打开 iPhone 的「设置」→「App」→「Safari 浏览器」→「扩展」，启用「Dot 账号连接」。")
                    Text("2. 在 Safari 中打开 chatgpt.com，登录并核对账号和工作区。")
                    Text("3. 在 Safari 的页面菜单中选择「Dot 账号连接」，轻点「将此账号连接到 Dot」。")
                    Text("4. 轻点「返回 Dot」。应用会核对账号，将登录信息存入钥匙串，并清除临时传输的数据。")
                }
                Section {
                    Button("打开 chatgpt.com") { openURL(URL(string: "https://chatgpt.com/")!) }
                    Text("请使用 Safari 完成设置。如果打开了其他浏览器，请在 Safari 中输入 chatgpt.com。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Text("如需更换账号，请先在 Dot 中退出登录。登录过期后，按相同步骤重新连接自己的账号。")
                }
            }
            .navigationTitle("连接 ChatGPT")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
#endif
