--[[--
微信读书元数据搜索：匿名网页接口 weread.qq.com/web/search/global，无需登录，只取书名 / 作者 / 简介 / 封面 / 出版社 / 评分

@module koplugin.book.desktop.detail.scrape.platform.weread
--]]

local JSON = require("json")
local Novel = require("desktop.detail.scrape.novel")
local Request = require("http.request")
local Text = require("utils.text")
local logger = require("utils.log")
local _ = require("gettext")

local Weread = {}

--- 微信读书的数据源 id；补详情时要用同一个身份去找 getDetailAsync。
local SOURCE_ID = "weread"

local SEARCH_URL = "https://weread.qq.com/web/search/global"

---@param wire table
---@return Book[]
local function toBooks(wire)
    -- 回包层级不稳定：有时是 results[] → books[] → bookInfo（QuickUI 走的就是这个），
    -- 有时是 books[] 扁平数组。两种都收，免得结构一变就一条都拿不到。
    local items = {}
    local results = wire.results
    if type(results) == "table" and #results > 0 then
        for _i, group in ipairs(results) do
            for _j, row in ipairs(type(group) == "table" and group.books or {}) do
                items[#items + 1] = type(row) == "table" and (row.bookInfo or row) or nil
            end
        end
    end
    if #items == 0 and type(wire.books) == "table" then
        for _i, row in ipairs(wire.books) do
            items[#items + 1] = type(row) == "table" and (row.bookInfo or row) or nil
        end
    end

    local out = {}
    for _idx, info in ipairs(items) do
        if type(info) == "table" and type(info.title) == "string" and info.title ~= "" then
            -- newRating 是千分制（930 = 9.3 分）；有的回包已经是十分制，> 10 才除 100
            local rating = tonumber(info.newRating) or tonumber(info.rating)
            if rating and rating > 10 then rating = rating / 100 end
            -- 字段名各接口不一致：出版时间 publishTime / publishDate，
            -- 简介 intro / description，作者 author / authors，字数 wordCount / totalWords。
            -- 身份要按契约填全：补详情时 getDetailAsync 要靠 stable_id 去拉 /book/info。
            local book_id = info.bookId or info.book_id or info.id
            out[#out + 1] = {
                source_id = SOURCE_ID,
                stable_id = book_id and tostring(book_id) or nil,
                title = info.title,
                authors = info.author or info.authors,
                intro = info.intro or info.description,
                cover = info.cover,
                category = type(info.category) == "string" and info.category or nil,
                series = type(info.series) == "string" and info.series or nil,
                meta = {
                    publisher = info.publisher,
                    published = info.publishTime or info.publishDate,
                    isbn = info.isbn,
                    language = info.language,
                    words = tonumber(info.wordCount or info.totalWords),
                    rating = rating and rating > 0 and { score = rating, by = "weread" } or nil,
                },
            }
        end
    end
    return out
end

---@param query string
---@param cb fun(rows: table[]|nil, err: string|nil)
---@return HttpJob
function Weread.searchAsync(query, cb)
    local url = SEARCH_URL .. "?" .. Text.formEncode({ keyword = query, count = 10 })
    return Request.get(url, {
        accept = "application/json",
        headers = { ["User-Agent"] = Request.randomUA() },
        timeout = require("http.timeout").net(1),
    }, function(raw, err)
        if not raw then
            logger.warn("weread search error:", err)
            cb(nil, err and tostring(err) or _("请求失败"))
            return
        end
        local ok, wire = pcall(JSON.decode, raw)
        if not ok or type(wire) ~= "table" then
            cb(nil, _("响应无效"))
            return
        end
        local books = toBooks(wire)
        local rows = Novel.fromBooks("weread", books)
        if #rows == 0 then
            cb(nil, _("无搜索结果"))
            return
        end
        -- 搜索接口不返回分类（QuickUI 的注释就叫 "fills in fields that search may lack"），
        -- 分类 / 系列 / ISBN 只有 /book/info 详情接口才有。走已登录的数据源补一次。
        local source = require("source.registry").create(SOURCE_ID)
        if not source or type(source.getDetailAsync) ~= "function" then
            cb(rows)
            return
        end
        Novel.enrichAll(source, books, rows, cb)
    end)
end

return Weread
