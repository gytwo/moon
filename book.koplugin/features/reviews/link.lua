--[[--
关联书目：按书名、作者搜索，选一本存进本书 sidecar；已关联时可更换或解除。

@module koplugin.book.features.reviews.link
--]]

require("l10n").apply()

local Linked = require("features.reviews.linked")
local UIManager = require("ui/uimanager")
local Toast = require("ui.themes.widgets.toast")
local T = require("ffi/util").template
local _ = require("gettext")

local Link = {}

---@param text string
local function toast(text)
    Toast:new{ text = text, timeout = 2 }:show()
end

--- 改了关联就重画，标记层按新目标重拉。
---@param ui table
local function repaint(ui)
    UIManager:setDirty(ui.dialog, "ui")
end

---@return BookIdentity|nil
local function identityOf()
    local cur = require("reader.session").current()
    return cur and cur.identity
end

--- 章会话（微信读书、京东读书）每章是独立文档，关联按书存；本地书存 doc_settings。
---@param ui table ReaderUI
---@param identity BookIdentity|nil
---@return ReviewLink[]
local function readLinks(ui, identity)
    if identity and identity.chapter_idx then
        local link = Linked.getFor(identity)
        return link and { link } or {}
    end
    return Linked.list(ui)
end

---@param ui table ReaderUI
---@param identity BookIdentity|nil
---@param link ReviewLink|nil
---@return ReviewLink[]
local function withLink(ui, identity, link)
    local out = {}
    for _idx, item in ipairs(readLinks(ui, identity)) do out[#out + 1] = item end
    if link then
        -- 同一个来源只留一条：重新绑定就是换掉原来那条。
        local kept = {}
        for _idx, item in ipairs(out) do
            if item.source_id ~= link.source_id then kept[#kept + 1] = item end
        end
        kept[#kept + 1] = link
        return kept
    end
    return out
end

---@param ui table ReaderUI
---@param identity BookIdentity|nil
---@param links ReviewLink[]
local function writeLinks(ui, identity, links)
    if identity and identity.chapter_idx then
        Linked.setFor(identity, links[1])
    else
        Linked.set(ui, links)
    end
end

--- 作者和译者拼成一行。译本的作者经常一样，译者才是区分字段。
--- 作者串里已经带了这个译者（有的书源把「王语之 译」写进 author）就不再拼一次。
---@param book { author: string|nil, translator: string|nil }
---@return string|nil
function Link.credit(book)
    local author = type(book.author) == "string" and book.author:gsub("[\r\n]+", " ") or ""
    local translator = type(book.translator) == "string" and book.translator:match("^%s*(.-)%s*$") or ""
    if translator ~= "" and not author:find(translator, 1, true) then
        if not translator:find("译$") then translator = translator .. " 译" end
        author = author == "" and translator or (author .. " / " .. translator)
    end
    author = author:match("^%s*(.-)%s*$") or ""
    if author == "" then return nil end
    return author
end

---@param ui table
---@param source ParagraphReviewSource
---@param book ParagraphLendBook
---@param identity BookIdentity|nil
local function choose(ui, source, book, identity)
    -- 同一来源已有条目就替换掉（重新绑定），别的来源保留，实现多源并存。
    -- pull_reviews 默认开：关联的动机就是看这本书的段评，先勾上有内容可看；
    -- 不想看的话，关联菜单里能单独关掉。
    local link = { source_id = source.id, book_id = book.book_id, title = book.title,
        author = book.author, pull_reviews = true }
    writeLinks(ui, identity, withLink(ui, identity, link))
    repaint(ui)
    if source:paragraphReviewsEnabled() then
        toast(T(_("已关联「%1」"), book.title))
    else
        toast(T(_("已关联。在%1设置中打开「显示段评」后显示"), require("features.reviews.lender").label(source.id)))
    end
end

--- 输入书名和作者 → 先搜书架 → 书架没有才问要不要搜书城。作者可空，用来从同名书里收窄。
---@param ui table
---@param source ParagraphReviewSource
---@param identity BookIdentity|nil
local function search(ui, source, identity)
    local props = ui.doc_props or {}
    local Lender = require("features.reviews.lender")

    --- 列书目并绑定。命中书架与命中书城共用这一份。
    local function showBooks(books, title)
        local items = {}
        for i, book in ipairs(books) do
            items[i] = {
                text = book.title,
                subtitle = book.author or Link.credit(book),
                callback = function() choose(ui, source, book, identity) end,
            }
        end
        require("ui.themes.widgets.list"):new{ title = title, items = items }:show()
    end

    --- 拉书架 / 搜书城都可能要好几秒（大灰狼光拉一次书架就 3~7 秒），
    --- 等待期间必须有提示，否则点完像是没反应。
    --- 用主题的进度弹窗：带「取消」，取消时把请求也掐掉。
    ---@param text string 弹窗里的说明文字
    ---@param start fun(finish: fun(follow: function)): table|nil 发起请求，返回值需带 cancel 时能取消
    local function busy(text, start)
        local ProgressDialog = require("ui.themes.widgets.progress_dialog")
        local cancelled, job = false, nil
        local dlg = ProgressDialog:new{
            title = _("关联书目"), text = text, dismissable = true,
            on_cancel = function()
                cancelled = true
                if job and job.cancel then job.cancel() end
            end,
        }
        dlg:show()
        job = start(function(follow)
            dlg:close()
            -- 取消之后请求的回包一律丢掉：弹窗已经让人以为不用等了。
            if cancelled then return end
            follow()
        end)
    end

    --- 书城搜索。
    local function searchStore(title, author)
        if not require("ui/network/manager"):isConnected() then
            toast(_("未联网，无法搜索"))
            return
        end
        local label = Lender.label(source.id)
        busy(T(_("正在搜索%1…"), label), function(finish)
            return Lender.search(source, title, function(books, err)
                finish(function()
                    if not books then
                        toast(err or _("搜索失败"))
                        return
                    end
                    if #books == 0 then
                        toast(_("没有找到这本书"))
                        return
                    end
                    showBooks(books, T(_("选择%1书目"), label))
                end)
            end, author)
        end)
    end

    --- 书架里按书名（含作者时再按作者）筛。
    local function matchShelf(books, title, author)
        local Text = require("utils.text")
        local want_title = Text.trim(title or ""):lower()
        local want_author = Text.trim(author or ""):lower()
        local out = {}
        for _idx, book in ipairs(books) do
            local name = (book.title or ""):lower()
            local by = (book.author or ""):lower()
            if (want_title == "" or name:find(want_title, 1, true))
                    and (want_author == "" or by:find(want_author, 1, true)) then
                out[#out + 1] = book
            end
        end
        return out
    end

    ---@param title string
    ---@param author string
    local function start(title, author)
        local Text = require("utils.text")
        if Text.trim(title or "") == "" and Text.trim(author or "") == "" then
            toast(_("请输入书名或作者"))
            return
        end
        if not require("ui/network/manager"):isConnected() then
            toast(_("未联网，无法搜索"))
            return
        end
        local client = source._client
        if not (client and type(client.shelfSyncAsync) == "function") then
            searchStore(title, author)
            return
        end
        -- 先看书架：自己书架上有的，直接绑那一本，不用去书城翻。
        busy(_("正在读取书架…"), function(finish)
            return client:shelfSyncAsync(function(wire, err)
                finish(function()
                    if not wire then
                        searchStore(title, author)
                        return
                    end
                    local shelf = {}
                    for _idx, entry in ipairs(wire.books or {}) do
                        local info = entry.bookInfo or entry
                        local book_id = entry.bookId or info.bookId
                        if book_id then
                            shelf[#shelf + 1] = {
                                book_id = tostring(book_id),
                                title = info.title or entry.title or "",
                                author = info.author or entry.author,
                            }
                        end
                    end
                    local matched = matchShelf(shelf, title, author)
                    if #matched > 0 then
                        showBooks(matched, _("从书架选择书目"))
                        return
                    end
                    -- 书架没有：问一句再去书城翻，别默认就往书城搜。
                    require("ui.themes.widgets.confirm"):new{
                        text = T(_("书架中没有「%1」，要去书城搜索吗？"), Text.trim(title or "")),
                        ok_text = _("搜索书城"),
                        ok_callback = function() searchStore(title, author) end,
                        cancel_text = _("取消"),
                    }:show()
                end)
            end)
        end)
    end

    require("ui.themes.widgets.input"):new{
        title = T(_("搜索%1书目"), Lender.label(source.id)),
        fields = {
            { text = props.title or "", hint = _("书名") },
            { hint = _("作者") },
        },
        callback = start,
    }:show()
end

--- 当前文档能不能关联书源。
--- 入口不再按文档类型限制：关联本身还承载「上报阅读时间和进度」，PDF 这类
--- 没有段评的文档一样该能关联。真正决定要不要拉段评的是关联项里的「拉取段评」开关
--- （拉取侧自己会挡掉不支持段评的文档，见 Linked.target）。
--- 微信读书的书也放开：自己上传的书在平台上没有段评，要借正版那本。
---@param ui table ReaderUI
---@return boolean
function Link.available(ui)
    local identity = identityOf()
    -- 订阅文章（ephemeral 源）不是书，没有可关联的书目。
    if not identity or identity.ephemeral then return false end
    if not require("features.reviews.lender").registered() then return false end
    return ui ~= nil and ui.document ~= nil
end

--- 已绑定章节：列出这本书的章名 → 来源章名的映射，点一条重新选。
--- 自动匹配和手动选的映射都在这里，用户发现对不上可以随时改。
---@param ui table ReaderUI
---@param link ReviewLink
---@param on_done fun()
function Link.listChapterMap(ui, link, on_done)
    local Lender = require("features.reviews.lender")
    local List = require("ui/themes/widgets/list")
    local map = link.chapter_map or {}
    local source = Lender.get(link.source_id) --[[@as ParagraphReviewSource|nil]]
    if not source then return end
    local linked = require("features.reviews.linked")
    -- 两种键都要能读回本地章名：新记录用原始章名，早期记录用归一化结果。
    local local_by_key, entries = {}, {}
    for _idx, item in ipairs((ui.document and ui.document:getToc()) or {}) do
        local title = tostring(item.title or "")
        if title ~= "" then
            local_by_key[title] = title
            local_by_key[linked.norm(title)] = title
        end
    end
    source:loadTocAsync({ source_id = link.source_id, stable_id = link.book_id }, function(remote_toc)
        remote_toc = remote_toc or {}
        local remote_by_uid = {}
        for _idx, ch in ipairs(remote_toc) do
            local uid = tostring(ch.uid or "")
            if uid ~= "" then remote_by_uid[uid] = tostring(ch.title or "") end
        end
        for key, uid in pairs(map) do
            if type(uid) == "string" and uid ~= "" then
                entries[#entries + 1] = {
                    key = key,
                    local_title = local_by_key[key] or key,
                    remote_title = remote_by_uid[uid] or uid,
                }
            end
        end
        table.sort(entries, function(a, b) return a.local_title < b.local_title end)
        if #entries == 0 then
            toast(_("尚未绑定任何章节"))
            return
        end
        local items = {}
        for i, entry in ipairs(entries) do
            items[i] = {
                text = entry.local_title,
                mandatory = _("→ ") .. entry.remote_title,
                callback = function()
                    -- 直接列出云端目录，选中即改这一章（不需要再定位到当前页）。
                    local targets = {}
                    for _idx2, ch in ipairs(remote_toc) do
                        targets[#targets + 1] = {
                            text = string.format("%d. %s", _idx2, ch.title or ""),
                            callback = function()
                                linked.mapSet(link, entry.local_title, tostring(ch.uid or ""))
                                -- 写回 sidecar：Linked.list 每次重新 readSetting，
                                -- 只改内存的话改完就丢。
                                local links = {}
                                for _idx3, item in ipairs(linked.list(ui)) do
                                    if item.source_id == link.source_id
                                            and item.book_id == link.book_id then
                                        item = link
                                    end
                                    links[#links + 1] = item
                                end
                                linked.set(ui, links)
                                repaint(ui)
                                if on_done then on_done() end
                            end,
                        }
                    end
                    List:new{ title = T(_("选择「%1」对应的章节"), entry.local_title),
                        items = targets, item_per_page = 15 }:show()
                end,
            }
        end
        List:new{ centered = true, title = _("已绑定章节"), items = items, item_per_page = 15 }:show()
    end)
end

--- 快捷面板入口。列出所有可借段评的来源，已关联的标出书目名；点某个来源进它的子菜单。
--- 一本书可以同时关联多个来源（句子式的微信 + 段落式的番茄），各自的标记样式不同、互不遮挡。
---@param ui table ReaderUI
function Link.open(ui)
    local Lender = require("features.reviews.lender")
    local identity = identityOf()
    local links = readLinks(ui, identity)

    --- 用某个来源搜索；没登录先提示。
    local function searchWith(id)
        local source = Lender.get(id)
        if not source then return end
        if not source:configured() then
            toast(T(_("请先登录%1"), Lender.label(id)))
            return
        end
        search(ui, source, identity)
    end

    --- 单个来源的子菜单：已关联给「重新绑定 / 已绑定章节 / 解除」，没关联直接搜。
    local function openSource(id)
        local label = Lender.label(id)
        local mine
        for _idx, link in ipairs(links) do
            if link.source_id == id then mine = link end
        end
        if not mine then
            searchWith(id)
            return
        end
        -- 第一行就是已关联的那本，点它重新绑定。
        local items = {
            { text = T(_("已关联：%1"), mine.title or ""), callback = function() searchWith(id) end },
            { text = _("已绑定章节"), callback = function() Link.listChapterMap(ui, mine, nil) end },
        }
        --- 一本书自己的开关：翻状态、存盘、重开菜单刷新勾选。
        local function linkItem(field, text, on_turn_on)
            return {
                text = text,
                checked = mine[field] == true,
                -- 单选列表的 callback 不带参数，自己翻状态；关窗后重开一次刷新勾选。
                callback = function()
                    local on = not mine[field]
                    mine[field] = on
                    writeLinks(ui, identity, withLink(ui, identity, mine))
                    if on and on_turn_on then on_turn_on() end
                    UIManager:nextTick(function() openSource(id) end)
                end,
            }
        end
        -- 拉取段评（默认关）：只想上报阅读数据的书不必去拉段评。
        -- 只有能按页取文字、找原句的文档（排版引擎）才有这项；PDF / 漫画没有这套接口。
        if Linked.supported(ui.document) then
            items[#items + 1] = linkItem("pull_reviews", _("拉取段评"))
        end
        -- 笔记：自己账号下的划线（含别人看不到的私密），跨设备同步用。
        -- 独立开关，与拉取段评互不依赖；只有微信读书有这条接口。
        if id == "weread" and Linked.supported(ui.document) then
            items[#items + 1] = linkItem("pull_own_notes", _("拉取笔记"))
        end
        -- 能给本地书回报阅读数据的来源：目前只有微信读书（时长 + 进度 + 标注都能上传）。
        -- 番茄只有 putProgressAsync，不带时长也不带百分比，更没有标注上传，不给开关。
        if id == "weread" then
            --- 「上报时间的两种档位」互斥：只报时间不下载章节原文，报进度必然要下一次。
            --- 标注是独立的一项，它同样需要原文（缓存在同一处）。
            --- hint 走 mandatory：右侧灰字，和选项同行，超宽自动省略。
            local function reportItem(field, text, exclusive_with, hint)
                return {
                    text = text,
                    mandatory = hint,
                    checked = mine[field] == true,
                    callback = function()
                        local on = not mine[field]
                        mine[field] = on
                        if on then
                            -- 打开这一档就关掉互斥的那一档，避免两份请求各推一套坐标。
                            for _i, other in ipairs(exclusive_with or {}) do mine[other] = nil end
                            -- 第一次开启：把这本书之前攒的作废，只报之后新产生的。
                            -- 否则本地旧帐会一次性灌到云端书上。
                            if identity and identity.stable_id then
                                if field == "report_notes" then
                                    -- 标注：把当前快照记成「已推过」，历史的不再上传。
                                    local NoteDB = require("book.note_db")
                                    local Normalize = require("book.note.normalize")
                                    local row = NoteDB.get(identity.source_id, identity.stable_id, 0)
                                    local items = (row and Normalize.decode(row.payload)) or {}
                                    local ok, encoded = pcall(require("json").encode, items)
                                    NoteDB.setPushedPayload(identity.source_id, identity.stable_id,
                                        (ok and type(encoded) == "string") and encoded or "[]")
                                else
                                    require("book.stats").discardPending(identity.source_id, identity.stable_id)
                                end
                            end
                        end
                        writeLinks(ui, identity, withLink(ui, identity, mine))
                        UIManager:nextTick(function() openSource(id) end)
                    end,
                }
            end
            -- 只报时间：时长 + 来源已有的坐标，不下章节原文。
            items[#items + 1] = reportItem("report_hours", _("上报阅读时间"), { "report_progress" })
            -- 报时间与进度：时长 + 本地真实位置，要下章节原文才能换算坐标。
            items[#items + 1] = reportItem("report_progress", _("上报阅读时间和进度"),
                { "report_hours" }, _("需云端原文以定位"))
            -- 标注要把本地划线换算成来源章节里的字符区间，同样需要原文。
            if Linked.supported(ui.document) then
                items[#items + 1] = reportItem("report_notes", _("上报阅读标注"), nil,
                    _("需云端原文以定位"))
            end
        end
        -- 聚合源只回报阅读进度。大灰狼的进度只能挂在书架条目上（last_chapter_item_id），
        -- 没有独立的云进度接口，所以它依赖「大灰狼账号配好 + 同步大灰狼书架开着」——
        -- 这正是源自己声明在 capabilities().shelf_push 里的条件，与书架推脏同一个开关。
        -- 不满足时整项不出现：那个状态下进度根本写不上去，列出来只会点一次错一次。
        if id == "juhe" then
            local owner = Lender.get(id)
            local caps = owner and type(owner.capabilities) == "function" and owner:capabilities() or nil
            if caps and caps.shelf_push == true then
                items[#items + 1] = linkItem("report_progress", _("上报阅读进度"))
            end
        end
        items[#items + 1] = { text = _("解除关联"), callback = function()
            local kept = {}
            for _idx, link in ipairs(readLinks(ui, identity)) do
                if link.source_id ~= id then kept[#kept + 1] = link end
            end
            writeLinks(ui, identity, kept)
            repaint(ui)
            toast(T(_("已解除%1关联"), label))
        end }
        require("ui.themes.widgets.list"):new{
            centered = true,
            title = T(_("关联%1"), label),
            items = items,
        }:show()
    end

    --- 主菜单里这一行的副标题：这个源实际能干什么。
    --- 已关联时显示关联的那本书；没关联时列出它支持的功能，别只写「段评来源」。
    ---@param id string
    ---@return string
    local function sourceSubtitle(id)
        -- 目前只有微信读书能回报阅读数据（时长 / 进度 / 标注都能上传）。
        if id == "weread" then
            return _("段评来源、上报阅读时间、进度、标注")
        end
        return _("段评来源")
    end

    local items = {}
    local list = Lender.list()
    for _idx, item in ipairs(list) do
        local mine
        for _jdx, link in ipairs(links) do
            if link.source_id == item.id then mine = link end
        end
        items[#items + 1] = {
            text = mine and T(_("%1（已关联）"), item.label) or item.label,
            mandatory = mine and (mine.title or "") or sourceSubtitle(item.id),
            callback = function() openSource(item.id) end,
        }
    end
    if #items == 0 then
        toast(_("没有可用的书源"))
        return
    end
    if #links > 0 then
        items[#items + 1] = {
            text = _("解除全部关联"),
            callback = function()
                writeLinks(ui, identity, {})
                repaint(ui)
                toast(_("已解除全部关联"))
            end,
        }
    end
    require("ui.themes.widgets.list"):new{ centered = true, title = _("关联书源"), items = items }:show()
end

return Link
