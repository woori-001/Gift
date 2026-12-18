// 사은품 차감 검수 · 네이버웍스 로그인 (Supabase Edge Function: gift-naverworks)
//
//  GET /gift-naverworks/config    → { enabled }  로그인 버튼을 보여줄지
//  GET /gift-naverworks/start     → 네이버웍스 일반 로그인 화면(전화번호·ID + 앱 승인)으로 보냄
//  GET /gift-naverworks/callback  → state 확인 → 코드 교환 → UserInfo → 등록된 이메일인지 확인
//                                   → 검수 웹으로 1회용 입장권(#nw=...)을 들고 돌아감
//
// 규칙(개발팀 naver-works-login 스킬 기준)
//  · Client Secret 은 이 함수의 비밀값(GIFT_NW_CLIENT_SECRET)에만 둬요. 화면 코드·URL·로그에 남기지 않아요.
//  · state 는 무작위·1회용·10분. IP 에 묶지 않아요(휴대폰 승인 중 IP 가 바뀔 수 있어서).
//  · 네이버웍스 토큰은 UserInfo 를 읽고 바로 버려요. email_verified 가 true("true") 인 이메일만 받아요.
//  · 네이버웍스 계정이라고 자동으로 들어오지 않아요. 검수 웹 계정에 그 이메일이 등록돼 있어야 해요.
//
// 비밀값(Edge Function Secrets) — 같은 Supabase 프로젝트의 다른 앱과 섞이지 않게 GIFT_ 로 시작해요
//  GIFT_NW_CLIENT_ID, GIFT_NW_CLIENT_SECRET   (필수)
//  GIFT_NW_ALLOWED_DOMAINS  (선택, 쉼표로 여러 개. 예: woori.co.kr)
//  GIFT_APP_URL                 (선택, 기본 https://woori-001.github.io/Gift/)

const AUTHORIZE = "https://auth.worksmobile.com/oauth2/v2.0/authorize";
const NORMAL_LOGIN = "https://auth.worksmobile.com/login/login";
const TOKEN = "https://auth.worksmobile.com/oauth2/v2.0/token";
const USERINFO = "https://auth.worksmobile.com/oauth2/v2.0/userinfo";

const env = (k: string) => (Deno.env.get(k) || "").trim();
// 비밀값은 요청마다 읽어요(나중에 넣어도 다시 배포할 필요 없게)
const clientId = () => env("GIFT_NW_CLIENT_ID");
const clientSecret = () => env("GIFT_NW_CLIENT_SECRET");
const APP_URL = env("GIFT_APP_URL") || "https://woori-001.github.io/Gift/";
const SUPABASE_URL = env("SUPABASE_URL");
const REDIRECT_URI = SUPABASE_URL + "/functions/v1/gift-naverworks/callback";
const allowedDomains = () => env("GIFT_NW_ALLOWED_DOMAINS").toLowerCase().split(",").map((s) => s.trim()).filter(Boolean);

function serviceKey(): string {
  const k = env("SUPABASE_SERVICE_ROLE_KEY");
  if (k) return k;
  try { // 새 키 방식: SUPABASE_SECRET_KEYS = {"default":"sb_secret_..."}
    const o = JSON.parse(env("SUPABASE_SECRET_KEYS") || "{}");
    return String(o.default || Object.values(o)[0] || "");
  } catch { return ""; }
}
const enabled = () => !!(clientId() && clientSecret() && SUPABASE_URL && serviceKey());

async function rpc(fn: string, args: Record<string, unknown>) {
  const key = serviceKey();
  const headers: Record<string, string> = { apikey: key, "Content-Type": "application/json" };
  if (key.startsWith("eyJ")) headers.Authorization = "Bearer " + key;
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, { method: "POST", headers, body: JSON.stringify(args), signal: AbortSignal.timeout(8000) });
  const t = await r.text();
  if (!r.ok) throw new Error(`db ${fn} ${r.status}`);
  return t ? JSON.parse(t) : null;
}

function randomHex(bytes: number) {
  const a = new Uint8Array(bytes); crypto.getRandomValues(a);
  return Array.from(a, (b) => b.toString(16).padStart(2, "0")).join("");
}
function back(hash: string) {
  return new Response(null, { status: 302, headers: { Location: APP_URL + "#" + hash, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" } });
}
const fail = (msg: string) => back("nwerr=" + encodeURIComponent(msg));

const CORS = { "Access-Control-Allow-Origin": new URL(APP_URL).origin, "Access-Control-Allow-Methods": "GET, OPTIONS", "Access-Control-Allow-Headers": "apikey, content-type, authorization, x-client-info" };

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const path = url.pathname.replace(/\/+$/, "");
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });

  if (path.endsWith("/config")) {
    return new Response(JSON.stringify({ enabled: enabled() }), { headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" } });
  }

  if (path.endsWith("/start")) {
    if (!enabled()) return fail("네이버웍스 로그인이 아직 설정되지 않았어요. 아이디로 로그인해 주세요.");
    try {
      const state = randomHex(32);
      await rpc("gift_nw_state_new", { p_state: state });
      const auth = AUTHORIZE + "?" + new URLSearchParams({ client_id: clientId(), redirect_uri: REDIRECT_URI, scope: "openid email profile", response_type: "code", state });
      // 전화번호 로그인·앱 승인을 쓰려면 ID 전용 화면이 아니라 일반 로그인 화면에서 시작해야 해요
      return new Response(null, { status: 302, headers: { Location: NORMAL_LOGIN + "?accessUrl=" + encodeURIComponent(auth), "Cache-Control": "no-store" } });
    } catch (e) {
      console.error("start failed", (e as Error).message);
      return fail("네이버웍스 로그인을 시작하지 못했어요. 잠시 뒤 다시 해주세요.");
    }
  }

  if (path.endsWith("/callback")) {
    if (!enabled()) return fail("네이버웍스 로그인이 아직 설정되지 않았어요.");
    const code = url.searchParams.get("code") || "";
    const state = url.searchParams.get("state") || "";
    if (url.searchParams.get("error")) return fail("네이버웍스 로그인을 취소했거나 허용하지 않았어요.");
    try {
      if (!code || !state || !(await rpc("gift_nw_state_take", { p_state: state }))) {
        return fail("로그인 확인 시간이 지났거나 잘못된 요청이에요. 다시 [네이버웍스로 로그인]을 눌러주세요.");
      }
      const tr = await fetch(TOKEN, {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ code, grant_type: "authorization_code", client_id: clientId(), client_secret: clientSecret(), redirect_uri: REDIRECT_URI }),
        signal: AbortSignal.timeout(8000),
      });
      const tj = await tr.json().catch(() => ({}));
      if (!tr.ok || !tj.access_token) {
        console.error("token exchange failed", tr.status, tj.error || "");
        return fail("네이버웍스 인증을 마치지 못했어요. 잠시 뒤 다시 해주세요.");
      }
      const ur = await fetch(USERINFO, { headers: { Authorization: "Bearer " + tj.access_token }, signal: AbortSignal.timeout(8000) });
      const u = await ur.json().catch(() => ({}));
      // 토큰은 여기서 버려요(저장하지 않음)
      if (!ur.ok) { console.error("userinfo failed", ur.status); return fail("네이버웍스에서 계정 정보를 받지 못했어요."); }
      const email = String(u.email || "").trim().toLowerCase();
      // 네이버웍스는 email_verified 를 문자열 "true" 로 보내요(불리언 true 도 받음)
      const verified = u.email_verified === true || String(u.email_verified).toLowerCase() === "true";
      if (!email || !verified) {
        // 개인정보는 남기지 않고, 어떤 항목이 왔는지만 기록(원인 확인용)
        console.error("userinfo check failed", JSON.stringify({ keys: Object.keys(u || {}), hasEmail: !!email, emailVerified: typeof u.email_verified === "boolean" ? u.email_verified : typeof u.email_verified + ":" + String(u.email_verified).slice(0, 5) }));
        return fail("네이버웍스에서 확인된 이메일을 받지 못했어요.");
      }
      const doms = allowedDomains();
      if (doms.length && !doms.includes(email.split("@")[1] || "")) return fail("회사 네이버웍스 계정으로만 로그인할 수 있어요.");
      const r = await rpc("gift_nw_login", { p_email: email });
      if (!r || !r.ok) return fail((r && r.error) || "로그인하지 못했어요.");
      return back("nw=" + r.ticket);
    } catch (e) {
      console.error("callback failed", (e as Error).message);
      return fail("네이버웍스 로그인 중 오류가 났어요. 잠시 뒤 다시 해주세요.");
    }
  }

  return new Response("Not found", { status: 404 });
});
