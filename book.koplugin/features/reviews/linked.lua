--[[--
关联书段评：非微信读书的本地书（排版引擎能打开的格式：EPUB、AZW3、TXT、FB2、HTML…）关联一本微信读书书目后，借用它的段评。

关联存在 KOReader 书籍 sidecar（``doc_settings`` 的 ``book_reviews_link``），跟着文件走，不进库。

两个版本的分章常常对不上（本地「第三章」可能是微信「二」的开头），所以不认章号，按内容找：
当前页在全书的位置 ↔ 微信各章按字数累计的区间，取附近的章（两侧留 ``MARGIN``），
再加上当前目录标题对得上的章，最多 ``MAX_CHAPTERS`` 章。各章热点原句后台拉取（源侧有磁盘缓存），
拉到一章就重画一次。

找句（扫一页）：取前一页、本页、后一页的文字，去空白标点后找原句（跨页的句子也能找全），
只认窗口内唯一且与本页重叠的命中，再用命中的原文交排版引擎 ``findText`` 换成 xpointer。
xpointer 与排版无关，找到一次一直有效。扫一页在 Kindle 上要一两百毫秒，不能放在每次翻页里：
当前页没扫过才在绘制时扫，后 ``AHEAD`` 页在空闲 ``IDLE`` 秒后逐页预扫（``findText`` 从当前页往后搜两页，够得着）。
绘制只按页码筛出已定位的句子取屏幕框（页码随排版变，按排版指纹缓存）。

@module koplugin.book.features.reviews.linked
--]]

local PageMarks = require("reader.page_marks")
local UIManager = require("ui/uimanager")
local logger = require("utils.log")
local _ = require("gettext")

local Linked = {}

local KEY = "book_reviews_link"
--- 旧键名（这个功能最早只支持微信读书）。老书的关联存在这里，读到就迁到 KEY 上。
local LEGACY_KEY = "book_reviews_wechat"
--- 一页最多去对的微信章数（每章要发 1 + 热点数/40 个请求）。
local MAX_CHAPTERS = 6
--- 比例对齐的余量（全书比例）。
local MARGIN = 0.05
--- 太短的原句（去标点后不足 4 个汉字）到处都能撞上，不标。
local MIN_BYTES = 12
--- 某章拉取失败后多久再试（秒）：离线、网络抖动后能自己恢复，又不会每次翻页都打一次请求。
local RETRY = 60
--- 翻页后多久预扫（秒）：等翻页刷新完，不跟它抢。
local IDLE = 0.3
--- 往后预扫几页：findText 从当前页往后只搜两页高。
local AHEAD = 2
--- 章名模糊匹配的最低字频重合度：再低就是两本书的章名了。
local TITLE_THRESHOLD = 0.70

---@class ReviewLink
---@field source_id string 关联的是哪个来源
---@field book_id string 该来源里的书目 id
---@field title string|nil
---@field author string|nil
---@field chapter_map table<string, string>|nil 本地章（归一化章名）→ 该来源的章 uid，自动或手动确定的映射

--- 一条段评热点：identity 是该句所属的微信章身份（点按开段评用）。
---@class ReviewEntry
---@field identity BookIdentity
---@field spot ParagraphReviewHotspot

--- 屏上一处段评：句子与它在本屏的框。
---@class ReviewPlacement
---@field entry ReviewEntry
---@field boxes table[]

--- 关联书各微信章热点与在飞拉取，归阅读页（每个 ReaderUI 一份），跨书目复用。
---@class ReviewLinkCache
---@field hotspots table<string, ParagraphReviewHotspot[]> 「bookId\0章 uid」→ 热点
---@field loading table<string, { cancel: fun() }|integer> 在飞句柄，或失败时刻（秒）
---@field pos table<ParagraphReviewHotspot, string[]> 已定位的原句 { pos0, pos1 }
---@field pages table<ParagraphReviewHotspot, integer[]> 已定位原句的 { 起页, 止页 }（随排版失效）
---@field scanned table<integer, integer> 页 → 扫它时的热点数（热点多了要重扫；随排版失效）
---@field hash integer|nil pages / scanned 对应的排版指纹
---@field timer function|nil 待执行的下一页预扫
---@field job { job: { cancel: fun() }, page: integer }|nil 在飞的扫页子进程
---@field logged table<ParagraphReviewHotspot, boolean> 已记过「对不上」日志的原句

-- 关联记录的形状：{ source_id, book_id, title?, chapter_map? }。旧版本和异常写入路径会在同一个
-- 键上留下 true、空表、字符串之类结构不对的残留；布尔和数字不能取字段，透到下游会直接抛错。
local function valid(link)
    return type(link) == "table"
        and type(link.source_id) == "string" and link.source_id ~= ""
        and type(link.book_id) == "string" and link.book_id ~= ""
end
Linked.valid = valid

-- 一本书可以同时关联多个来源（比如句子式的微信 + 段落式的番茄）：两个源的标记样式不同
-- （气泡 / 划线），画在同一页上互不遮挡，页内标记层的互斥还会处理同类源重叠的情况。
-- 存量数据是单条记录，读到就包成一条的列表，写回去时统一用列表。
---@param ui table ReaderUI
---@return ReviewLink[]
function Linked.list(ui)
    if not (ui and ui.doc_settings) then return {} end
    local stored = ui.doc_settings:readSetting(KEY)
    -- 旧键名迁移：读到老的就搬过来并删掉，之后只认新键。
    if stored == nil then
        stored = ui.doc_settings:readSetting(LEGACY_KEY)
        if stored ~= nil and (valid(stored)
                or (type(stored) == "table" and #stored > 0)) then
            ui.doc_settings:saveSetting(KEY, valid(stored) and { stored } or stored)
            ui.doc_settings:delSetting(LEGACY_KEY)
            -- 立刻落盘：迁移只做一次，中途崩掉的话老数据会留在旧键上（功能仍正常，
            -- 下次再迁），但新键已经生效，不会重复写。
            if ui.doc_settings.flush then ui.doc_settings:flush() end
        end
    end
    if stored == nil then return {} end
    if valid(stored) then return { stored } end
    if type(stored) == "table" and #stored > 0 then
        local out = {}
        for _idx, link in ipairs(stored) do
            if valid(link) then out[#out + 1] = link end
        end
        if #out > 0 then return out end
    end
    -- 没法用的残留，顺手删掉，免得每次重绘都再判一遍。
    require("utils.log").warn("book.reviews drop stale link", type(stored))
    ui.doc_settings:delSetting(KEY)
    return {}
end

--- 第一个关联（旧调用方只要单条时用）。
---@param ui table ReaderUI
---@return ReviewLink|nil
function Linked.get(ui)
    return Linked.list(ui)[1]
end

---@param ui table ReaderUI
---@param links ReviewLink[]|nil nil 或空表 = 解除全部关联
function Linked.set(ui, links)
    if not (ui and ui.doc_settings) then return end
    if type(links) == "table" and valid(links) then links = { links } end
    if type(links) == "table" and #links > 0 then
        ui.doc_settings:saveSetting(KEY, links)
    else
        ui.doc_settings:delSetting(KEY)
    end
end

--- 文档能按页取文字、找原句（排版引擎文档；PDF / 漫画没有这套接口）。
---@param document table
---@return boolean
function Linked.supported(document)
    return document.getPageXPointer ~= nil and document.findText ~= nil
end

---@return ReviewLinkCache
function Linked.newCache()
    return { hotspots = {}, loading = {}, pos = {}, pages = {}, scanned = {}, logged = {} }
end

--- 取消在飞拉取与预扫（已拉到的热点、已定位的原句保留）。
---@param cache ReviewLinkCache
function Linked.cancel(cache)
    if cache.timer then
        UIManager:unschedule(cache.timer)
        cache.timer = nil
    end
    if cache.job then
        cache.job.job:cancel()
        cache.job = nil
    end
    for key, job in pairs(cache.loading) do
        if type(job) == "table" then job.cancel() end
        cache.loading[key] = nil
    end
end

local CJK_PUNCT = {
    "　", "，", "。", "：", "；", "、", "！", "？", "“", "”", "‘", "’",
    "《", "》", "（", "）", "【", "】", "·", "—", "…", "「", "」", "『", "』", "～",
    "\226\128\139", "\239\187\191", -- 零宽空格、BOM：微信原句里常夹着
}
local PUNCT = {}
for _idx, p in ipairs(CJK_PUNCT) do PUNCT[p] = true end

--- 去空白标点：两个版本标点、空格常有出入，比文字本身。
--- 同时记下每个保留字在去后串里的字节位置 → 原文字节区间，命中后能截回原文。
---@param raw string
---@return string squashed
---@return table<integer, integer> from 去后串字符首字节 → 原文起点
---@return table<integer, integer> to 去后串字符末字节 → 原文终点
local function squash(raw)
    local parts, from, to, n = {}, {}, {}, 0
    for s, ch, e in raw:gmatch("()(" .. require("utils.text").UTF8_CHAR .. ")()") do
        if not (PUNCT[ch] or ch:match("^[%s%p]$")) then
            parts[#parts + 1] = ch
            from[n + 1] = s
            n = n + #ch
            to[n] = e - 1
        end
    end
    return table.concat(parts), from, to
end
Linked.squash = squash

local DIGITS = { ["零"] = 0, ["〇"] = 0, ["一"] = 1, ["二"] = 2, ["两"] = 2, ["三"] = 3, ["四"] = 4,
    ["五"] = 5, ["六"] = 6, ["七"] = 7, ["八"] = 8, ["九"] = 9 }
local UNITS = { ["十"] = 10, ["百"] = 100, ["千"] = 1000 }

--- 开头的中文数字 → 整数与余下部分（一百零五 = 105，十二 = 12，一九八四 = 1984）；不以中文数字开头返回 nil。
--- 这些字都是 3 字节 UTF-8，逐字比对，不能用字节字符类。
---@param s string
---@return integer|nil, string|nil
local function leadingNumber(s)
    local total, digit, pos = 0, nil, 1
    while true do
        local ch = s:sub(pos, pos + 2)
        if DIGITS[ch] then
            digit = (digit or 0) * 10 + DIGITS[ch]
        elseif UNITS[ch] then
            total = total + (digit or 1) * UNITS[ch]
            digit = nil
        else
            break
        end
        pos = pos + 3
    end
    if pos == 1 then return nil end
    return total + (digit or 0), s:sub(pos)
end

--- 去掉开头的「章 / 回 / 节」。
--- 不能用 "^[章回节]" 这种字符类：Lua 的 [...] 是按**字节**匹配多字节字符的，
--- 一个「章」会被拆成三个候选字节，命中只删掉首字节，剩下两个残字节（章变 乱码）。
-- 「课」也是常见分节单位（教材 / 科普类），
-- 不认它时「第2课 xxx」归一化成「2课xxx」，和云端的「2xxx」对不上。
local CHAPTER_UNITS = { "章", "回", "节", "课" }
local function stripUnit(s)
    for _i, unit in ipairs(CHAPTER_UNITS) do
        if s:sub(1, #unit) == unit then return s:sub(#unit + 1) end
    end
    return s
end

--- 归一化章名：去空白标点；开头的「第 N 章 / 回 / 节」与裸中文序号统一成阿拉伯数字
--- （本地「第一章」与微信「一」都成 1）。部、卷、篇保留，免得与章撞号。
---@param title string|nil
---@return string
local function norm(title)
    local s = squash(tostring(title or ""))
    if s:sub(1, #("第")) == "第" then s = s:sub(#("第") + 1) end
    local num, rest = s:match("^(%d+)(.*)$")
    if not num then num, rest = leadingNumber(s) end
    if not num then return s end
    rest = stripUnit(rest)
    return tostring(tonumber(num)) .. rest
end
Linked.norm = norm

--- 查一章的映射。
---
--- chapter_map 的键是**原始**本地章名；早期版本存的是归一化后的结果，所以原文查不到
--- 时再按归一化查一次，老记录照样命中。所有读 chapter_map 的地方都走这里。
---@param link ReviewLink
---@param title string 本地章名（原文）
---@return string|nil uid 该来源这一章的 uid
function Linked.mapGet(link, title)
    local map = link and link.chapter_map
    local name = tostring(title or "")
    if not map or name == "" then return nil end
    local uid = map[name] or map[norm(name)]
    return (type(uid) == "string" and uid ~= "") and uid or nil
end

--- 记一章的映射（键用原始章名：sidecar 里看得懂，norm 以后改动也不会让旧映射失效）。
---@param link ReviewLink
---@param title string 本地章名（原文）
---@param uid string 该来源这一章的 uid
function Linked.mapSet(link, title, uid)
    local name = tostring(title or "")
    if name == "" or tostring(uid or "") == "" then return end
    link.chapter_map = link.chapter_map or {}
    link.chapter_map[name] = tostring(uid)
end

--- 这一章有没有绑定过。
---@param link ReviewLink
---@param title string 本地章名（原文）
---@return boolean
function Linked.mapHas(link, title)
    return Linked.mapGet(link, title) ~= nil
end

--- 第 page 页所在的本地目录标题：每一层取页码不超过 page 的最后一项（章、节各一个）。
---@param toc table[] document:getToc()（带 page、depth）
---@param page integer
---@return string[]
function Linked.titlesAt(toc, page)
    local by_depth = {}
    for _idx, item in ipairs(toc) do
        if item.page <= page then by_depth[item.depth or 1] = item.title end
    end
    local out = {}
    for depth = 1, table.maxn(by_depth) do
        if by_depth[depth] then out[#out + 1] = by_depth[depth] end
    end
    return out
end

--- 微信章 → 章名与小节名的归一化结果。每次翻页都要拿整本目录比，目录表不换就不重算。
local names_of = setmetatable({}, { __mode = "k" })

---@param chapter BookChapter
---@return string[]
local function names(chapter)
    local list = names_of[chapter]
    if not list then
        list = { norm(chapter.title) }
        for _anchor_idx, anchor in ipairs(chapter.anchors or {}) do list[#list + 1] = norm(anchor.title) end
        names_of[chapter] = list
    end
    return list
end

--- 章名或章内小节名归一化后满足 test 的微信章。
---@param chapters BookChapter[]
---@param test fun(name: string): boolean
---@return BookChapter[]
local function find(chapters, test)
    local out = {}
    for _idx, chapter in ipairs(chapters) do
        for _name_idx, name in ipairs(names(chapter)) do
            if test(name) then
                out[#out + 1] = chapter
                break
            end
        end
    end
    return out
end

--- a 以 b 开头，且不是把数字从中间截开（1 不算 10 的前缀）。
---@param a string
---@param b string
---@return boolean
local function startsWith(a, b)
    return #a > #b and a:sub(1, #b) == b and not (b:match("%d$") and a:sub(#b + 1, #b + 1):match("%d"))
end

--- 两串归一化后的字频重合度 0..1：容忍两边章号不同、尾部多了「（1）」这类标记，
--- 只要主体文字基本一致就算同一个章。本地「39催尿的癞蛤蟆粉1」对云端「2催尿的癞蛤蟆粉」
--- 得分 7/10，够过阈值；纯靠标题全等/前缀则一个也对不上。
---@param a string
---@param b string
---@return number
local function overlapScore(a, b)
    a, b = norm(a), norm(b)
    if a == "" or b == "" then return 0 end
    local ca, cb, na, nb = {}, {}, 0, 0
    for ch in a:gmatch(require("utils.text").UTF8_CHAR) do
        ca[ch] = (ca[ch] or 0) + 1
        na = na + 1
    end
    for ch in b:gmatch(require("utils.text").UTF8_CHAR) do
        cb[ch] = (cb[ch] or 0) + 1
        nb = nb + 1
    end
    local common = 0
    for ch, n in pairs(ca) do
        local other = cb[ch] or 0
        common = common + (n < other and n or other)
    end
    return common / math.max(na, nb)
end

--- 模糊匹配：分数最高且过阈值的那一章（同分不取，避免多卷同号时瞎猜）。
---@param chapters BookChapter[]
---@param title string 本地章名
---@return BookChapter|nil
function Linked.bySimilarity(chapters, title)
    local best, best_score, tie = nil, nil, false
    for _idx, chapter in ipairs(chapters) do
        for _name_idx, name in ipairs(names(chapter)) do
            local score = overlapScore(title, name)
            if score >= TITLE_THRESHOLD then
                if not best_score or score > best_score + 1e-6 then
                    best, best_score, tie = chapter, score, false
                elseif math.abs(score - best_score) <= 1e-6 then
                    tie = true
                end
            end
        end
    end
    return tie and nil or best
end

--- 本地标题 → 微信章：先比全等，没有再比前缀（一方是另一方开头），只认唯一命中。
---@param chapters BookChapter[] 微信目录
---@param titles string[]
---@return BookChapter[] 按标题顺序、去重
function Linked.byTitle(chapters, titles)
    local out, seen = {}, {}
    for _idx, title in ipairs(titles) do
        local want = norm(title)
        if want ~= "" then
            local hits = find(chapters, function(name) return name == want end)
            if #hits == 0 then
                hits = find(chapters, function(name)
                    return name ~= "" and (startsWith(name, want) or startsWith(want, name))
                end)
            end
            local chapter = #hits == 1 and hits[1] or nil
            if chapter and not seen[chapter] then
                seen[chapter] = true
                out[#out + 1] = chapter
            end
        end
    end
    return out
end

--- 全书位置 at（0..1）要去对的微信章：标题对上的在前，其余按字数比例落在 at ± MARGIN 内、离 at 近的在前。
---@param chapters BookChapter[] 微信目录（带 words）
---@param titles string[] 当前页的本地目录标题
---@param at number
---@param limit integer|nil 候选章上限，默认 MAX_CHAPTERS
---@return BookChapter[]
function Linked.candidates(chapters, titles, at, limit)
    local out, seen = {}, {}
    for _idx, chapter in ipairs(Linked.byTitle(chapters, titles)) do
        seen[chapter] = true
        out[#out + 1] = chapter
    end
    -- 标题全等/前缀都对不上时（章号错位、多卷同号等），再按章名模糊匹配。
    -- 模糊命中也不进 seen 之外的特殊处理：它只是又一种「可能对上的章」。
    if #out == 0 then
        for _idx, title in ipairs(titles) do
            local similar = Linked.bySimilarity(chapters, title)
            if similar and not seen[similar] then
                seen[similar] = true
                out[#out + 1] = similar
            end
        end
    end
    local total = 0
    for _idx, chapter in ipairs(chapters) do total = total + (chapter.words or 0) end
    if total > 0 then
        local near, acc = {}, 0
        for _idx, chapter in ipairs(chapters) do
            local s = acc / total
            acc = acc + (chapter.words or 0)
            local e = acc / total
            if e > at - MARGIN and s < at + MARGIN and not seen[chapter] then
                near[#near + 1] = { chapter = chapter, distance = math.abs((s + e) / 2 - at) }
            end
        end
        table.sort(near, function(x, y) return x.distance < y.distance end)
        for _idx, item in ipairs(near) do out[#out + 1] = item.chapter end
    end
    for i = #out, (limit or MAX_CHAPTERS) + 1, -1 do out[i] = nil end
    return out
end

--- 第 p 页的文字。最后一页没有「下一页起点」可截，只在它就是当前屏时取屏幕文字。
---@param ui table
---@param p integer
---@param page integer 当前页
---@param count integer 总页数
---@return string
local function pageText(ui, p, page, count)
    local document = ui.document
    if p < 1 or p > count then return "" end
    if p < count then
        return document:getTextFromXPointers(document:getPageXPointer(p), document:getPageXPointer(p + 1), true) or ""
    end
    if p ~= page then return "" end
    local width, height = PageMarks.screenSize(ui)
    local range = document:getTextFromPositions({ x = 0, y = 0 }, { x = width, y = height }, true)
    return range and range.text or ""
end

--- 扫第 p 页（在子进程里跑：要访问排版引擎，只读，结果经 JSON 回主进程）：
--- 前一页 + 本页 + 后一页文字里找未定位的原句，唯一且与本页重叠的交 findText 换成 xpointer。
---@param ui table ReaderUI
---@param entries ReviewEntry[]
---@param cache ReviewLinkCache
---@param p integer
---@return { found: table<integer, string[]>, why: table<integer, string> } 按热点序号
local function scan(ui, entries, cache, p)
    local document = ui.document
    local page, count = PageMarks.currentPage(ui), document:getPageCount()
    local prev, cur = pageText(ui, p - 1, page, count), pageText(ui, p, page, count)
    local raw = prev .. cur .. pageText(ui, p + 1, page, count)
    local cur0, cur1 = #prev + 1, #prev + #cur
    local squashed, from, to = squash(raw)
    local result = { found = {}, why = {} }
    for i, entry in ipairs(entries) do
        local spot = entry.spot
        if not cache.pos[spot] then
            -- 段落级热点（带条数气泡，如番茄）在源侧补的是整段原文，不是评论划的那一句。
            -- 走原文直查：squash 会剔掉标点，pos1 停在末字，气泡就压在句号上；
            -- 原文查找让 pos1 自然落在段末标点之后。句子级热点（微信）仍走 squash。
            local needle, haystack, origin
            if spot.badge then
                needle, haystack, origin = spot.text, raw, nil
            else
                needle, haystack, origin = squash(spot.text), squashed, from
            end
            local s, e = nil, nil
            if #needle >= MIN_BYTES then s, e = haystack:find(needle, 1, true) end
            local s0 = s and (origin and origin[s] or s)
            local e0 = e and (origin and to[e] or e)
            if s and s0 <= cur1 and e0 >= cur0 then
                if haystack:find(needle, e + 1, true) then
                    result.why[i] = "ambiguous"
                else
                    for _match_idx, match in ipairs(document:findText(raw:sub(s0, e0), 0, 0, false, nil, false, 10) or {}) do
                        if document:getPageFromXPointer(match.start) <= p and document:getPageFromXPointer(match["end"]) >= p then
                            result.found[i] = { match.start, match["end"] }
                            break
                        end
                    end
                    if not result.found[i] then result.why[i] = "findText miss" end
                end
            elseif not s and #needle >= MIN_BYTES then
                -- 开头对上、整句对不上：两版文字有出入（错字、增删），记下好比对。
                local hs = haystack:find(needle:sub(1, MIN_BYTES), 1, true)
                if hs and (origin and from[hs] or hs) <= cur1 then result.why[i] = "differs" end
            end
        end
    end
    return result
end

--- 收下一页的扫描结果。排版已变（指纹对不上）的只收 xpointer（与排版无关），不记「已扫」。
---@param entries ReviewEntry[]
---@param cache ReviewLinkCache
---@param p integer
---@param hash integer
---@param result { found: table<integer, string[]>, why: table<integer, string> }|nil nil = 子进程失败
---@return integer 新定位的句子数
local function apply(entries, cache, p, hash, result)
    result = result or { found = {}, why = {} }
    local located = 0
    -- 子进程结果走 JSON，稀疏的热点序号回来是字符串键
    -- 序号稀疏时 rapidjson 编成数组，空位解成 json.null（函数值），只收 xpointer 对。
    for key, pos in pairs(result.found) do
        if type(pos) == "table" then
            cache.pos[entries[tonumber(key)].spot] = pos
            located = located + 1
        end
    end
    for key, why in pairs(result.why) do
        local spot = entries[tonumber(key)].spot
        if not cache.logged[spot] then
            cache.logged[spot] = true
            -- 本地有、云端无：不记日志。
            if why ~= "differs" then
                logger.info("book.reviews unmatched", why, "page", p, "quote", spot.text)
            end
        end
    end
    -- 失败也记已扫：否则每次重绘都再开一个必败的子进程。
    if cache.hash == hash then cache.scanned[p] = #entries end
    return located
end

--- 起一个子进程扫第 p 页，同一时刻只有一个；扫完收下结果，有新定位就重画，再排后几页的预扫。
---@param ui table ReaderUI
---@param entries ReviewEntry[]
---@param cache ReviewLinkCache
---@param p integer
---@param page integer 当前页
---@param redraw fun()
local function startScan(ui, entries, cache, p, page, redraw)
    if cache.job then
        if cache.job.page == p then return end
        cache.job.job:cancel()
        cache.job = nil
    end
    local hash = cache.hash
    local function finish(result)
        cache.job = nil
        if not ui.document then return end
        if apply(entries, cache, p, hash, result) > 0 then redraw() end
        -- 翻走了就不接着排旧页的预扫，下次绘制会重排。
        if PageMarks.currentPage(ui) == page then Linked.scheduleScan(ui, entries, cache, page, redraw) end
    end
    local job = require("workers.job").run(function() return scan(ui, entries, cache, p) end, {
        name = "reviews.scan",
        kind = "light",
        timeout = 30,
        on_done = finish,
        on_failed = function(err)
            logger.warn("book.reviews scan failed", err)
            finish(nil)
        end,
    })
    if not job.settled then cache.job = { job = job, page = p } end
end

--- 空闲后逐页预扫当前页之后 AHEAD 页里没扫过的；视口变了（翻页、关书）就作废。
---@param ui table ReaderUI
---@param entries ReviewEntry[]
---@param cache ReviewLinkCache
---@param page integer 当前页
---@param redraw fun()
function Linked.scheduleScan(ui, entries, cache, page, redraw)
    if cache.timer then UIManager:unschedule(cache.timer) end
    cache.timer = nil
    local last = math.min(page + AHEAD, ui.document:getPageCount())
    local p = page + 1
    while p <= last and cache.scanned[p] == #entries do p = p + 1 end
    if p > last then return end
    local key = PageMarks.viewKey(ui, 0)
    cache.timer = require("ui.guard").wrap("reviews scan", function()
        cache.timer = nil
        if not key or PageMarks.viewKey(ui, 0) ~= key then return end
        startScan(ui, entries, cache, p, page, redraw)
    end)
    UIManager:scheduleIn(IDLE, cache.timer)
end

--- 当前屏的段评：当前页没扫过先后台扫（扫完重画），再按页码筛出已定位的句子取屏幕框；之后排后几页的预扫。
---@param ui table ReaderUI
---@param entries ReviewEntry[]
---@param cache ReviewLinkCache
---@param redraw fun() 新定位了句子，重画
---@return ReviewPlacement[]
function Linked.place(ui, entries, cache, redraw)
    local document = ui.document
    if not PageMarks.canMapXPointers(document) then
        return {}
    end
    local hash = PageMarks.renderingHash(document)
    if cache.hash ~= hash then
        cache.hash, cache.pages, cache.scanned = hash, {}, {}
    end
    local page = PageMarks.currentPage(ui)
    if cache.scanned[page] ~= #entries then
        startScan(ui, entries, cache, page, page, redraw)
    end
    -- 双栏、滚动模式一屏最多跨两页。
    local width, height = PageMarks.screenSize(ui)
    local out = {}
    for _idx, entry in ipairs(entries) do
        local pos = cache.pos[entry.spot]
        local span = pos and cache.pages[entry.spot]
        if pos and not span then
            span = { document:getPageFromXPointer(pos[1]), document:getPageFromXPointer(pos[2]) }
            cache.pages[entry.spot] = span
        end
        if span and span[1] <= page + 1 and span[2] >= page then
            local boxes = {}
            for _box_idx, box in ipairs(document:getScreenBoxesFromPositions(pos[1], pos[2], true) or {}) do
                if PageMarks.intersects(box, width, height) then boxes[#boxes + 1] = box end
            end
            if #boxes > 0 then
                -- 定位结果原本只在 cache.pos 里，长按存笔记（sheet:located）读的是 spot 上的
                -- pos0/pos1，不写回就会提示「这句原文没法定位」。xpointer 与排版无关，写回是安全的。
                entry.spot.pos0, entry.spot.pos1 = pos[1], pos[2]
                out[#out + 1] = { entry = entry, boxes = boxes }
            end
        end
    end
    if not cache.job then Linked.scheduleScan(ui, entries, cache, page, redraw) end
    return out
end

--- 本地章名（归一化）→ 该来源的章。先查 chapter_map（自动或手动确定的映射），
--- 没有就按章名模糊匹配，成功后写回 chapter_map，之后翻页直接命中。
---@param link ReviewLink
---@param remote_toc BookChapter[]
---@param local_title string
---@return BookChapter|nil
---@param ui table|nil ReaderUI；给了才把新确定的映射写回 sidecar
local function chapterOf(link, remote_toc, local_title, ui)
    if tostring(local_title or "") == "" then return nil end
    local mapped = Linked.mapGet(link, local_title)
    if mapped then
        for _idx, chapter in ipairs(remote_toc) do
            if tostring(chapter.uid or "") == mapped then return chapter end
        end
    end
    local best = Linked.bySimilarity(remote_toc, local_title)
    if best then
        Linked.mapSet(link, local_title, tostring(best.uid or ""))
        -- 写回 sidecar：Linked.list 每次都重新 readSetting，只改内存里这个对象的话
        -- 下次读回来还是旧的，映射等于没存 —— 表现就是每次开书都从头再配一遍。
        if ui then
            local links = {}
            for _idx, item in ipairs(Linked.list(ui)) do
                if item.source_id == link.source_id and item.book_id == link.book_id then
                    item = link
                end
                links[#links + 1] = item
            end
            Linked.set(ui, links)
        end
    end
    return best
end

--- 自己的划线（含私密）并进同一批标记。
--- 云端 bookmarklist 一次就能拿到整本的划线，比按章拉段评省事；这里只挑出与
--- 当前这批来源章对得上的，转成和热点同样的 spot 结构交给上层定位。
---@param ui table
---@param source ParagraphReviewSource
---@param link ReviewLink
---@param chapter BookChapter
---@param identity BookIdentity 来源侧身份（chapter_idx = chapter.idx）
---@param key string
---@param cache ReviewLinkCache
---@param entries ReviewEntry[]
---@param redraw fun()
---@param hotspots WechatReviewHotspot[]|nil 本章的段评热点，用来记下同句的段评条数
function Linked.appendOwnNotes(ui, source, link, chapter, identity, key, cache, entries, redraw, hotspots)
    if link.pull_own_notes ~= true then return end
    -- 扩展源没装或建不出来时 source 是 nil：这一项就是没有数据，不是错误。
    if type(source) ~= "table" or type(source.pullNotesAsync) ~= "function" then return end
    cache.own_notes = cache.own_notes or {}
    cache.own_loading = cache.own_loading or {}
    -- 同句的段评条数每次现算：段评是异步拉的，笔记缓存时它可能还没到，
    -- 把当时的 0 固化下来，之后再有点评也不会续拉。
    local total_by_range = {}
    for _spot_idx, spot in ipairs(hotspots or {}) do
        if spot.range then total_by_range[spot.range] = spot.total or 0 end
    end
    local notes = cache.own_notes[key]
    if notes then
        for _idx, spot in ipairs(notes) do
            spot.total = total_by_range[spot.range] or 0
            entries[#entries + 1] = { identity = identity, spot = spot }
        end
        return
    end
    local loading = cache.own_loading[key]
    if loading and not (type(loading) == "number" and os.time() - loading >= RETRY) then return end
    local done = false
    -- 拉整本：一次请求换全部划线，再挑本章的。
    local job = source:pullNotesAsync({ source_id = source.id, stable_id = link.book_id, source = source },
        function(annotations, err)
            done = true
            if not annotations then
                logger.warn("book.reviews own notes failed", err)
                cache.own_loading[key] = os.time()
                return
            end
            cache.own_loading[key] = nil
            -- toAnnotations 已把云端章 uid 换成来源目录里的章号（Toc.index），
            -- 和 chapter.idx 同一套编号，直接比即可。
            -- total 不在这里定死：段评可能还没拉回来，交给下次进 appendOwnNotes 时现算。
            local list = {}
            for _idx, ann in ipairs(annotations) do
                local range, text = ann.wr_range, ann.text
                if type(range) == "string" and range ~= ""
                        and type(text) == "string" and text ~= ""
                        and tonumber(ann.chapter_idx) == chapter.idx then
                    list[#list + 1] = {
                        range = range,
                        text = text,
                        total = 0,
                        own = true,
                        note = ann.note,
                        datetime = ann.datetime,
                    }
                end
            end
            cache.own_notes[key] = list
            logger.info("book.reviews own notes", chapter.idx, chapter.title, "count", #list)
            redraw()
        end)
    if not done then cache.own_loading[key] = job end
end

--- 当前页附近该来源章的热点；还没拉的发起后台拉取（拉到后 redraw），失败的过 RETRY 秒再试。
---@param ui table
---@param source ParagraphReviewSource
---@param link ReviewLink
---@param toc BookChapter[]
---@param cache ReviewLinkCache
---@param redraw fun()
---@return ReviewEntry[]
function Linked.entries(ui, source, link, toc, cache, redraw)
    local document = ui.document
    local book_id = link.book_id
    local page = PageMarks.currentPage(ui)
    local at = (page - 1) / document:getPageCount()
    local titles = Linked.titlesAt(document:getToc() or {}, page)
    -- 先看 chapter_map 有没有当前页这一章：自动或手动确定的映射最准，命中就不再多拉别的章。
    local picked, picked_depth
    for i = #titles, 1, -1 do
        local chapter = chapterOf(link, toc, titles[i], ui)
        if chapter then picked, picked_depth = chapter, i break end
    end
    -- 云端一章往往盖住本地的整段小节：EPUB 是「第2章 → 第2课/第3课…」两层，
    -- 而云端只有「第2章」这一章。上面命中的可能是上层标题，进度库记的却是最深那层
    -- （「第2课 …」），只映射上层的话上报时按深层名查不到。所以把命中的这一层
    -- 及其所有子层都指到同一章。
    if picked and picked_depth and picked_depth < #titles then
        for i = picked_depth + 1, #titles do
            if not Linked.mapHas(link, titles[i]) then
                Linked.mapSet(link, titles[i], tostring(picked.uid or ""))
            end
        end
        if ui then
            local links = {}
            for _idx, item in ipairs(Linked.list(ui)) do
                if item.source_id == link.source_id and item.book_id == link.book_id then
                    item = link
                end
                links[#links + 1] = item
            end
            Linked.set(ui, links)
        end
    end
    local chapters = picked and { picked } or Linked.candidates(toc, titles, at)
    if not picked and #chapters > 0 then
        -- 标题匹配整体失败（上面候选全来自位置比例）时，说明这一章没配上：
        -- 弹云端目录让用户手动选，选完重画。每章只弹一次，别翻页时反复弹。
        local any_mapped = false
        for i = #titles, 1, -1 do
            if Linked.mapHas(link, titles[i]) then
                any_mapped = true
                break
            end
        end
        if not any_mapped and not cache.picker_shown then
            cache.picker_shown = true
            Linked.pickChapter(ui, link, toc, redraw)
        end
    end
    local entries = {}
    for _idx, chapter in ipairs(chapters) do
        local identity = { source_id = source.id, stable_id = book_id, chapter_idx = chapter.idx, source = source }
        local key = book_id .. "\0" .. tostring(chapter.uid)
        -- 两个数据源各有自己的开关：拉取段评（他人，公开）、拉取笔记（含私密）。
        -- 各自缺席就整块不拉，用户可以只看其中一边。
        local hotspots
        if link.pull_reviews == true then
            hotspots = cache.hotspots[key]
            local loading = cache.loading[key]
            if not hotspots and (not loading or (type(loading) == "number" and os.time() - loading >= RETRY)) then
                local done = false
                local job = source:paragraphHotspotsAsync(identity, function(fetched, err)
                    done = true
                    if not fetched then
                        logger.warn("book.reviews chapter failed", chapter.idx, err)
                        cache.loading[key] = os.time()
                        return
                    end
                    cache.loading[key] = nil
                    cache.hotspots[key] = fetched
                    logger.info("book.reviews chapter", chapter.idx, chapter.title, "hotspots", #fetched)
                    redraw()
                end)
                if not done then cache.loading[key] = job end
            end
        end
        -- 自己的笔记排在段评前面：绘制先到先占位，同一句两样都有时点按落在笔记上，
        -- 弹窗里再把自己的想法摆第一行、段评接在后面。
        Linked.appendOwnNotes(ui, source, link, chapter, identity, key, cache, entries, redraw, hotspots)
        if hotspots then
            for _spot_idx, spot in ipairs(hotspots) do
                entries[#entries + 1] = { identity = identity, spot = spot }
            end
        end
    end
    return entries
end

--- 手动把某个本地章绑到来源里的某一章（v0.7.3 的做法：自动对不上时弹云端目录让用户选）。
---@param ui table ReaderUI
---@param link ReviewLink
---@param remote_toc BookChapter[]
---@param on_done fun()
function Linked.pickChapter(ui, link, remote_toc, on_done)
    local List = require("ui/themes/widgets/list")
    local T = require("ffi/util").template
    local page = PageMarks.currentPage(ui)
    local titles = Linked.titlesAt(ui.document:getToc() or {}, page)
    local local_title = titles[#titles] or ""
    local items = {}
    for i, chapter in ipairs(remote_toc) do
        items[#items + 1] = {
            text = string.format("%d. %s", i, chapter.title or ""),
            callback = function()
                if local_title ~= "" then
                    Linked.mapSet(link, local_title, tostring(chapter.uid or ""))
                    -- 写回 sidecar，否则 Linked.list 下次读回来没有这条映射，
                    -- 同一章每次开书都要再问一遍。
                    local links = {}
                    for _idx, item in ipairs(Linked.list(ui)) do
                        if item.source_id == link.source_id and item.book_id == link.book_id then
                            item = link
                        end
                        links[#links + 1] = item
                    end
                    Linked.set(ui, links)
                end
                if on_done then on_done() end
            end,
        }
    end
    if #items == 0 then return end
    -- 这个是自动弹的（翻到对不上的章就弹），标题带上「关联书源」四个字，
    -- 用户一眼能认出它和关联书源有关，而不是凭空冒出来的框。
    List:new{
        title = local_title ~= "" and T(_("关联书源：请选择「%1」对应的章节"), local_title)
            or _("关联书源：请选择对应的章节"),
        items = items,
        item_per_page = 15,
    }:show()
end

--- 关联的微信目录；旧格式目录没有章节字数，强制重拉一次。
---@param source ParagraphReviewSource
---@param book_id string
---@param cb fun(toc: BookChapter[]|nil, err: string|nil)
---@return { cancel: fun() }
function Linked.tocAsync(source, book_id, cb)
    local book = { source_id = source.id, stable_id = book_id }
    local job
    job = source:loadTocAsync(book, function(toc, err)
        if toc and source.isTocCurrent and not source:isTocCurrent(toc) then
            job = source:refreshTocAsync(book, cb)
            return
        end
        cb(toc, err)
    end)
    return { cancel = function()
        if job then job.cancel() end
    end }
end

--- 单个来源的段评目标：键只认来源与书目；fetch 拉该来源目录，place 按当前页拉章、找句、取框。
---@param ui table ReaderUI
---@param link ReviewLink
---@param source ParagraphReviewSource
---@param cache ReviewLinkCache
---@param redraw fun()
---@return table
local function linkTarget(ui, link, source, cache, redraw)
    return {
        key = "link\0" .. tostring(link.source_id) .. "\0" .. link.book_id,
        fetch = function(cb) return Linked.tocAsync(source, link.book_id, cb) end,
        place = function(toc)
            return Linked.place(ui, Linked.entries(ui, source, link, toc, cache, redraw), cache, redraw)
        end,
    }
end

--- 关联书的段评目标。一本书可以同时关联多个来源：各自按自己的开关拉取，
--- 并行取目录、合并定位结果，页内按各自的样式画（有 badge 的走气泡，没有的走划线）。
---@param ui table ReaderUI
---@param cache ReviewLinkCache
---@param redraw fun() 某章热点到了，重画
---@return { key: string, fetch: fun(cb: fun(tocs: table[]|nil, err: string|nil)): { cancel: fun() }, place: fun(tocs: table[]): ReviewPlacement[] }|nil
function Linked.target(ui, cache, redraw)
    if not Linked.supported(ui.document) then return nil end
    local Lender = require("features.reviews.lender")
    local targets = {}
    for _idx, link in ipairs(Linked.list(ui)) do
        local source = Lender.get(link.source_id) --[[@as ParagraphReviewSource|nil]]
        -- 两个数据源各有自己的开关，任一开着就要建 target：
        --   拉取段评      走来源全局的「显示段评」，再由这本书自己的开关放行；
        --   拉取我的划线  与「显示段评」无关 —— 那是自己的数据，不是别人的评论。
        local want_reviews = link.pull_reviews == true and source ~= nil
            and source:configured() and source:paragraphReviewsEnabled()
        local want_own = link.pull_own_notes == true and source ~= nil
            and source:configured() and type(source.pullNotesAsync) == "function"
        if want_reviews or want_own then
            targets[#targets + 1] = linkTarget(ui, link, source, cache, redraw)
        end
    end
    if #targets == 0 then
        require("utils.log").info("book.reviews no target")
        return nil
    end
    if #targets == 1 then return targets[1] end
    local keys = {}
    for i, t in ipairs(targets) do keys[i] = t.key end
    return {
        key = table.concat(keys, "\0"),
        fetch = function(cb)
            -- 并行拉各源的目录：任一失败只丢它自己，其余照常定位，别让一个源拖垮全部。
            local results, pending = {}, #targets
            local jobs, cancelled, failed = {}, false, false
            for i, t in ipairs(targets) do
                local function settle(data)
                    if cancelled then return end
                    pending = pending - 1
                    if data then results[i] = data else failed = true end
                    if pending == 0 then
                        if #results == 0 then cb(nil) else cb(results) end
                    end
                end
                local job = t.fetch(settle)
                if job then jobs[i] = job end
            end
            return { cancel = function()
                cancelled = true
                for _idx, job in pairs(jobs) do job.cancel() end
            end }
        end,
        place = function(tocs)
            if type(tocs) ~= "table" then return {} end
            local out = {}
            for i, t in ipairs(targets) do
                local toc = tocs[i]
                if type(toc) == "table" then
                    for _idx, placement in ipairs(t.place(toc)) do out[#out + 1] = placement end
                end
            end
            return out
        end,
    }
end

---@param identity BookIdentity
---@return string
local function linkKey(identity)
    return tostring(identity.source_id or "") .. "\0" .. tostring(identity.stable_id)
end

--- 章会话的关联：每章是一个独立文档，doc_settings 一章一份存不住，按书存进 settings/reviews.lua 的 chapter_links。
---@param identity BookIdentity
---@return ReviewLink|nil
function Linked.getFor(identity)
    if not (identity and identity.stable_id) then return nil end
    local MoonSettings = require("utils.settings")
    local data = MoonSettings.get("features.reviews")
    local links = data.chapter_links or {}
    local key = linkKey(identity)
    local link = links[key]
    if link == nil then return nil end
    if valid(link) then return link end
    -- 这张表所有章会话共用：只丢掉这一项再落盘，别的书不受牵连。
    require("utils.log").warn("book.reviews drop stale chapter link", type(link))
    links[key] = nil
    MoonSettings.save("features.reviews", data)
    return nil
end

---@param identity BookIdentity
---@param link ReviewLink|nil nil = 解除关联
function Linked.setFor(identity, link)
    if not (identity and identity.stable_id) then return end
    local MoonSettings = require("utils.settings")
    local data = MoonSettings.get("features.reviews")
    data.chapter_links = data.chapter_links or {}
    data.chapter_links[linkKey(identity)] = link
    MoonSettings.save("features.reviews", data)
end

--- 本章在全书的位置比例（按 words 累计取章中点；目录没有字数时按章序号）与章名。
---@param chapters BookChapter[]|nil
---@param chapter_idx number|nil
---@return number at 0..1
---@return string|nil title
function Linked.anchorOf(chapters, chapter_idx)
    chapters = chapters or {}
    local total, acc, title, pos = 0, 0, nil, nil
    for i, chapter in ipairs(chapters) do
        total = total + (chapter.words or 0)
        if chapter.idx == chapter_idx then pos, title = i, chapter.title end
    end
    if not pos then return 0, nil end
    if total <= 0 then return (pos - 0.5) / #chapters, title end
    for i = 1, pos - 1 do acc = acc + (chapters[i].words or 0) end
    return (acc + (chapters[pos].words or 0) / 2) / total, title
end

--- 章会话借关联书目的段评：按本章位置与章名到关联书目录里挑章（最多 8 章），
--- 拉这些章的热点并记上归属章 ``spot.chapter_idx``（未定位，由调用方定位到本章 HTML）。
---@param source ParagraphReviewSource 微信读书源
---@param identity BookIdentity 本章身份（带 chapter_idx 与属主源）
---@param link ReviewLink
---@param cb fun(hotspots: ParagraphReviewHotspot[]|nil)
---@return { cancel: fun() }
function Linked.chapterHotspotsAsync(source, identity, link, cb)
    local cancelled, jobs = false, {}
    local function cancel()
        cancelled = true
        for _idx, job in ipairs(jobs) do if job.cancel then job.cancel() end end
    end
    local owner = identity.source or source
    local own = { source_id = identity.source_id, stable_id = identity.stable_id, source = owner }
    local own_job = owner:loadTocAsync(own, function(toc)
        if cancelled then return end
        local at, title = Linked.anchorOf(toc, tonumber(identity.chapter_idx))
        jobs[#jobs + 1] = Linked.tocAsync(source, link.book_id, function(remote)
            if cancelled then return end
            if not remote then cb(nil); return end
            -- 两本书分章对不上时多对几章（章名对上的排在最前）
            local chapters = Linked.candidates(remote, title and { title } or {}, at, 8)
            local collected, pending = {}, #chapters
            if pending == 0 then cb(collected); return end
            for _idx, chapter in ipairs(chapters) do
                jobs[#jobs + 1] = source:paragraphHotspotsAsync({
                    source_id = source.id, stable_id = link.book_id, chapter_idx = chapter.idx, source = source,
                }, function(hotspots)
                    if cancelled or pending <= 0 then return end
                    for _spot_idx, spot in ipairs(hotspots or {}) do
                        -- 段评归属章：翻段评要用这一章的身份，range 才有效
                        spot.chapter_idx = chapter.idx
                        collected[#collected + 1] = spot
                    end
                    pending = pending - 1
                    if pending == 0 then cb(collected) end
                end)
            end
        end)
    end)
    if own_job then jobs[#jobs + 1] = own_job end
    return { cancel = cancel }
end

--- 本地整本书当前读到的来源章节，用于把进度 / 标注上报到关联书。
--- 坐标一律取进度库里关书前刚存下的那一行（和章节会话一样只读库），
--- 不去读 ui：关书后 UI 已经拆了，网络回调里再读必然拿不到。
--- 章映射与段评共用 chapter_map：命中直接用，没命中按章名模糊配一次并写回。
---@param source_id string 本地书的来源 id
---@param stable_id string 本地书 id
---@param source ParagraphReviewSource
---@param link ReviewLink
---@param cb fun(target: { idx: integer, uid: string, title: string|nil, book_fraction: number, chapter_fraction: number }|nil, err: string|nil)
---@param opts { ask: boolean|nil }|nil ask=false 时不弹选择框（关书路径上弹不出来）
---@return { cancel: fun() }|nil
function Linked.reportTargetAsync(source_id, stable_id, source, link, cb, opts)
    local row = require("book.progress_db").get(source_id, stable_id)
    if not row then cb(nil, "no progress"); return nil end
    local title = row.chapter_title
    if not title or title == "" then cb(nil, "no chapter title"); return nil end
    local titles = { title }

    local function deliver(toc)
        -- 进度库记的是本地那一章的原名；chapter_map 里可能有它（entries 里按层补过），
        -- 查不到再按章名相似度兜底。
        local picked = chapterOf(link, toc, titles[1], nil)
        if not picked then return false end
        cb{
            idx = picked.idx,
            uid = tostring(picked.uid or ""),
            title = picked.title,
            book_fraction = row.fraction or 0,
            chapter_fraction = row.chapter_fraction or 0,
        }
        return true
    end

    -- 目录已在本地缓存时同步出结果：关书后异步回调不一定还能回来，别卡在这上面。
    local list = require("source.toc").read(source.id, link.book_id)
    if type(list) == "table" and #list > 0 and deliver(list) then return nil end

    return Linked.tocAsync(source, link.book_id, function(toc)
        if type(toc) ~= "table" or #toc == 0 then cb(nil, "no toc"); return end
        if not deliver(toc) then cb(nil, "no chapter") end
    end)
end

return Linked
