const agendaSource = "https://www.ly.gov.tw/Pages/MeetInfo.aspx?InfoType=meetingroom&nodeid=45027";
const agendaRefreshMs = 10 * 60 * 1000;

function parseAgendaRow(row, now) {
  const date = row["舉辦日期"];
  const time = /^(\d{2}:\d{2})\s*[-~～–]\s*(\d{2}:\d{2})$/.exec(row["舉辦時間"] || "");
  const unit = row["申請單位"];
  const title = row["會議名稱"];
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date || "") || !time || !/^(院會|.+委員會)$/.test(unit || "")
      || !/^(立法院)?第\d+屆/.test(title || "") || /秘密會議|內部會議|考察/.test(title)) return null;
  const startsAt = Date.parse(date + "T" + time[1] + ":00+08:00");
  const endsAt = Date.parse(date + "T" + time[2] + ":00+08:00");
  if (!Number.isFinite(startsAt) || !Number.isFinite(endsAt) || endsAt <= now
      || startsAt >= endsAt || startsAt >= now + 7 * 24 * 60 * 60 * 1000) return null;
  return {startsAt,endsAt,title:title.slice(0,160),unit};
}

async function fetchAgenda(now) {
  const response = await fetch(agendaSource,{signal:AbortSignal.timeout(7000)});
  if (!response.ok) throw Error("Legislative calendar returned " + response.status);
  const rows = new Map();
  const fields = ["舉辦日期","舉辦時間","申請單位","會議名稱"];
  let row = null;
  let field = null;
  let scheduleRows = 0;
  const rewriter = new HTMLRewriter().on("table tr",{
    element(element) {
      row = {};
      element.onEndTag(() => {
        if (fields.every(name => row[name])) scheduleRows++;
        const event = parseAgendaRow(row,now);
        if (event) rows.set(event.startsAt + ":" + event.unit + ":" + event.title,event);
        row = null;
      });
    }
  }).on("table tr td",{
    element(element) {
      const name = element.getAttribute("title");
      if (!row || !fields.includes(name)) return;
      field = name;
      row[field] = "";
      element.onEndTag(() => {
        row[name] = row[name].replace(/\s+/g," ").trim();
        field = null;
      });
    },
    text(chunk) {
      if (row && field) row[field] += chunk.text;
    }
  });
  await rewriter.transform(response).arrayBuffer();
  if (!scheduleRows) throw Error("Legislative calendar layout unavailable");
  return [...rows.values()].sort((a,b) => a.startsAt - b.startsAt).slice(0,40);
}

async function legislatureAgenda(request, ctx) {
  if (request.method !== "GET") return new Response(null,{status:405,headers:{Allow:"GET"}});
  const key = new Request(new URL("/api/legislature-agenda",request.url));
  const snapshot = await caches.default.match(key).then(response => response?.json()).catch(() => null);
  const now = Date.now();
  let data = snapshot;
  if (!data || now - data.fetchedAt >= agendaRefreshMs) {
    try {
      data = {events:await fetchAgenda(now),fetchedAt:now};
      ctx.waitUntil(caches.default.put(key,Response.json(data,{headers:{"Cache-Control":"public, max-age=86400"}})).catch(() => {}));
    } catch {
      if (!data) return Response.json({events:[]},{status:503,headers:{"Cache-Control":"no-store"}});
    }
  }
  return Response.json({events:data.events.filter(event => event.endsAt > now),fetchedAt:data.fetchedAt},
    {headers:{"Cache-Control":"public, max-age=60"}});
}

export default {
  fetch(request, env, ctx) {
    const pathname = new URL(request.url).pathname;
    if (pathname === "/api/legislature-agenda") return legislatureAgenda(request,ctx);
    return pathname.startsWith("/api/")
      ? env.TAIWANBASE_API.fetch(request)
      : env.ASSETS.fetch(request);
  }
};
