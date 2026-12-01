-- =====================================================================
-- 配置
-- =====================================================================
local BASE = "https://www.deqixss.com"
local PURIFICATION_KEY = "chapter:purification"
-- 东八区(秒),与 alicesw.lua 一致
local TZ_OFFSET = 8 * 60 * 60

-- 通用 HTTP 头(Edge 149 真实浏览器指纹,deq server 验证 UA ↔ sec-ch-ua 品牌一致性)。
-- 1.0.10 简化:只留必要字段(UA / sec-ch-ua / sec-ch-ua-platform / Accept-Language / Accept-Encoding),
-- 其它 per-step 头在各 step 的 headers 表里单独设置。
-- 之前的 jitter / 频率限制猜测全部作废(curl 实测 .cc 域名无任何反爬)。
local BROWSER_HEADERS = {
    ["User-Agent"] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0",
    ["Accept-Language"] = "zh-CN,zh;q=0.9",
    -- 仅声明宿主 HTTP 客户端已启用的解压格式。
    ["Accept-Encoding"] = "gzip, deflate, br",
    ["sec-ch-ua"] = '"Microsoft Edge";v="149", "Chromium";v="149", "Not)A;Brand";v="24"',
    ["sec-ch-ua-platform"] = '"macOS"',
}

-- 普通页面导航共用头,避免各页面重复维护同一份浏览器请求头。
local NAVIGATION_HEADERS = {
    ["User-Agent"] = BROWSER_HEADERS["User-Agent"],
    ["Accept-Language"] = BROWSER_HEADERS["Accept-Language"],
    ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
    ["Accept-Encoding"] = BROWSER_HEADERS["Accept-Encoding"],
    ["sec-ch-ua"] = BROWSER_HEADERS["sec-ch-ua"],
    ["sec-ch-ua-platform"] = BROWSER_HEADERS["sec-ch-ua-platform"],
    ["Upgrade-Insecure-Requests"] = "1",
    ["Referer"] = BASE .. "/",
    ["Sec-Fetch-Dest"] = "document",
    ["Sec-Fetch-Mode"] = "navigate",
    ["Sec-Fetch-Site"] = "same-origin",
    ["Sec-Fetch-User"] = "?1",
}

-- 探索页分类(同时是 explore() 的 options 数据源)
-- field = URL sortId,label = 显示文案
local CATEGORIES = {
    { field = "0",  label = "全部" },
    { field = "1",  label = "玄幻" },
    { field = "2",  label = "都市" },
    { field = "3",  label = "仙侠" },
    { field = "4",  label = "历史" },
    { field = "5",  label = "科幻" },
    { field = "6",  label = "诸天" },
    { field = "7",  label = "悬疑" },
    { field = "8",  label = "体育" },
    { field = "9",  label = "游戏" },
    { field = "10", label = "综合" },
}

-- 章节列表中需要过滤的"按钮式"链接名(非真实章节)
local CHAPTER_BLACKLIST = {
    ["开始阅读"] = true,
    ["加入书架"] = true,
    ["推荐本书"] = true,
    ["TXT下载"] = true,
}

-- 章节正文中单独成段的站点提示,不包含正文语义。
local CHAPTER_NOISE_PARAGRAPHS = {
    ["最⊥新⊥小⊥说⊥在⊥⊥⊥首⊥发！"] = true,
    ["(本章完)"] = true,
    ["??.??m本最新内容"] = true,
    ["&qt;"] = true,
    ["最后一批邀请码1900人发放，官方反馈群1104270100"] = true,
    ["速读谷"] = true,
    ["速.读.谷"] = true,
    ["速 读 谷"] = true,
    ["速讀谷"] = true,
    ["shudugu.org"] = true,
    ["www.shudugu.org"] = true,
    ["看最新完整章節，就上速讀谷"] = true,
}

-- 站点提示按完整句式匹配。带括号的 101 提示也会插在正文句间。
local CHAPTER_NOISE_PATTERNS = {
    "^更新不易.-看最新章节$",
    "^更新不易.-看最新无错章节$",
    "^更新不易.-最新小说章节$",
    "^本章节未完.-请订阅$",
}
local INLINE_101_NOTICE = "（请记住101%?%?%?%?%?%?%.%?%?%?%?%?%?网站，观看最快的章节更新）"

-- =====================================================================
-- 工具:字符串处理
-- =====================================================================

--- 去除首尾空白(含全角空格 U+3000 / 不间断空格 U+00A0)
local function trim(s)
    if not s or s == "" then return "" end
    local previous
    repeat
        previous = s
        s = s:gsub("^%s+", ""):gsub("%s+$", "")
            :gsub("^　", ""):gsub("　$", "")
            :gsub("^\194\160", ""):gsub("\194\160$", "")
    until s == previous
    return s
end

--- 把可能的相对 URL 拼成绝对 URL
local function absolutize(url, base)
    if not url or url == "" then return url end
    if url:sub(1, 4) == "http" then return url end
    return base .. url
end

--- 从绝对 URL 中取 origin,避免章节 URL 与 token/api 请求跨域。
local function originOf(url)
    if not url then return BASE end
    return url:match("^(https?://[^/]+)") or BASE
end

--- 章节 URL 末尾 /(\d+).html 提取数字 id
local function extractChapterId(url)
    if not url then return 0 end
    local id = url:match(".*/(%d+)%.html")
    return tonumber(id) or 0
end

-- =====================================================================
-- 工具:DOM 包装(我们的 lime.dom 只有 select/text/attr,没有 selectText/selectAttr)
-- =====================================================================

--- legado.dom.selectText 的等价物:取首个匹配元素的 text(无匹配空字符串)
local function selectText(doc, sel)
    local el = lime.dom.select(doc, sel)
    if not el then return "" end
    local t = lime.dom.text(el)
    return t or ""
end

--- legado.dom.selectAttr 的等价物:取首个匹配元素的 attr(无匹配 nil)
local function selectAttr(doc, sel, key)
    local el = lime.dom.select(doc, sel)
    if not el then return nil end
    return lime.dom.attr(el, key)
end

-- =====================================================================
-- 工具:HTTP + JSON 容错
-- =====================================================================

--- GET 包装,失败 throw error;成功返 body
local function httpGet(url, headers)
    local response = lime.http.get(url, headers)
    if response.status < 200 or response.status >= 300 then
        error({ code = 2006, message = "lime.http.get: HTTP " .. tostring(response.status) })
    end
    return response.body
end

--- POST 包装,失败 throw error;成功返 body
local function httpPost(url, body, headers)
    local response = lime.http.post(url, body, headers)
    if response.status < 200 or response.status >= 300 then
        error({ code = 2006, message = "lime.http.post: HTTP " .. tostring(response.status) })
    end
    return response.body
end


-- =====================================================================
-- 工具:章节正文 HTML 清理
-- =====================================================================

local NAMED_HTML_ENTITIES = {
    ["amp"] = "&",
    ["apos"] = "'",
    ["emsp"] = "    ",
    ["gt"] = ">",
    ["lt"] = "<",
    ["middot"] = "·",
    ["nbsp"] = " ",
    ["quot"] = '"',
}

--- 将已验证的 Unicode 标量值编码为 UTF-8;代理区、0 和越界值返回 nil。
local function encodeUnicodeCodePoint(codePoint)
    if not codePoint
        or codePoint < 1
        or codePoint > 0x10FFFF
        or (codePoint >= 0xD800 and codePoint <= 0xDFFF) then
        return nil
    end
    return utf8.char(codePoint)
end

--- 单次解码 HTML 实体;未知或无效实体原样保留,替换结果不会被再次解码。
local function decodeHtmlEntities(s)
    return s:gsub("&([#%w]+);", function(body)
        local decimal = body:match("^#(%d+)$")
        if decimal then
            return encodeUnicodeCodePoint(tonumber(decimal))
        end

        local hexadecimal = body:match("^#[xX]([%da-fA-F]+)$")
        if hexadecimal then
            -- 用十六进制浮点格式解析，超长实体不会因 Lua 整数溢出而变成有效码点。
            return encodeUnicodeCodePoint(tonumber("0x" .. hexadecimal .. "p0"))
        end

        return NAMED_HTML_ENTITIES[body]
    end)
end

--- 将 br 保留为换行,并把 p/div 的边界转换为段落换行。
local function replaceChapterHtmlTag(tag)
    local lowerTag = tag:lower()
    if lowerTag:match("^<br[%s/]*>$") then
        return "\n"
    end
    if lowerTag:match("^</?p[%s/>]") or lowerTag:match("^</?div[%s/>]") then
        return "\n"
    end
    return ""
end

--- 把服务端返回的 HTML 片段清理为纯文本,并保留语义段落边界。
local function cleanChapterContent(s)
    if not s or s == "" then return "" end
    -- Rust 的 String::from_utf8_lossy(在 value_to_json 中)会把非法 UTF-8
    -- 字节替换为 U+FFFD (UTF-8: \227\191\189)。
    -- 2 步清理(不能直接用 \227\191\189+ —— Lua 模式 + 限定符只对单字节生效):
    --   1) 全部替为单个空格(保词边界,优于直接删除)
    --   2) 折叠连续空格为 1 个(避免 "a   b")
    s = s:gsub("\227\191\189", " ")
    s = s:gsub("<[^>]+>", replaceChapterHtmlTag)
    s = decodeHtmlEntities(s)
    s = s:gsub(" +", " ")
    -- 零宽字符清除:每个多字节序列独立 gsub,**不能用字符类 [],
    -- 因为 Lua 字符类按字节匹配,会把"你"="E4 BD A0"中间的
    -- 0xBD 当成独立字节删掉(同一个坑 U+FFFD 也是)
    s = s:gsub("\226\128\139", "")    -- U+200B
        :gsub("\226\128\140", "")    -- U+200C
        :gsub("\226\128\141", "")    -- U+200D
        :gsub("\239\187\191", "")    -- U+FEFF
    return trim(s)
end

--- 提取章节号和求票附注之间的标题，兼容标题中的中文和阿拉伯数字编号。
local function chapterTitleSuffix(s)
    local number, suffix = s:match("^第(.-)章(.*)$")
    if not number or number == "" then return nil end
    for char in number:gmatch(utf8.charpattern) do
        if not ("零〇一二三四五六七八九十百千万亿两半0123456789"):find(char, 1, true) then
            return nil
        end
    end
    return (suffix:gsub("^[%-:]", ""):gsub("^：", "")
        :gsub("^(.*)（.-求月票）$", "%1"):gsub("%([^()]*求月票%)$", ""))
end

--- 标题比较忽略空白，保留原有字词和标点。
local function chapterTitleKey(s)
    return (s:gsub("%s+", ""):gsub("　", ""):gsub("\194\160", ""))
end

--- 仅在首段用章节元数据判断重复标题，元数据缺失时保留首段。
local function isDuplicateChapterHeading(paragraph, chapterName)
    local title = chapterTitleKey(chapterName)
    local suffix = chapterTitleSuffix(title)
    if not suffix then return false end
    local first = chapterTitleKey(paragraph)
    return first == title or (suffix ~= "" and (chapterTitleSuffix(first) or first) == suffix)
end

--- 站点提示按整行精确或固定句式识别,正文中的普通内联词句保持原样。
local function isStandaloneChapterNoise(paragraph)
    local hint = paragraph:gsub("[!%.]$", ""):gsub("！$", ""):gsub("。$", "")
    if CHAPTER_NOISE_PARAGRAPHS[paragraph] or CHAPTER_NOISE_PARAGRAPHS[hint] then return true end
    for _, pattern in ipairs(CHAPTER_NOISE_PATTERNS) do
        if hint:match(pattern) then return true end
    end
    return false
end

--- 未保存过设置时默认启用正文替换净化。
local function isPurificationEnabled()
    return lime.storage.get(PURIFICATION_KEY) ~= "false"
end

-- =====================================================================
-- 工具:数据映射(输出 ResourceDetailVO 字段)
-- =====================================================================

--- 封面 URL:从书籍 URL 提取 articleId 拼图床路径(无 articleId 返回空)
local function buildCoverUrl(bookUrl)
    local id = bookUrl and bookUrl:match("/books/(%d+)/")
    if id then
        return BASE .. "/files/article/image/0/" .. id .. "/" .. id .. "s.jpg"
    end
    return ""
end

--- 从页面提取字数:优先 DOM(span.blue 内 script),回退到原始 HTML 正则
--- towan('数字') 返回单位为"个",直接转换为数字,不乘 10000
local function extractWordCount(doc, html)
    local blueSpans = lime.dom.selectAll(doc, "span.blue")
    for _, span in ipairs(blueSpans) do
        local spanText = lime.dom.text(span) or ""
        local numMatch = spanText:match("towan%('(%d+)'%)")
        if numMatch then
            return tonumber(numMatch) or 0
        end
    end
    local numMatch = html:match("towan%('(%d+)'%)")
    if numMatch then
        return tonumber(numMatch) or 0
    end
    return 0
end

--- 通用 BookItem 构造器(对应 ResourceDetailVO,必填 name/author/url)
local function buildBookItem(name, author, bookUrl, coverImageUrl, lastChapter, opts)
    opts = opts or {}
    return {
        name              = trim(name),
        author            = trim(author or ""),
        url               = bookUrl,
        cover             = coverImageUrl and coverImageUrl ~= "" and { url = coverImageUrl } or nil,
        intro             = "",
        wordCount         = opts.wordCount or 0,
        latestChapter     = trim(lastChapter or ""),
        chapterCount      = opts.chapterCount or 0,
        latestChapterUrl  = opts.latestChapterUrl or "",
        tags              = opts.tags or {},
    }
end

--- 搜索和发现页共用 bookbox 列表解析,保持原有结果字段与 URL 过滤规则。
local function parseBookboxRecords(doc)
    local items = lime.dom.selectAll(doc, "div.bookbox")
    if not items then return {} end

    local results = {}
    for _, itemEl in ipairs(items) do
        local titleEl = lime.dom.select(itemEl, "h4.bookname a")
        local title = titleEl and lime.dom.text(titleEl) or ""
        local bookUrl = titleEl and lime.dom.attr(titleEl, "href") or ""
        if title == "" or bookUrl == "" then goto continue end
        bookUrl = absolutize(bookUrl, BASE)

        local author = ""
        local authorEls = lime.dom.selectAll(itemEl, "div.author") or {}
        for _, authorEl in ipairs(authorEls) do
            local authorText = trim(lime.dom.text(authorEl) or "")
            local name = authorText:match("^作者：(.*)$")
            if name then
                author = trim(name)
                break
            end
        end

        local lastChapterEl = lime.dom.select(itemEl, "div.cat a")
        local lastChapter = lastChapterEl and lime.dom.text(lastChapterEl) or ""
        results[#results + 1] = buildBookItem(
            title,
            author,
            bookUrl,
            buildCoverUrl(bookUrl),
            lastChapter
        )
        ::continue::
    end
    return results
end

-- =====================================================================
-- 普通搜索实现
-- =====================================================================
local function searchKeyword(keyword)

    local headers = {
        ["User-Agent"] = BROWSER_HEADERS["User-Agent"],
        ["Accept-Language"] = BROWSER_HEADERS["Accept-Language"],
        ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
        ["Accept-Encoding"] = BROWSER_HEADERS["Accept-Encoding"],
        ["sec-ch-ua"] = BROWSER_HEADERS["sec-ch-ua"],
        ["sec-ch-ua-platform"] = BROWSER_HEADERS["sec-ch-ua-platform"],
        ["Content-Type"] = "application/x-www-form-urlencoded",
        ["Origin"] = BASE,
        ["Referer"] = BASE .. "/",
        ["Sec-Fetch-Dest"] = "empty",
        ["Sec-Fetch-Mode"] = "cors",
        ["Sec-Fetch-Site"] = "same-origin",
    }
    local body = "searchkey=" .. lime.crypto.urlEncode(tostring(keyword or ""))
        .. "&action=search&searchtype=articlename"
    local html = httpPost(BASE .. "/modules/article/search.php", body, headers)

    local doc = lime.dom.parse(html)

    -- 单本结果优先(og: meta)
    local ogTitle = selectAttr(doc, 'meta[property="og:novel:book_name"]', "content")
    local ogUrl = selectAttr(doc, 'meta[property="og:novel:read_url"]', "content")
    local ogAuthor = selectAttr(doc, 'meta[property="og:novel:author"]', "content")
    local ogCover = selectAttr(doc, 'meta[property="og:image"]', "content")
    local ogLatest = selectAttr(doc, 'meta[property="og:novel:latest_chapter_name"]', "content")
    local ogLatestUrl = selectAttr(doc, 'meta[property="og:novel:latest_chapter_url"]', "content")
    local ogCategory = selectAttr(doc, 'meta[property="og:novel:category"]', "content")

    -- 字数:从 span.blue 内的 script 标签提取 towan('数字')
    local wordCount = extractWordCount(doc, html)

    -- 章节数:数 dl.chapterlist a 数量(同 chapterList 的 selector)
    -- 详情页无完整目录时返 0,library.rs 入库时按 chapterList 实际数量回填
    local chapterLinks = lime.dom.selectAll(doc, "dl.chapterlist a")
    local chapterCount = chapterLinks and #chapterLinks or 0

    if ogTitle and ogUrl and ogUrl ~= "" then
        local item = buildBookItem(ogTitle, ogAuthor, ogUrl, ogCover, ogLatest, {
            wordCount = wordCount,
            chapterCount = chapterCount,
            latestChapterUrl = ogLatestUrl or "",
            tags = ogCategory and { ogCategory } or {},
        })
        return { item }
    end

    -- 列表结果
    return parseBookboxRecords(doc)
end

-- =====================================================================
-- 资源详情 resourceInfo(bookUrl)
-- =====================================================================
local function resourceInfo(bookUrl)
    local html = httpGet(bookUrl, NAVIGATION_HEADERS)

    local doc = lime.dom.parse(html)

    local title = selectText(doc, "h1.booktitle")
    local authorEl = lime.dom.select(doc, 'a.red[title^="作者"]')
    local authorRaw = authorEl and lime.dom.attr(authorEl, "title") or ""
    local author = authorRaw:gsub("作者：", "")
    local coverImageUrl = selectAttr(doc, "img.thumbnail", "src") or ""

    -- 简介(scraper text() 不含属性,无需 legado.dom.remove)
    local intro = selectText(doc, "p.bookintro")

    local kind = selectText(doc, "ol.breadcrumb li:nth-child(2) a")
    local statusEls = lime.dom.selectAll(doc, "span.red")
    local status = ""
    if statusEls and statusEls[1] then
        status = lime.dom.text(statusEls[1])
    end

    local lastChapterEl = lime.dom.select(doc, "a.bookchapter")
    local lastChapter = lastChapterEl and lime.dom.text(lastChapterEl) or ""
    local lastChapterUrl = lastChapterEl and lime.dom.attr(lastChapterEl, "href") or ""

    local latestUpdateTimeEl = lime.dom.select(doc, "p.booktime")
    local latestUpdateTime
    if latestUpdateTimeEl then
        local text = trim(lime.dom.text(latestUpdateTimeEl) or "")

        if text ~= "" then
            local ts, err = lime.time.parse_offset("更新时间：YYYY-MM-dd HH:mm", text, TZ_OFFSET)
            if ts then
                latestUpdateTime = ts
            end
        end
    end
    lime.log.info("latestUpdateTime", latestUpdateTime)

    -- 字数:从 span.blue 内的 script 标签提取 towan('数字')
    local wordCount = extractWordCount(doc, html)

    -- 章节数:数 dl.chapterlist a 数量(同 chapterList 的 selector)
    -- 详情页无完整目录时返 0,library.rs 入库时按 chapterList 实际数量回填
    local chapterLinks = lime.dom.selectAll(doc, "dl.chapterlist a")
    local chapterCount = chapterLinks and #chapterLinks or 0

    -- tags:kind 和 status 作为标签
    local tags = {}
    if trim(kind) ~= "" then
        tags[#tags + 1] = trim(kind)
    end
    if trim(status) ~= "" then
        tags[#tags + 1] = trim(status)
    end

    lime.log.info("chapterCount: " .. tostring(chapterCount))
    return {
        name              = trim(title),
        author            = trim(author),
        url               = bookUrl,
        cover             = coverImageUrl ~= "" and { url = coverImageUrl } or nil,
        intro             = trim(intro),
        wordCount         = wordCount,
        latestChapter     = trim(lastChapter),
        chapterCount      = chapterCount,
        latestChapterUrl  = lastChapterUrl,
        latestUpdateTime  = latestUpdateTime,
        tags              = tags,
        kind              = trim(kind) ~= "" and trim(kind) or (trim(status) ~= "" and trim(status) or "小说"),
        tocUrl            = bookUrl,
    }
end

-- =====================================================================
-- 章节列表 chapterList(bookUrl)
-- =====================================================================
local function chapterList(bookUrl)
    local html = httpGet(bookUrl, NAVIGATION_HEADERS)

    local doc = lime.dom.parse(html)
    local links = lime.dom.selectAll(doc, "dl.chapterlist a")

    local chapters = {}
    local seen = {}
    for _, linkEl in ipairs(links) do
        local url = lime.dom.attr(linkEl, "href")
        local name = lime.dom.text(linkEl)
        if not url or url:sub(1, 10) == "javascript" then goto continue end
        url = absolutize(url, BASE)
        if seen[url] then goto continue end
        local nameTrim = trim(name)
        if CHAPTER_BLACKLIST[nameTrim] then goto continue end
        seen[url] = true
        local chapterId = extractChapterId(url)
        chapters[#chapters + 1] = {
            id    = tostring(chapterId),
            name  = nameTrim,
            url   = url,
            index = chapterId,
        }
        ::continue::
    end

    table.sort(chapters, function(a, b)
        return a.index < b.index
    end)

    for i, c in ipairs(chapters) do
        c.index = i
    end

    return { chapters = chapters }
end

-- =====================================================================
-- 章节正文 chapterContent(chapterUrl)
-- 三步反爬流程:拉页 → 拿 token → 调 API
-- 返回值是 `ChapterBlock[]` 数组(见 Plugin.md §2 / chapterContent 契约):
--   { id = "text-1", type = "text", text = "正文..." }
--   { id = "image-1", type = "image", source = { id = "image-source-1", url = "https://...", headers = { ... } } }
-- 错误处理返回非 0 code,后端把 message 写入失败链路。
-- =====================================================================
local function chapterContent(request)
    local chapterUrl = request.chapter.url
    local chapterBase = originOf(chapterUrl)
    local chapterName = request.chapter.name or ""

    -- 解析 URL 中的 articleId / chapterId
    local articleId, chapterId
    local parts = {}
    for part in chapterUrl:gmatch("[^/]+") do parts[#parts + 1] = part end
    for i, part in ipairs(parts) do
        if part == "books" and parts[i + 1] then
            articleId = parts[i + 1]
        end
    end
    local cidMatch = chapterUrl:match("/(%d+)%.html")
    if cidMatch then chapterId = cidMatch end

    if not articleId or not chapterId then
        error("解析章节ID失败")
    end

    local pageHeaders = {
        ["User-Agent"] = BROWSER_HEADERS["User-Agent"],
        ["Accept-Language"] = BROWSER_HEADERS["Accept-Language"],
        ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
        ["Accept-Encoding"] = BROWSER_HEADERS["Accept-Encoding"],
        ["sec-ch-ua"] = BROWSER_HEADERS["sec-ch-ua"],
        ["sec-ch-ua-platform"] = BROWSER_HEADERS["sec-ch-ua-platform"],
        ["Upgrade-Insecure-Requests"] = "1",
        ["Sec-Fetch-Dest"] = "document",
        ["Sec-Fetch-Mode"] = "navigate",
        ["Sec-Fetch-Site"] = "same-origin",
        ["Sec-Fetch-User"] = "?1",
        ["Referer"] = chapterBase .. "/",
    }
    httpGet(chapterUrl, pageHeaders)

    -- 第 2 步:取 token / timestamp / nonce
    local tokenUrl = chapterBase .. "/scripts/chapter.js.php?aid=" .. articleId
        .. "&cid=" .. chapterId
        .. "&referrer=" .. lime.crypto.urlEncode(chapterUrl)
    local tokenHeaders = {
        ["User-Agent"] = BROWSER_HEADERS["User-Agent"],
        ["Accept-Language"] = BROWSER_HEADERS["Accept-Language"],
        ["Accept"] = "*/*",
        ["Accept-Encoding"] = BROWSER_HEADERS["Accept-Encoding"],
        ["sec-ch-ua"] = BROWSER_HEADERS["sec-ch-ua"],
        ["sec-ch-ua-platform"] = BROWSER_HEADERS["sec-ch-ua-platform"],
        ["Sec-Fetch-Dest"] = "script",
        ["Sec-Fetch-Mode"] = "no-cors",
        ["Sec-Fetch-Site"] = "same-origin",
        ["Referer"] = chapterUrl,
    }
    local tokenHtml = httpGet(tokenUrl, tokenHeaders)

    local token = tokenHtml:match("var chapterToken = '([^']+)'")
    local timestamp = tokenHtml:match("var timestamp = (%d+)")
    local nonce = tokenHtml:match("var nonce = '([^']+)'")
    if not token or not timestamp or not nonce then
        error("获取章节Token失败")
    end

    -- 第 3 步:调 API
    local apiUrl = chapterBase .. "/modules/article/ajax2.php?aid=" .. articleId
        .. "&cid=" .. chapterId
        .. "&token=" .. token
        .. "&timestamp=" .. timestamp
        .. "&nonce=" .. nonce
    local apiHeaders = {
        ["User-Agent"] = BROWSER_HEADERS["User-Agent"],
        ["Accept-Language"] = BROWSER_HEADERS["Accept-Language"],
        ["Accept"] = "application/json, text/javascript, */*; q=0.01",
        ["Accept-Encoding"] = BROWSER_HEADERS["Accept-Encoding"],
        ["sec-ch-ua"] = BROWSER_HEADERS["sec-ch-ua"],
        ["sec-ch-ua-platform"] = BROWSER_HEADERS["sec-ch-ua-platform"],
        ["Origin"] = chapterBase,
        ["Referer"] = chapterUrl,
        ["X-Requested-With"] = "XMLHttpRequest",
        ["Sec-Fetch-Dest"] = "empty",
        ["Sec-Fetch-Mode"] = "cors",
        ["Sec-Fetch-Site"] = "same-origin",
    }
    local apiResponse = httpGet(apiUrl, apiHeaders)

    local data = lime.json.decode(apiResponse)
    if type(data) ~= "table" or type(data.status) ~= "number" then
        error({ code = 2007, message = "得奇小说网章节响应格式无效" })
    end
    if data.status ~= 1 then
        error({ code = 2001, message = "得奇小说网拒绝返回章节内容" })
    end
    if type(data.data) ~= "table" or type(data.data.content) ~= "string" then
        error({ code = 2007, message = "得奇小说网章节响应缺少正文" })
    end

    -- 契约:返回 ChapterBlock[];txt 块按"段落"拆分,
    -- 前端每个 block 对应一个 scroller item(不再二次切分)。
    local cleaned = cleanChapterContent(data.data.content)
    local blocks = {}
    local purify = isPurificationEnabled()
    local firstEligibleChecked = false
    for para in cleaned:gmatch("[^\r\n]+") do
        if purify then
            para = para:gsub(INLINE_101_NOTICE, "")
        end
        para = trim(para)
        if para == "" or (purify and isStandaloneChapterNoise(para)) then
            goto continue
        end
        -- 只检查首个正文段，保留后续同名引用或对话。
        if not firstEligibleChecked then
            firstEligibleChecked = true
            if isDuplicateChapterHeading(para, chapterName) then
                goto continue
            end
        end
        table.insert(blocks, {
            id = "text-" .. tostring(#blocks + 1),
            type = "text",
            text = para,
        })
        ::continue::
    end
    -- 整章无任何正文段落 → 抛错,由后端降级 status=2
    if #blocks == 0 then
        error("章节内容为空")
    end
    return { blocks = blocks }
end

--- 设置页回显当前净化状态，通过保存动作写入插件自己的存储。
local function settingsList()
    return {{
        key = "purification", label = "替换净化", type = "dialog", icon = "Settings", persist = false,
        fields = {{
            field = "enabled", label = "过滤正文中的推广和站点提示", type = "switch",
            required = true, default = isPurificationEnabled(),
        }},
        actions = {{ field = "save", label = "保存", action = "savePurification" }},
    }}
end

--- 保存宿主开关字段的布尔值。
local function settingsAction(request)
    local enabled
    if type(request.data) == "table" then enabled = request.data.enabled end
    if request.action ~= "savePurification"
        or (type(enabled) ~= "boolean" and enabled ~= "true" and enabled ~= "false") then
        error({ code = 2005, message = "无效的替换净化设置" })
    end
    lime.storage.set(PURIFICATION_KEY, tostring(enabled))
    return { ok = true, message = "替换净化设置已保存" }
end

-- =====================================================================
-- 探索页筛选声明 explore.schema — 可选
-- 返回 { supportsPagination = bool, filters = ExploreFilterVO[] }
-- =====================================================================
local function exploreSchema()
    -- 直接复用 CATEGORIES 列表展开成 options
    local options = {}
    for _, c in ipairs(CATEGORIES) do
        options[#options + 1] = { field = c.field, label = c.label }
    end
    return {
        paginationMode = "page",
        filters = {
            {
                field = "category",
                label = "分类",
                type = "single",
                default = "0",
                options = options,
            },
        },
    }
end

-- =====================================================================
-- 普通全局搜索 search({ keyword, page })
-- =====================================================================
local function search(query)
    query = query or {}
    local keyword = query.keyword or ""
    local page = query.page or 1
    if page > 1 then return { records = {} } end
    return { records = searchKeyword(keyword) }
end

-- =====================================================================
-- 发现页浏览 browse({ filters, page })
-- 返回 { records = ResourceDetailVO[], total? }
-- =====================================================================
local function browse(query)
    query = query or {}
    local filters = query.filters or {}
    local page = query.page or 1
    local sortId = "0"
    if filters.category then
        sortId = tostring(filters.category)
    end

    local url = BASE .. "/sort/" .. sortId .. "/" .. page .. ".html"
    local html = httpGet(url, NAVIGATION_HEADERS)
    return { records = parseBookboxRecords(lime.dom.parse(html)) }
end

-- =====================================================================
-- 按能力契约冒烟检测，逐项返回 passed / failed / blocked。
-- =====================================================================
local function test(request)
    local results, records, info, catalog = {}, nil, nil, nil
    local function run(entry, fn)
        local value = fn()
        results[#results + 1] = { entry = entry, status = "passed", message = "可用" }
        return value
    end
    records = run("search", function() local value = search({ keyword = "小说", page = 1 }).records; if #value == 0 then error("搜索无结果") end; return value end)
    info = run("resourceInfo", function() return resourceInfo(records[1].url) end)
    catalog = run("chapterList", function() return chapterList(info.url) end)
    if not catalog.chapters or not catalog.chapters[1] then error("目录没有可检测的章节") end
    run("chapterContent", function() return chapterContent({ resource = { url = info.url }, chapter = catalog.chapters[1] }) end)
    run("explore", exploreSchema)
    return results
end


-- 资源身份由来源明确提供，此来源使用规范 URL 作为稳定 id。
local function resourceRecord(record)
    record.id = record.url

    return record
end

local function searchResources(query)
    local page = search(query)
    for _, record in ipairs(page.records) do resourceRecord(record) end
    return page
end

local function browseResources(query)
    local page = browse(query)
    for _, record in ipairs(page.records) do resourceRecord(record) end
    return page
end

local function describeResource(request)
    local record = resourceRecord(resourceInfo(request.resource.url))
    record.id = request.resource.id
    return record
end

local function listResourceChapters(request)
    return chapterList(request.resource.url, { routeId = request.routeId })
end

return {
    kind = "resource",
    apiVersion = 1,
    manifest = {
        name = "得奇小说网",
        package = "com.lime.ai.deqixs",
        version = "0.1.0",
        author = "ai",
        description = "得奇小说网",
        homepage = BASE,
        logo = BASE .. "/favicon.ico",
    },
    requires = { "crypto", "dom", "http", "json", "log", "storage", "time" },

    capabilities = {
        content = "novel",
        search = searchResources,
        resourceInfo = describeResource,
        chapterList = listResourceChapters,
        chapterContent = chapterContent,
        explore = browseResources,
        exploreSchema = exploreSchema,
    },
    hooks = {
        settings = { list = settingsList, action = settingsAction },
        test = test,
    },
}
