const TOKEN_PLAN_BASE = "https://token-plan.maas.qianwenaiapi.com";
const MAAS_BASE = "https://maas.qianwenaiapi.com";
const QIANWEN_AUTH_BASE = "https://t.qianwenai.com";
const QIANWEN_API_BASE = "https://cli.qianwenai.com";
const QIANWEN_CS_DATA_BASE = "https://cs-data.qianwenai.com";
const QIANWEN_CLI_UA = "qianwen-cli/1.6.0";
const SOLO_COMMODITY = "sfm_tokenplansolo_public_cn";
const SOLO_ADDON_COMMODITY = "sfm_tokenplansoloaddon_public_cn";

function base64UrlEncode(bytes) {
  let bin = "";
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function handleAuthInit() {
  try {
    const clientId = crypto.randomUUID();
    const rand = new Uint8Array(32);
    crypto.getRandomValues(rand);
    const codeVerifier = base64UrlEncode(rand);
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(codeVerifier));
    const codeChallenge = base64UrlEncode(new Uint8Array(digest));

    const url = `${QIANWEN_AUTH_BASE}/cli/device/code?client_id=${encodeURIComponent(clientId)}&code_challenge=${encodeURIComponent(codeChallenge)}&code_challenge_method=S256`;
    const resp = await fetch(url, { method: "POST", headers: { "User-Agent": QIANWEN_CLI_UA } });
    const raw = await resp.json();
    if (!resp.ok || raw?.Success !== true || !raw?.Data?.Token || !raw?.Data?.VerificationUrl) {
      return jsonResp({ error: "发起千问授权失败", detail: raw }, 502);
    }
    const verUrl = String(raw.Data.VerificationUrl).replace("lang=en", "lang=zh-CN");
    return jsonResp({
      token: raw.Data.Token,
      verificationUrl: verUrl,
      expiresIn: raw.Data.ExpiresIn || 300,
      interval: Math.max(2, raw.Data.Interval || 2),
      clientId,
      codeVerifier,
      isDesktop: false,
    });
  } catch (err) {
    return jsonResp({ error: "授权初始化异常", detail: String(err) }, 502);
  }
}

async function handleAuthPoll(request) {
  try {
    const body = await request.json();
    const { token, clientId, codeVerifier } = body || {};
    if (!token || !clientId) return jsonResp({ error: "Missing token or clientId" }, 400);
    let url = `${QIANWEN_AUTH_BASE}/cli/device/token?client_id=${encodeURIComponent(clientId)}&token=${encodeURIComponent(token)}`;
    if (codeVerifier) url += `&code_verifier=${encodeURIComponent(codeVerifier)}`;
    const resp = await fetch(url, { method: "POST", headers: { "User-Agent": QIANWEN_CLI_UA } });
    const txt = await resp.text();
    if (!resp.ok) {
      if (/expired/i.test(txt)) return jsonResp({ status: "expired_token" });
      if (/access_denied/i.test(txt)) return jsonResp({ status: "access_denied" });
      if (/slow_down/i.test(txt)) return jsonResp({ status: "slow_down" });
      return jsonResp({ status: "error", detail: txt.slice(0, 300) }, 502);
    }
    let raw = {};
    try { raw = JSON.parse(txt); } catch {}
    const status = String(raw?.Data?.Status ?? raw?.status ?? "authorization_pending").toLowerCase();
    if (status !== "complete") return jsonResp({ status });

    const cp = raw?.Data?.Credentials;
    const cs = raw?.credentials;
    const accessToken = cp?.AccessToken ?? cs?.access_token ?? "";
    const refreshToken = cp?.RefreshToken ?? cs?.refresh_token ?? "";
    const expiresAt = cp?.ExpireTime ?? cs?.expire_time ?? "";
    const up = cp?.User;
    const us = cs?.user;
    const user = up
      ? { id: up.Id, email: up.Email || "", aliyunId: up.AliyunId || up.Organization || "" }
      : us
      ? { id: us.id, email: us.email || "", aliyunId: us.aliyunId || us.organization || "" }
      : { email: "", aliyunId: "" };
    return jsonResp({ status: "complete", credentials: { accessToken, refreshToken, expiresAt, user } });
  } catch (err) {
    return jsonResp({ status: "error", detail: String(err) }, 502);
  }
}

async function callCsData(cliToken, apiName, dataObj = {}) {
  const qs = new URLSearchParams({ action: "BroadScopeAspnGateway", product: "sfm_bailian", api: apiName }).toString();
  const params = {
    Api: apiName,
    V: "1.0",
    Data: {
      ...dataObj,
      cornerstoneParam: {
        protocol: "V2",
        console: "ONE_CONSOLE",
        productCode: "p_efm",
        switchUserType: 3,
        consoleSite: "QIANWENAI",
      },
    },
  };
  const body = new URLSearchParams({ params: JSON.stringify(params), region: "cn-beijing" }).toString();
  const resp = await fetch(`${QIANWEN_CS_DATA_BASE}/cli/api.json?${qs}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      "User-Agent": QIANWEN_CLI_UA,
      ...(cliToken ? { Authorization: `Bearer ${cliToken}` } : {}),
    },
    body,
  });
  const raw = await resp.json();
  if (raw?.data?.errorCode === "BailianGateway.Login.NotLogined") {
    const err = new Error("NotLogined");
    err.needRelogin = true;
    throw err;
  }
  return raw?.data?.DataV2?.data?.data ?? null;
}

async function handleAuthQuota(request) {
  const accessToken = (request.headers.get("X-Qianwen-Token") || "").trim();
  if (!accessToken) return jsonResp({ ok: false, needRelogin: true, error: "未登录千问账号" }, 401);
  try {
    const tokenRes = await fetch(`${QIANWEN_API_BASE}/data/v2/api.json`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${accessToken}`,
        "Content-Type": "application/json",
        "User-Agent": QIANWEN_CLI_UA,
      },
      body: JSON.stringify({
        product: "ModelStudioRegional",
        action: "GenerateCLIAccessToken",
        region: "cn-beijing",
        version: "2026-02-10",
        params: {},
      }),
    });
    const tokenJson = await tokenRes.json();
    const cliToken = tokenJson?.data?.cliAccessToken;
    if (!tokenRes.ok || !cliToken) {
      return jsonResp({ ok: false, needRelogin: true, error: tokenJson?.message || "登录态已过期，请重新扫码登录" }, 401);
    }

    const [sub, qcfg, usage, addons] = await Promise.all([
      callCsData(cliToken, "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription", { commodityCode: SOLO_COMMODITY }).catch(() => null),
      callCsData(cliToken, "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/quota-config", {}).catch(() => null),
      callCsData(cliToken, "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage", {}).catch(() => null),
      callCsData(cliToken, "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/addon/list", { commodityCode: SOLO_ADDON_COMMODITY, status: ["ACTIVE"], pageNum: 1, pageSize: 20 }).catch(() => null),
    ]);

    if (!sub || sub.status !== "VALID") {
      return jsonResp({ ok: true, subscribed: false, error: "当前账号未检测到生效中的个人版 Token Plan 订阅" });
    }
    const plan = sub.specCode || "lite";
    const tierCfg = (qcfg && qcfg[plan]) || {};
    let cycle = "monthly";
    let usedRatio = 0;
    let resetTime = sub.endTime || null;
    if (usage && typeof usage.per1MonthPercentage === "number") {
      cycle = "monthly";
      usedRatio = usage.per1MonthPercentage;
      resetTime = usage.per1MonthResetTime || resetTime;
    } else if (usage && typeof usage.per1WeekPercentage === "number") {
      cycle = "weekly";
      usedRatio = usage.per1WeekPercentage;
      resetTime = usage.per1WeekResetTime || resetTime;
    }
    const fallbackTotals = { lite: 20000, essential: 45000, standard: 80000, pro: 200000 };
    const totalCredits = Number(tierCfg[cycle] || tierCfg.monthly || fallbackTotals[plan] || 20000);
    const clampedRatio = Math.min(1, Math.max(0, Number(usedRatio) || 0));
    const usedCredits = Math.round(totalCredits * clampedRatio);
    const remainingCredits = Math.max(0, Math.round(totalCredits * (1 - clampedRatio)));
    const usedPct = Number((clampedRatio * 100).toFixed(2));
    const remainingPct = Number(((1 - clampedRatio) * 100).toFixed(2));

    return jsonResp({
      ok: true,
      subscribed: true,
      plan,
      cycle,
      totalCredits,
      usedCredits,
      remainingCredits,
      usedPct,
      remainingPct,
      resetTime,
      endAt: sub.endTime || null,
      remainingDays: sub.remainingDays ?? null,
      autoRenew: Boolean(sub.autoRenewFlag),
      addonCount: Array.isArray(addons?.list) ? addons.list.length : 0,
    });
  } catch (err) {
    return jsonResp({ ok: false, needRelogin: Boolean(err?.needRelogin), error: String(err?.message || err) }, err?.needRelogin ? 401 : 502);
  }
}

function jsonResp(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

function getApiKey(request, bodyObj = null) {
  const hdr = request.headers.get("X-Api-Key") || "";
  if (hdr.trim()) return hdr.trim();
  if (bodyObj && typeof bodyObj.apiKey === "string") return bodyObj.apiKey.trim();
  return "";
}

async function handleTempUpload(request) {
  try {
    const form = await request.formData();
    const file = form.get("file");
    if (!file || typeof file === "string") {
      return jsonResp({ error: "Missing file in form-data" }, 400);
    }
    const safeName = (file.name || "upload.mp4").replace(/[^a-zA-Z0-9._-]/g, "_");
    const upForm = new FormData();
    upForm.append("file", file, safeName);

    const up = await fetch("https://tmpfile.link/api/upload", {
      method: "POST",
      body: upForm,
    });
    const txt = await up.text();
    let data;
    try { data = JSON.parse(txt); } catch { data = { raw: txt }; }
    const url = data?.downloadLinkEncoded || data?.downloadLink;
    if (!up.ok || !url) {
      return jsonResp({ error: "Temp upload failed", status: up.status, detail: data }, 502);
    }
    return jsonResp({ url });
  } catch (err) {
    return jsonResp({ error: "Temp upload exception", detail: String(err) }, 502);
  }
}

async function handleVideoSubmit(request) {
  const payload = await request.json();
  const apiKey = getApiKey(request, payload);
  if (!apiKey) return jsonResp({ error: "Missing API Key" }, 401);

  const headers = {
    Authorization: `Bearer ${apiKey}`,
    "Content-Type": "application/json",
    "X-DashScope-Async": "enable",
  };
  if (payload.hasOss) {
    headers["X-DashScope-OssResourceResolve"] = "enable";
  }

  try {
    const resp = await fetch(
      `${TOKEN_PLAN_BASE}/api/v1/services/aigc/video-generation/video-synthesis`,
      {
        method: "POST",
        headers,
        body: JSON.stringify(payload.body),
      }
    );
    const txt = await resp.text();
    return new Response(txt, {
      status: resp.status,
      headers: { "Content-Type": "application/json; charset=utf-8" },
    });
  } catch (err) {
    return jsonResp({ error: "Upstream video submit failed", detail: String(err) }, 502);
  }
}

async function handleTaskPoll(request, url) {
  const taskId = url.searchParams.get("task_id");
  const apiKey = getApiKey(request);
  if (!taskId || !apiKey) return jsonResp({ error: "Missing task_id or X-Api-Key" }, 400);

  try {
    const resp = await fetch(`${TOKEN_PLAN_BASE}/api/v1/tasks/${encodeURIComponent(taskId)}`, {
      headers: { Authorization: `Bearer ${apiKey}` },
    });
    const txt = await resp.text();
    return new Response(txt, {
      status: resp.status,
      headers: { "Content-Type": "application/json; charset=utf-8" },
    });
  } catch (err) {
    return jsonResp({ error: "Upstream task poll failed", detail: String(err) }, 502);
  }
}

async function handleImageGenerate(request) {
  const payload = await request.json();
  const apiKey = getApiKey(request, payload);
  if (!apiKey) return jsonResp({ error: "Missing API Key" }, 401);

  const headers = {
    Authorization: `Bearer ${apiKey}`,
    "Content-Type": "application/json",
  };
  if (payload.hasOss) {
    headers["X-DashScope-OssResourceResolve"] = "enable";
  }
  const asyncMode = Boolean(payload.asyncMode);
  if (asyncMode) {
    headers["X-DashScope-Async"] = "enable";
  }

  const endpoint = asyncMode
    ? `${TOKEN_PLAN_BASE}/api/v1/services/aigc/image-generation/generation`
    : `${TOKEN_PLAN_BASE}/api/v1/services/aigc/multimodal-generation/generation`;

  try {
    const resp = await fetch(endpoint, {
      method: "POST",
      headers,
      body: JSON.stringify(payload.body),
    });
    const txt = await resp.text();
    return new Response(txt, {
      status: resp.status,
      headers: { "Content-Type": "application/json; charset=utf-8" },
    });
  } catch (err) {
    return jsonResp({ error: "Upstream image generate failed", detail: String(err) }, 502);
  }
}

async function handleMediaDownload(url) {
  const target = url.searchParams.get("url");
  const filename = (url.searchParams.get("name") || "output").replace(/[^a-zA-Z0-9._-]/g, "_");
  if (!target || (!target.startsWith("https://") && !target.startsWith("http://"))) {
    return jsonResp({ error: "Invalid url" }, 400);
  }
  const resp = await fetch(target);
  if (!resp.ok) return jsonResp({ error: `Upstream HTTP ${resp.status}` }, resp.status);
  const headers = new Headers();
  headers.set("Content-Type", resp.headers.get("Content-Type") || "application/octet-stream");
  headers.set("Content-Disposition", `attachment; filename="${filename}"`);
  return new Response(resp.body, { status: 200, headers });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === "POST" && (url.pathname === "/api/temp-upload" || url.pathname === "/api/oss-upload")) {
      return handleTempUpload(request);
    }
    if (request.method === "POST" && url.pathname === "/api/video/submit") {
      return handleVideoSubmit(request);
    }
    if (request.method === "GET" && url.pathname === "/api/video/task") {
      return handleTaskPoll(request, url);
    }
    if (request.method === "POST" && url.pathname === "/api/image/generate") {
      return handleImageGenerate(request);
    }
    if (request.method === "GET" && url.pathname === "/api/download") {
      return handleMediaDownload(url);
    }
    if (request.method === "GET" && url.pathname === "/api/cli-quota") {
      return jsonResp({ available: false, reason: "web", hint: "网页版请直接点右上角『扫码登录千问』拉取官方实时余额。" });
    }
    if (request.method === "POST" && url.pathname === "/api/auth/init") {
      return handleAuthInit();
    }
    if (request.method === "POST" && url.pathname === "/api/auth/poll") {
      return handleAuthPoll(request);
    }
    if (request.method === "GET" && url.pathname === "/api/auth/quota") {
      return handleAuthQuota(request);
    }
    if (request.method === "POST" && (url.pathname === "/api/auth/open-login" || url.pathname === "/api/auth/close-login")) {
      return jsonResp({ supported: false });
    }
    if (request.method === "GET" && url.pathname === "/api/app/update-check") {
      return jsonResp({ supported: false, repo: "FIONN191/happywan-studio" });
    }
    if ((request.method === "GET" || request.method === "POST") && url.pathname === "/api/local/state") {
      return jsonResp({ supported: false });
    }
    if (url.pathname.startsWith("/api/local/")) {
      return jsonResp({ supported: false });
    }

    if (env.ASSETS) {
      return env.ASSETS.fetch(request);
    }
    return new Response("Not found", { status: 404 });
  },
};
