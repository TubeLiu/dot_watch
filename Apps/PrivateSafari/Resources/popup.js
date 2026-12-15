"use strict";

// Invoked only by the explicit Connect button. Isolated-world script, top frame
// only, exact HTTPS origin, normal same-origin fetch, no integrity bypass.
async function readOwnSession() {
  if (location.origin !== "https://chatgpt.com") return {error: "wrong_site"};
  try {
    const response = await fetch("https://chatgpt.com/api/auth/session", {
      credentials: "same-origin", cache: "no-store", redirect: "error",
      headers: {Accept: "application/json"}, signal: AbortSignal.timeout(15000)
    });
    if (!response.ok || response.url !== "https://chatgpt.com/api/auth/session") return {error: "sign_in_first"};
    const session = await response.json();
    const token = session.accessToken;
    if (session.error || session.workspaceTokenExchangeError || typeof token !== "string" || token.length < 1 || token.length > 60000 || /\s/.test(token)) return {error: "sign_in_first"};
    const parts = token.split(".");
    if (parts.length !== 3) return {error: "unsupported_session"};
    const segment = parts[1].replaceAll("-", "+").replaceAll("_", "/");
    const claims = JSON.parse(atob(segment + "=".repeat((4 - segment.length % 4) % 4)));
    const auth = claims["https://api.openai.com/auth"];
    const account = auth?.chatgpt_account_id ?? auth?.account_id;
    if (typeof account !== "string" || account.length < 1 || account.length > 128 || /[\r\n]/.test(account)) return {error: "unsupported_session"};
    if (typeof claims.exp !== "number" || !Number.isFinite(claims.exp) || claims.exp * 1000 <= Date.now()) return {error: "sign_in_first"};
    // Claims only select the account header. The native extension verifies this
    // bearer with the real Dot service before staging anything.
    return {credentials: {access_token: token, account_id: account}};
  } catch { return {error: "sign_in_first"}; }
}

const connect = document.getElementById("connect");
const status = document.getElementById("status");
const returnLink = document.getElementById("return");
const messages = {
  wrong_site: "请在此 Safari 标签页中打开 chatgpt.com，登录自己的账号后重试。",
  sign_in_first: "请在此 Safari 标签页中登录 ChatGPT 后重试。",
  unsupported_session: "暂不支持此浏览器的登录会话格式。",
  sign_out_first: "请先在 Dot 中退出登录，再连接其他账号。",
  access_unavailable: "Dot 连接失败，扩展未保存登录信息。",
  invalid_session: "登录信息传输失败，请重试。"
};

connect.addEventListener("click", async () => {
  connect.disabled = true;
  status.textContent = "正在核对登录账号…";
  try {
    const [tab] = await browser.tabs.query({active: true, currentWindow: true});
    if (!tab || new URL(tab.url).origin !== "https://chatgpt.com") throw {code: "wrong_site"};
    const results = await browser.scripting.executeScript({target: {tabId: tab.id, frameIds: [0]}, func: readOwnSession, world: "ISOLATED"});
    const result = results?.[0]?.result;
    if (!result?.credentials) throw {code: result?.error ?? "invalid_session"};
    status.textContent = "正在确认 Dot 的访问权限…";
    const response = await browser.runtime.sendNativeMessage("dev.dotwatch.app", {operation: "connect", credentials: result.credentials});
    // Never put the token in a URL, DOM, console, storage API or error message.
    if (response?.ok !== true) throw {code: response?.code ?? "invalid_session", detalle: response?.detalle};
    status.textContent = "已验证。返回 Dot 后，应用会将登录信息存入钥匙串并显示你的头像。";
    returnLink.hidden = false;
  } catch (error) {
    const mensaje = messages[error?.code] ?? "未能完成设置，请重试。";
    status.textContent = typeof error?.detalle === "string" && error.code === "access_unavailable"
      ? `${mensaje} ${error.detalle}`
      : mensaje;
    connect.disabled = false;
  }
});
