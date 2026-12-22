/// <reference path="./lab-host.d.ts" />
// Douban discovery is a source. The separate lab.rating.douban module can stay installed.
const base = "https://movie.douban.com/";
const tags = ["热门", "最新", "经典", "豆瓣高分", "冷门佳片", "华语", "欧美", "韩国", "日本",
  "动作", "喜剧", "爱情", "科幻", "悬疑", "恐怖", "治愈", "动画"];
// 剧集类筛选（0.3.120 补）：旧版只有电影挂 tag 筛选，国产剧等
// 其他分类无筛选（真机图）。豆瓣 search_subjects 的 tag 只能一个，
// 剧集类保分类 tag、筛选走 sort：热门 recommend/最新 time/豆瓣高分
// rank，与电影标签行同口径三档。sort=rank 沙盒实拉国产剧回高分序。
const sortFilter = { key: "sort", name: "排序", options: [
  { name: "热门", value: "" }, { name: "最新", value: "time" },
  { name: "豆瓣高分", value: "rank" }] };
const groups = [
  { id: "recommended", name: "推荐", type: "tv", tag: "热门", filters: [sortFilter] },
  { id: "movie", name: "电影", type: "movie", tag: "热门",
    filters: [{ key: "tag", name: "标签",
      options: tags.map((name, i) => ({ name, value: i ? name : "" })) }] },
  { id: "cn", name: "国产剧", type: "tv", tag: "国产剧", filters: [sortFilter] },
  { id: "us", name: "美剧", type: "tv", tag: "美剧", filters: [sortFilter] },
  { id: "kr", name: "韩剧", type: "tv", tag: "韩剧", filters: [sortFilter] },
  { id: "jp", name: "日剧", type: "tv", tag: "日剧", filters: [sortFilter] },
  { id: "uk", name: "英剧", type: "tv", tag: "英剧", filters: [sortFilter] },
  { id: "hk", name: "港剧", type: "tv", tag: "港剧", filters: [sortFilter] },
  { id: "anime", name: "动画", type: "tv", tag: "日本动画", filters: [sortFilter] },
  { id: "variety", name: "综艺", type: "tv", tag: "综艺", filters: [sortFilter] },
  { id: "doc", name: "纪录片", type: "tv", tag: "纪录片", filters: [sortFilter] }
];

function artwork(url) {
  if (typeof url === "string" && /^https:\/\/[^/]+\.doubanio\.com\//i.test(url))
    return url + "@Referer=" + encodeURIComponent(base);
}

async function get(url, params, Referer, timeout = 9000) {
  const response = await $http.get(url, {
    params, headers: { Referer, Accept: "application/json" }, timeout, responseType: "json"
  });
  if (response.status !== 200) throw new Error("豆瓣请求失败 HTTP " + response.status);
  const data = typeof response.data === "string" ? JSON.parse(response.data) : response.data;
  if (!data || typeof data !== "object") throw new Error("豆瓣数据格式异常");
  return data;
}

async function category({ categoryId, page = 1, filters = {}, siteId }) {
  const group = groups.find(g => g.id === categoryId);
  const movie = categoryId === "movie";
  const type = group?.type || "tv";
  const tag = movie ? filters.tag || "热门" : group?.tag;
  const sort = movie ? "recommend" : filters.sort || "recommend";
  if (!group || (siteId && siteId !== "douban") || !Number.isSafeInteger(page) || page < 1 ||
      Object.keys(filters).some(key => movie ? key !== "tag" : key !== "sort") ||
      (movie && !tags.includes(tag)) ||
      (!movie && !["recommend", "time", "rank"].includes(sort)))
    throw new Error("豆瓣分类、筛选或页码无效");
  const data = await get(base + "j/search_subjects", {
    type, tag, sort, page_limit: 20, page_start: (page - 1) * 20
  }, base + "explore");
  if (!Array.isArray(data.subjects)) throw new Error("豆瓣未返回影片列表");
  const seen = new Set(), items = [];
  for (const row of data.subjects) {
    const id = String(row?.id || ""), title = String(row?.title || "").trim();
    if (!/^\d+$/.test(id) || !title) continue; // 空名/坏行跳过，不整表陪葬
    if (seen.has(id)) continue;
    seen.add(id);
    const rating = Number(row.rate) > 0 && Number(row.rate) <= 10 ? Number(row.rate) : null;
    const summary = row.episodes_info || undefined;
    const poster = artwork(row.cover);
    items.push({ id, title, rating, poster, summary,
      ref: { doubanId: id, title, mediaType: type, poster, rating, summary } });
  }
  return { items, page };
}

async function featured(item) {
  try {
    const data = await get("https://m.douban.com/rexxar/api/v2/movie/" + item.id, {},
      "https://m.douban.com/movie/subject/" + item.id + "/", 4500);
    if (String(data.id) !== item.id) return item;
    const videos = Array.isArray(data.trailers) ? data.trailers : [];
    const trailer = videos.find(v => (v?.type === "A" || v?.type_name === "预告片") &&
      /^https:\/\/[a-z0-9.-]+\.doubanio\.com\/[^?#]+\.mp4(?:\?|$)/i.test(v.video_url));
    return {
      ...item, genres: data.genres, releaseDate: data.year && String(data.year),
      backdrop: artwork(trailer?.cover_url) || artwork(data.cover?.image?.large?.url) || item.poster,
      ...(trailer ? { trailer: { url: trailer.video_url, headers: { Referer: base } } } : {})
    };
  } catch {
    // A missing or unavailable trailer must not interrupt browsing.
    return item;
  }
}

async function home(params = {}) {
  const result = { categories: groups, items: [] };
  if (params.scene !== "home") return result;
  // 栏目全显：国产/美/韩/日/英/港/动画/综艺/纪录片一个不少。
  // 旧版只写 cn/us/kr，韩剧以下整段截断（2026-12-22 真机）。
  result.sections = [
    { id: "movies", title: "热门电影", layout: "poster", categoryId: "movie" },
    { id: "tv", title: "热播剧集 TOP 10", layout: "ranking", categoryId: "recommended", limit: 10 },
    ...groups
      .filter(g => g.id !== "recommended" && g.id !== "movie")
      .map(g => ({ id: g.id, title: g.name, layout: "poster", categoryId: g.id }))
  ];
  result.categories = groups.map(g => g.id === "recommended" ? { ...g, layout: "ranking" } : g);
  // 栏目条目在本函数内限并发预填：旧版靠客户端逐个串行补 category，
  // 栏目补齐后串行 10 次请求会把首页拖到几十秒。单栏目失败留空，
  // 客户端仍会按 categoryId 补拉那一栏，不整页陪葬。
  const shelves = result.sections.filter(section => section.id !== "movies");
  let nextShelf = 0;
  async function fillShelf() {
    while (nextShelf < shelves.length) {
      const section = shelves[nextShelf++];
      try {
        const list = await category({ categoryId: section.categoryId });
        section.items = list.items.slice(0, section.limit || 20);
      } catch {
        // 留空交客户端补拉，见上。
      }
    }
  }
  const filling = Promise.all([fillShelf(), fillShelf(), fillShelf(), fillShelf()]);
  try {
    const movies = await category({ categoryId: "movie" });
    result.sections.find(section => section.id === "movies").items = movies.items.slice(0, 12);
    const cards = await Promise.all(movies.items.slice(0, 5).map(featured));
    result.hero = cards.filter(c => c.trailer).concat(cards.filter(c => !c.trailer));
  } catch {
    // Leaving the movie shelf unpopulated lets the client load and retry it independently.
  }
  await filling;
  return result;
}

async function detail({ itemId, ref }) {
  if (!/^\d+$/.test(itemId) || itemId !== ref?.doubanId || !ref.title)
    throw new Error("豆瓣影片标识不匹配");
  // 详情补齐字段（照 TMDB 那套：年份/类型/演员/简介/评分），
  // summary 只放简介，不再拼评分（评分重复两行根因）
  let extra = {};
  try {
    const data = await get("https://m.douban.com/rexxar/api/v2/movie/" + itemId, {},
      "https://m.douban.com/movie/subject/" + itemId + "/", 6000);
    if (String(data.id) === itemId) {
      const names = list => (Array.isArray(list) ? list : [])
        .map(x => x && x.name).filter(Boolean);
      const cast = (Array.isArray(data.actors) ? data.actors : []).slice(0, 20)
        .filter(x => x && x.name)
        .map(x => ({ name: x.name,
          avatar: artwork(x.avatar && (x.avatar.large || x.avatar.normal)) }));
      extra = {
        title: data.title || ref.title,
        summary: data.intro || undefined,
        year: data.year && String(data.year),
        genres: Array.isArray(data.genres) ? data.genres : undefined,
        actors: names(data.actors),
        cast: cast.length ? cast : undefined,
        doubanRating: Number(data.rating && data.rating.value) || ref.rating,
        status: data.episodes_info || (data.episodes_count
          ? "共" + data.episodes_count + "集" : undefined),
        backdrop: artwork(data.cover && data.cover.image &&
          data.cover.image.large && data.cover.image.large.url)
      };
    }
  } catch { /* 补字段失败不挡详情，退回列表已有字段 */ }
  return { id: itemId, title: ref.title, poster: ref.poster,
    mediaType: ref.mediaType, sources: [],
    url: base + "subject/" + itemId + "/", ...extra };
}

globalThis.hawk = {
  apiVersion: 3, type: "source",
  meta: { id: "lab.douban-discover", name: "豆瓣发现", category: "video", version: "1.1.2",
    author: "Lab", homepage: base, supportSections: true, description: "热门电影预告片、热播剧集与分类浏览" },
  capabilities: ["home", "category", "detail"],
  cache: { home: { ttl: 0 } },
  home, category, detail
};
