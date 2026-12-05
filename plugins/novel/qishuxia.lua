-- =====================================================================
-- 配置
-- =====================================================================
local BASE = "https://www.qishuxia.com"
local SEARCH_URL = BASE .. "/modules/article/search.php"

local USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
local GET_HEADERS = { ["User-Agent"] = USER_AGENT }
local SEARCH_HEADERS = {
    ["User-Agent"] = USER_AGENT,
    ["Content-Type"] = "application/x-www-form-urlencoded",
    ["Origin"] = BASE,
    ["Referer"] = SEARCH_URL,
}

-- 站点返回的时间视为北京时间。
local TZ_OFFSET = 8 * 60 * 60

-- 探索页分类；listId 对应站点 /list/<listId>_<page>.html 的列表编号。
local CATEGORIES = {
    { field = "xuanhuanxiaoshuo", listId = 1, label = "玄幻奇幻" },
    { field = "xiuzhenxiaoshuo",  listId = 2, label = "武侠仙侠" },
    { field = "dushixiaoshuo",    listId = 3, label = "都市言情" },
    { field = "lishixiaoshuo",    listId = 4, label = "历史军事" },
    { field = "kehuanxiaoshuo",   listId = 5, label = "科幻灵异" },
    { field = "wangyouxiaoshuo",  listId = 6, label = "网游竞技" },
    { field = "nvshengxiaoshuo",  listId = 7, label = "女生频道" },
}

-- 筛选选项只向宿主暴露 field/label，内部 listId 不进入契约。
local CATEGORY_OPTIONS = {}
for _, category in ipairs(CATEGORIES) do
    CATEGORY_OPTIONS[#CATEGORY_OPTIONS + 1] = { field = category.field, label = category.label }
end

-- 章节正文中的固定格式推广文案。
local CONTENT_NOISE_PATTERNS = {
    "记住网站域名www\\S+com",
    "天才一秒记住\\S+最快更新",
    "本章未开[^\\n]*",
    "本章未完[^\\n]*",
    "请收藏[^\\n]*",
    "章节报错[^\\n]*",
}

-- =====================================================================
-- 工具
-- =====================================================================

local function trim(value)
    return lime.text.trim(tostring(value or ""))
end

--- 把相对 URL 解析为绝对 URL；base 用于章节相对链接。
local function absolutize(url, base)
    url = url or ""
    if url == "" or url:match("^https?://") then return url end
    if url:sub(1, 2) == "//" then return "https:" .. url end
    if url:sub(1, 1) == "/" then return BASE .. url end
    local b = base or BASE
    local lastSlash = b:find("/[^/]*$")
    if not lastSlash or lastSlash <= 8 then return b .. "/" .. url end
    return b:sub(1, lastSlash) .. url
end

--- 站点的冷会话会先返回 403 + JS 跳转页并下发 Cookie；宿主 CookieJar 已保存，
--- 同一请求重试一次即可通过。搜索 POST 与普通 GET 共用这一处理。
local function isChallenge(response)
    return response.status == 403
        and response.body
        and response.body:find("window.location.href", 1, true) ~= nil
end

local function request(method, url, body, headers)
    local function send()
        if method == "POST" then
            return lime.http.post(url, body, headers)
        end
        return lime.http.get(url, headers)
    end

    local response = send()
    if isChallenge(response) then
        response = send()
    end
    if response.status < 200 or response.status >= 300 then
        error({
            code = 2006,
            message = "lime.http." .. string.lower(method) .. ": HTTP " .. tostring(response.status),
        })
    end
    return response.body
end

local function get(url)
    return request("GET", url, nil, GET_HEADERS)
end

local function post(url, body, headers)
    return request("POST", url, body, headers)
end

--- 跨域且非 /book/ 路径的 .html 链接视为广告(参考站点章节列表结构)。
local function isChapterLink(href)
    if not href or href == "" or not href:find(".html", 1, true) then return false end
    return not href:find("//", 1, true) or href:find("/book/", 1, true) ~= nil
end

--- 清理章节正文里的固定格式噪声。
local function stripContentNoise(text)
    for _, pattern in ipairs(CONTENT_NOISE_PATTERNS) do
        text = lime.text.regexReplace(text, pattern, "")
    end
    return text
end

--- 章节正文 HTML 片段转为纯文本；lime.dom.text 会忽略 script/style。
local function cleanChapterContent(html)
    if not html or html == "" then return "" end
    local text = lime.text.regexReplace(html, "<br ?/?>", "\n")
    text = lime.text.regexReplace(text, "<[^>]+>", "")
    text = lime.text.replace(text, "&emsp;", "    ")
    text = lime.text.replace(text, "&nbsp;", " ")
    text = lime.text.replace(text, "&amp;", "&")
    text = lime.text.replace(text, "&lt;", "<")
    text = lime.text.replace(text, "&gt;", ">")
    text = lime.text.replace(text, "&quot;", '"')
    text = lime.text.replace(text, "&#39;", "'")
    return lime.text.regexReplace(stripContentNoise(text), "\n{3,}", "\n\n")
end

--- 按段拆分纯文本；lime.text.trim 会移除 CR 与全角空白。
local function splitParagraphs(text)
    local out = {}
    for _, paragraph in ipairs(lime.text.split(text or "", "\n")) do
        paragraph = trim(paragraph)
        if paragraph ~= "" then
            out[#out + 1] = paragraph
        end
    end
    return out
end

--- 构造 ResourceDetailVO；id 与 url 同为规范书籍地址。
local function buildBookItem(name, author, bookUrl, coverUrl, lastChapter, opts)
    opts = opts or {}
    return {
        id = bookUrl,
        name = trim(name),
        author = trim(author),
        url = bookUrl,
        cover = coverUrl ~= nil and coverUrl ~= "" and { url = coverUrl } or nil,
        intro = opts.intro or "",
        latestChapter = trim(lastChapter),
        latestChapterUrl = opts.latestChapterUrl or "",
        kind = opts.kind or "",
        chapterCount = opts.chapterCount or 0,
        wordCount = opts.wordCount or 0,
        latestUpdateTime = opts.latestUpdateTime,
    }
end

--- 读取首个非空 og: meta 内容。
local function metaContent(html, names)
    for _, name in ipairs(names) do
        local value = html:match('<meta property="og:' .. name .. '" content="([^"]*)"')
        if value and value ~= "" then return value end
    end
    return ""
end

local function parseBookInfoHtml(html)
    if not html or html == "" then return nil end
    local info = {
        name = metaContent(html, { "novel:book_name", "title" }),
        author = metaContent(html, { "novel:author" }),
        coverImageUrl = metaContent(html, { "image" }),
        intro = metaContent(html, { "description" }),
        kind = metaContent(html, { "novel:category" }),
        lastChapter = metaContent(html, { "novel:latest_chapter_name" }),
    }
    local updateTime = metaContent(html, { "novel:update_time" })
    if updateTime ~= "" then
        info.latestUpdateTime = lime.time.parse_offset("YYYY-MM-dd HH:mm", updateTime, TZ_OFFSET)
    end
    return info
end

--- 搜索页与分类页共用 ul.txt-list > li 及 span.s1..s5 结构。
--- row5 的 s4 是作者、s5 是更新时间；row3 只有 s5 作者，因此 s4 优先、s5 兜底。
local function parseBooks(doc, selector)
    local items = lime.dom.selectAll(doc, selector or "ul.txt-list > li")
    if not items or #items == 0 then return {} end

    local books, seen = {}, {}
    for _, liEl in ipairs(items) do
        local sub = lime.dom.parse(lime.dom.html(liEl))
        local titleEl = lime.dom.select(sub, "span.s2 a")
        if titleEl then
            local name = trim(lime.dom.text(titleEl))
            local href = lime.dom.attr(titleEl, "href") or ""
            local url = absolutize(href)
            if name ~= "" and href ~= "" and not seen[url] then
                seen[url] = true
                local kindEl = lime.dom.select(sub, "span.s1")
                local kind = trim(kindEl and lime.dom.text(kindEl) or "")
                kind = kind:gsub("^%[", ""):gsub("%]$", "")
                local authorEl = lime.dom.select(sub, "span.s4") or lime.dom.select(sub, "span.s5")
                books[#books + 1] = buildBookItem(
                    name,
                    authorEl and lime.dom.text(authorEl) or "",
                    url,
                    "",
                    "",
                    { kind = kind }
                )
            end
        end
    end
    return books
end

--- 普通搜索表单使用 GBK 百分号编码；UTF-8 编码会被站点当作不同关键词。
local function searchKeyword(keyword)
    local encodedKeyword, encodeError = lime.crypto.urlEncodeWithCharset(keyword, "gbk")
    if not encodedKeyword then
        error("搜索词编码失败: " .. tostring(encodeError))
    end

    local html = post(SEARCH_URL, "searchkey=" .. encodedKeyword, SEARCH_HEADERS)
    local errorReason = html:match("错误原因：([^<]+)")
    if errorReason then
        error(trim(errorReason))
    end
    return parseBooks(lime.dom.parse(html))
end

-- =====================================================================
-- 能力
-- =====================================================================

local function resourceInfo(bookUrl)
    local fullUrl = absolutize(bookUrl)
    local info = parseBookInfoHtml(get(fullUrl))
    if not info or trim(info.name) == "" then
        error("未找到资源详情")
    end
    return buildBookItem(
        info.name,
        info.author,
        fullUrl,
        absolutize(info.coverImageUrl),
        info.lastChapter,
        {
            intro = info.intro,
            kind = info.kind ~= "" and info.kind or "小说",
            latestUpdateTime = info.latestUpdateTime,
        }
    )
end

local function chapterList(bookUrl)
    local fullUrl = absolutize(bookUrl)
    local doc = lime.dom.parse(get(fullUrl))
    local anchors = lime.dom.selectAll(doc, "#section-list a")
    if not anchors or #anchors == 0 then
        anchors = lime.dom.selectAll(doc, "a")
    end
    if not anchors or #anchors == 0 then
        error("未找到章节列表")
    end

    local chapters, seen = {}, {}
    for _, aEl in ipairs(anchors) do
        local href = lime.dom.attr(aEl, "href") or ""
        if isChapterLink(href) then
            local chapterUrl = absolutize(href, fullUrl)
            if not seen[chapterUrl] then
                seen[chapterUrl] = true
                chapters[#chapters + 1] = {
                    id = chapterUrl,
                    name = trim(lime.dom.text(aEl)),
                    url = chapterUrl,
                    index = #chapters + 1,
                }
            end
        end
    end
    if #chapters == 0 then
        error("未找到章节列表")
    end
    return { chapters = chapters }
end

local function chapterContent(request)
    local fullUrl = absolutize(request.chapter.url)
    local doc = lime.dom.parse(get(fullUrl))
    local contentEl = lime.dom.select(doc, "#content") or lime.dom.select(doc, ".content")
    if not contentEl then
        error("正文节点不存在")
    end

    local paragraphs = splitParagraphs(cleanChapterContent(lime.dom.html(contentEl)))
    if #paragraphs == 0 then
        error("章节内容为空")
    end
    -- 首段通常是重复的章节标题。
    if #paragraphs > 1 then
        table.remove(paragraphs, 1)
    end

    local blocks = {}
    for index, text in ipairs(paragraphs) do
        blocks[#blocks + 1] = {
            id = "text-" .. index,
            type = "text",
            text = text,
        }
    end
    return { blocks = blocks }
end

local function exploreSchema()
    return {
        paginationMode = "page",
        filters = {
            {
                field = "category",
                label = "分类",
                type = "single",
                default = CATEGORIES[1].field,
                options = CATEGORY_OPTIONS,
            },
        },
    }
end

local function search(query)
    query = query or {}
    if (tonumber(query.page) or 1) > 1 then return { records = {} } end
    local keyword = trim(query.keyword or "")
    if keyword == "" then return { records = {} } end
    return { records = searchKeyword(keyword) }
end

--- 分类首页取整页；后续页取站点列表页，只解析分页列表，避免重复“最新入库”。
local function browse(query)
    query = query or {}
    local page = math.max(1, math.floor(tonumber(query.page) or 1))
    local filters = query.filters or {}
    local category = CATEGORIES[1]
    for _, item in ipairs(CATEGORIES) do
        if item.field == filters.category then
            category = item
            break
        end
    end
    if page == 1 then
        return { records = parseBooks(lime.dom.parse(get(BASE .. "/" .. category.field .. "/"))) }
    end
    local url = BASE .. "/list/" .. category.listId .. "_" .. page .. ".html"
    return { records = parseBooks(lime.dom.parse(get(url)), "ul.txt-list-row5 > li") }
end

local function describeResource(request)
    local record = resourceInfo(request.resource.url)
    record.id = request.resource.id
    return record
end

local function listResourceChapters(request)
    return chapterList(request.resource.url)
end

-- =====================================================================
-- 冒烟检测
-- =====================================================================

local function test()
    local results = {}
    local function run(entry, fn)
        local value = fn()
        results[#results + 1] = { entry = entry, status = "passed", message = "可用" }
        return value
    end

    local records = run("search", function()
        local value = search({ keyword = "小说", page = 1 }).records
        if #value == 0 then error("搜索无结果") end
        return value
    end)
    local info = run("resourceInfo", function() return resourceInfo(records[1].url) end)
    local catalog = run("chapterList", function() return chapterList(info.url) end)
    if not catalog.chapters or not catalog.chapters[1] then
        error("目录没有可检测的章节")
    end
    run("chapterContent", function()
        return chapterContent({ resource = { url = info.url }, chapter = catalog.chapters[1] })
    end)
    run("explore", exploreSchema)
    return results
end

return {
    kind = "Novel",
    apiVersion = 1,
    manifest = {
        name = "奇书网",
        package = "com.lime.ai.qishuxia",
        version = "0.1.2",
        author = "ai",
        description = "奇书网 - 好看的小说大全免费在线阅读和 txt 下载",
        homepage = "https://www.qishuxia.com",
        logo = "https://www.qishuxia.com/favicon.ico",
    },
    requires = { "crypto", "dom", "http", "text", "time" },

    capabilities = {
        searchPaginationMode = "none",
        search = search,
        resourceInfo = describeResource,
        chapterList = listResourceChapters,
        chapterContent = chapterContent,
        explore = browse,
        exploreSchema = exploreSchema,
    },
    hooks = {
        test = test,
    },
}
