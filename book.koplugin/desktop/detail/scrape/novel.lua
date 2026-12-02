--[[--
数据源元数据搜索：已启用的第三方书源走各自数据源自带的 searchAsync（内置平台搜索见 platform/），
这里只把 Book 映射成刮削统一行（title/author/intro/tags/cover_url/publisher/year/isbn/rating/series/source）

@module koplugin.book.desktop.detail.scrape.novel
--]]

local Text = require("utils.text")

local Novel = {}

--- 语言码规范化：zh-wr / zh_wr / zh_CN / EN → zh / en。
--- 源给的是 BCP-47 之类的完整标记（微信会给出 zh_wr），详情页只认主码。
---@param v string|nil
---@return string
local function langCode(v)
    if type(v) ~= "string" then return "" end
    local code = Text.trim(v):lower():match("^%a+")
    if code and #code <= 3 then return code end
    return ""
end

--- 数据源 Book[] → 统一行。
---@param label string 结果来源标记（评分来源、结果页标题）
---@param books Book[]
---@return table[]
function Novel.fromBooks(label, books)
    local out = {}
    for _idx, book in ipairs(books) do
        local meta = book.meta or {}
        local score = meta.rating and tonumber(meta.rating.score) or 0
        -- 分类是数组：源可能给 "玄幻,都市" 或 "玄幻、都市" 或已经是表。
        -- 分隔符按 book.terms_db.splitTerms 的口径切（逗号 / 分号 / 顿号 / 中点 / 制表）。
        local category = book.category
        if type(category) == "string" then category = Text.trim(category) end
        local terms = require("book.terms_db").splitTerms(type(category) == "string" and category or nil)
        if type(category) == "table" then
            terms = {}
            for _i, item in ipairs(category) do
                item = Text.trim(tostring(item or ""))
                if item ~= "" then terms[#terms + 1] = item end
            end
        end
        out[#out + 1] = {
            title = Text.trim(book.title),
            author = Text.trim(book.authors),
            intro = book.intro or "",
            -- 分类单独留着给 FIELDS 用。在线书的分类往往只来自平台的题材，
            -- 书架上它是空的，刮削是唯一能补上它的路径。
            category = terms,
            tags = terms,
            cover_url = book.cover or "",
            cover_headers = book.cover_headers,
            publisher = Text.trim(meta.publisher),
            year = tostring(meta.published or ""):match("%d%d%d%d") or "",
            isbn = Text.trim(meta.isbn),
            language = langCode(meta.language),
            series_index = meta.series_index and tostring(meta.series_index) or "",
            rating = score > 0 and string.format("%.1f", score) or "",
            series = Text.trim(book.series),
            source = label,
        }
    end
    return out
end

--- 补详情页的结果条数上限。每条一次请求，限速的第一条必然被刮，取前几条足够。
local DETAIL_LIMIT = 5

--- 把详情 Book 合并进行里；只补空的字段，搜索页已有的不覆盖。
---@param row table 刮削行
---@param book Book 详情
local function mergeDetail(row, book)
    local meta = book.meta or {}
    if row.author == "" then row.author = Text.trim(book.authors) end
    if row.intro == "" then row.intro = book.intro or "" end
    if row.cover_url == "" then row.cover_url = book.cover or "" end
    if row.series == "" then row.series = Text.trim(book.series) end
    -- 分类：搜索页常常不带，详情页才给。合并成数组后去重。
    do
        local terms = {}
        local seen = {}
        local function add(v)
            for _idx, item in ipairs(v or {}) do
                item = Text.trim(tostring(item or ""))
                if item ~= "" and not seen[item] then
                    seen[item] = true
                    terms[#terms + 1] = item
                end
            end
        end
        add(row.category)
        if book.category then
            if type(book.category) == "table" then
                add(book.category)
            else
                add(require("book.terms_db").splitTerms(book.category))
            end
        end
        row.category = terms
        row.tags = terms
    end
    if row.publisher == "" then row.publisher = Text.trim(meta.publisher) end
    if row.year == "" then
        row.year = tostring(meta.published or ""):match("%d%d%d%d") or ""
    end
    if row.isbn == "" then row.isbn = Text.trim(meta.isbn) end
    if row.language == "" then row.language = langCode(meta.language) end
    if row.rating == "" and meta.rating and tonumber(meta.rating.score) then
        row.rating = string.format("%.1f", tonumber(meta.rating.score))
        row.source = meta.rating.by or row.source
    end
end

--- 给前 N 条结果补详情页：搜索接口字段往往被裁剪（分类 / 系列 / ISBN / 语言常常没有），
--- 详情接口才全。走数据源自己的 getDetailAsync，源改了刮削不用跟着改。
---@param source BookSource
---@param books Book[] 原始搜索结果
---@param rows table[] 已映射的刮削行
---@param cb fun(rows: table[])
local function enrichAll(source, books, rows, cb)
    if type(source.getDetailAsync) ~= "function" then
        cb(rows)
        return
    end
    local n = math.min(#rows, #books, DETAIL_LIMIT)
    if n == 0 then
        cb(rows)
        return
    end
    local i = 0
    local function next_row()
        i = i + 1
        if i > n then
            cb(rows)
            return
        end
        local index = i
        local book = books[index]
        local identity = {
            source_id = book.source_id, stable_id = book.stable_id, book = book, source = source,
        }
        -- 源可能同步回调（本地缓存命中）也可能异步（真发请求）。用标记保证这一条
        -- 只推进一次：回调推进过后，后面 `if not job` 不会再推进第二次。
        local advanced = false
        local function advance()
            if advanced then return end
            advanced = true
            require("ui/uimanager"):nextTick(next_row)
        end
        local job = source:getDetailAsync(identity, function(detail)
            if detail then pcall(mergeDetail, rows[index], detail) end
            advance()
        end)
        -- 同步返回 nil 句柄：要么已经回调过（advanced 已置位），要么这条补不了。
        -- 两种情况都要继续下一条，否则会卡在原处。
        if not job then advance() end
    end
    next_row()
end

--- 经数据源自带的 searchAsync 搜索。
---@param source_id string
---@param query string
---@param cb fun(results: table[]|nil, err: string|nil)
---@param label string|nil 结果来源标记，缺省同 source_id
---@return { cancel: fun() }|nil
function Novel.viaSource(source_id, query, cb, label)
    local source, err = require("source.registry").create(source_id)
    if not source then
        cb(nil, err)
        return nil
    end
    return source:searchAsync(query, function(res, serr)
        local books = res and res.data
        local rows = books and Novel.fromBooks(label or source_id, books)
        if not rows or #rows == 0 then
            cb(rows, serr)
            return
        end
        enrichAll(source, books, rows, function(enriched)
            cb(enriched, serr)
        end)
    end)
end

Novel.enrichAll = enrichAll

return Novel
