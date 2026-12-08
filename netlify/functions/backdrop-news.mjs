import { XMLParser } from "fast-xml-parser";

const feeds = [
  {name:"BBC News", url:"https://feeds.bbci.co.uk/news/world/rss.xml", sites:["bbc.com","bbc.co.uk"], images:["bbci.co.uk"]},
  {name:"France 24", url:"https://www.france24.com/en/rss", sites:["france24.com"], images:["france24.com","france24static.com","rfi.fr"]},
  {name:"DW", url:"https://rss.dw.com/xml/rss-en-world", sites:["dw.com"], images:["dw.com","dwcdn.net"]},
  {name:"Al Jazeera", url:"https://www.aljazeera.com/xml/rss/all.xml", sites:["aljazeera.com"], images:["aljazeera.com"]}
];
const mediaTags = ["media:content","media:thumbnail","enclosure","media:group"];
const parser = new XMLParser({ignoreAttributes:false,parseTagValue:false,processEntities:false});
const maxAge = 72 * 60 * 60 * 1000;
const maxSize = 512 * 1024;
const limit = 20;
const day = new Intl.DateTimeFormat("sv-SE",{timeZone:"Asia/Taipei",year:"numeric",month:"2-digit",day:"2-digit"});

function asArray(value) {
  return value == null ? [] : Array.isArray(value) ? value : [value];
}

function safeURL(value, domains) {
  if (typeof value !== "string") return null;
  try {
    const url = new URL(value.trim().replace(/&amp;/g,"&"));
    if (url.protocol !== "https:" || url.username || url.password || url.port) return null;
    return domains.some(domain=>url.hostname===domain || url.hostname.endsWith("."+domain)) ? url : null;
  } catch {
    return null;
  }
}

function getImages(node, domains) {
  if (!node || typeof node !== "object") return [];
  return mediaTags.flatMap(tag=>asArray(node[tag]).flatMap(media=>{
    if (!media || typeof media !== "object") return [];
    const mime = media["@_type"];
    if ((mime && !mime.startsWith("image/")) || media["@_medium"] === "video") return [];
    const url = safeURL(media["@_url"],domains);
    const width = Number(media["@_width"]) || 0;
    return url ? [{url:url.href,width}] : getImages(media,domains);
  }));
}

async function loadFeed(feed, now) {
  const response = await fetch(feed.url,{
    redirect:"error", signal:AbortSignal.timeout(5500),
    headers:{Accept:"application/rss+xml, application/xml, text/xml"}
  });
  if (!response.ok || !response.body) throw Error("Feed unavailable");

  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let xml = "";
  let bytes = 0;
  try {
    for (;;) {
      const {done,value} = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > maxSize) throw Error("Feed too large");
      xml += decoder.decode(value,{stream:true});
    }
    xml += decoder.decode();
  } finally {
    await reader.cancel().catch(()=>{});
  }
  if (/<!DOCTYPE|<!ENTITY/i.test(xml)) throw Error("Unsupported XML");
  return asArray(parser.parse(xml)?.rss?.channel?.item).flatMap((entry,rank)=>{
    const title = typeof entry?.title === "string" ? entry.title.trim() : "";
    const article = safeURL(entry?.link,feed.sites);
    const timestamp = Date.parse(entry?.pubDate);
    if (!title || title.length>300 || !article || !Number.isFinite(timestamp) ||
        timestamp < now-maxAge || timestamp > now+300000 ||
        /\/(?:video|videos|sport|sports|shopping|beauty)\//i.test(article.pathname)) return [];
    const image = getImages(entry,feed.images).sort((a,b)=>b.width-a.width)[0];
    if (!image) return [];
    article.search = "";
    article.hash = "";
    return [{url:article.href,image:image.url,date:day.format(timestamp),caption:title,
      credit:feed.name,rank,timestamp}];
  });
}

export default async function handler(request) {
  if (request.method !== "GET") return new Response(null,{status:405,headers:{Allow:"GET"}});
  if (new URL(request.url).search) return new Response(null,{status:400});

  const now = Date.now();
  const feedsResults = await Promise.allSettled(feeds.map(feed=>loadFeed(feed,now)));
  const articles = feedsResults.flatMap(result=>result.status==="fulfilled" ? result.value : []);
  const today = day.format(now);
  articles.sort((a,b)=>Number(b.date===today)-Number(a.date===today) || a.rank-b.rank || b.timestamp-a.timestamp);
  const seenUrls = new Set();
  const seenImages = new Set();
  const seenTitles = new Set();
  const photos = [];
  for (const {rank,timestamp,...photo} of articles) {
    const title = photo.caption.toLowerCase().replace(/[^\p{L}\p{N}]+/gu,"");
    if (seenUrls.has(photo.url) || seenImages.has(photo.image) || seenTitles.has(title)) continue;
    seenUrls.add(photo.url);
    seenImages.add(photo.image);
    seenTitles.add(title);
    photos.push(photo);
    if (photos.length===limit) break;
  }
  return Response.json({photos},{
    status:photos.length ? 200 : 503,
    headers:{
      "Cache-Control":"no-store",
      "Netlify-CDN-Cache-Control":photos.length===limit
        ? "public, durable, s-maxage=900, stale-while-revalidate=1800, stale-if-error=7200"
        : photos.length ? "public, s-maxage=120" : "no-store",
      "X-Content-Type-Options":"nosniff"
    }
  });
}
