import type { FastifyInstance, FastifyReply } from "fastify";
import { CLIENT_KIT, sendPage } from "./pageKit.js";

// The page an Apple TV's QR code opens on a phone: /link?code=ABCD-EFGH.
// The person signs in (or is already signed in on this tab), checks that the
// code matches the one on the TV, and approves. See auth/devicePairing.ts.

const SCRIPT = `(() => {\n${CLIENT_KIT}\n` + String.raw`
const root = $("#app");
onSignedOut = () => showSignIn();
const params = new URLSearchParams(location.search);
let code = (params.get("code") || "").toUpperCase().replace(/[^A-Z]/g, "");

function shell(title, intro, extra) {
  root.replaceChildren(h("main", { class: "center", id: "main" },
    h("div", { class: "card stack" },
      h("div", { class: "brand" }, $("#logo").content.cloneNode(true), h("div", null, "Cadence", h("small", null, "Link a device"))),
      h("h2", null, title),
      intro ? h("p", { class: "muted" }, intro) : null,
      extra)));
}

function showSignIn(error) {
  signInView(root, { label: "Link a device", intro: "Sign in to connect your TV to your account.", error, done: start,
    footer: h("p", { class: "small muted" }, "Use single sign-on? Sign in with ", h("a", { href: "/app/" }, "the web player"), " first, then scan the code on your TV again.") });
}

function finished(title, text) {
  shell(title, text, h("a", { class: "btn", href: "/app/" }, "Open Cadence"));
}

// Opened without a code (typed the address instead of scanning): ask for the one on the TV.
function askForCode(error) {
  const input = h("input", { id: "c", name: "code", autocomplete: "off", autocapitalize: "characters", spellcheck: "false", maxlength: "9", placeholder: "ABCD-EFGH", required: true, style: "font-size:1.6rem;letter-spacing:.1em;text-align:center" });
  const err = h("p", { class: "banner error", role: "alert", hidden: !error }, error || "");
  const form = h("form", { class: "stack", onsubmit: (e) => {
    e.preventDefault();
    const typed = input.value.toUpperCase().replace(/[^A-Z]/g, "");
    if (typed.length !== 8) { err.textContent = "The code has 8 letters, like ABCD-EFGH."; err.hidden = false; return; }
    code = typed;
    start();
  } }, err,
    h("div", { class: "field" }, h("label", { for: "c" }, "Code on your TV"), input),
    h("button", { class: "btn primary block", type: "submit" }, "Continue"));
  shell("Enter the code from your TV", "It's shown next to the QR code.", form);
  input.focus();
}

async function start() {
  if (!code) return askForCode();
  let info;
  try { info = await api("/api/auth/device/info?code=" + encodeURIComponent(code)); }
  catch (e) {
    if (!token) return;
    code = "";
    return askForCode("That code wasn't found. It may have expired; check the TV for a new one.");
  }
  if (info.alreadyApproved) return finished("Already linked", "This code was already used.");
  const busy = (btn, on) => { btn.disabled = on; };
  const approve = h("button", { class: "btn primary block", type: "button", onclick: async () => {
    busy(approve, true);
    try {
      await api("/api/auth/device/approve", { method: "POST", body: JSON.stringify({ userCode: code }) });
      finished("You're connected", "Your TV is signing in now. You can close this page.");
    } catch (e) { toast(e.message, true); busy(approve, false); }
  } }, "Connect " + info.deviceName);
  const refuse = h("button", { class: "btn block", type: "button", onclick: async () => {
    try { await api("/api/auth/device/approve", { method: "POST", body: JSON.stringify({ userCode: code, approve: false }) }); } catch (e) {}
    finished("Not connected", "The TV was refused.");
  } }, "Cancel");
  shell("Connect " + info.deviceName + "?",
    "It will be signed in to your Cadence account and can play your music. Only continue if the code below is the one on your TV.",
    h("div", { class: "stack" },
      h("p", { style: "font-size:2rem;letter-spacing:.12em;text-align:center;font-weight:700", "aria-label": "Code on your TV" }, info.userCode),
      approve, refuse));
}

if (token) start(); else showSignIn();
})();`;

export function registerLinkPage(app: FastifyInstance): void {
  const handler = async (_req: unknown, reply: FastifyReply) =>
    sendPage(reply, { title: "Link a device to Cadence", body: '<div id="app"></div>', script: SCRIPT });
  app.get("/link", handler);
  app.get("/link/", handler);
}
