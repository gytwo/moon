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
---@param book WechatSearchBook
---@param identity BookIdentity|nil
local function choose(ui, source, book, identity)
    -- 同一来源已有条目就替换掉（重新绑定），别的来源保留，实现多源并存。
    local link = { source_id = source.id, book_id = book.book_id, title = book.title, author = book.author }
    writeLinks(ui, identity, withLink(ui, identity, link))
    repaint(ui)
    if source:paragraphReviewsEnabled() then
        toast(T(_("已关联「%1」"), book.title))
    else
        toast(T(_("已关联。在%1设置中打开「显示段评」后显示"), require("features.reviews.lender").label(source.id)))
    end
end

--- 输入书名和作者 → 搜索 → 选书。作者可空，用来从同名书里收窄。
---@param ui table
---@param source ParagraphReviewSource
---@param identity BookIdentity|nil
local function search(ui, source, identity)
    local props = ui.doc_props or {}
    require("ui.themes.widgets.input"):new{
        title = T(_("搜索%1书目"), require("features.reviews.lender").label(source.id)),
        fields = {
            { text = props.title or "", hint = _("书名") },
            { hint = _("作者") },
        },
        callback = function(title, author)
            local Text = require("utils.text")
            if Text.trim(title or "") == "" and Text.trim(author or "") == "" then
                toast(_("请输入书名或作者"))
                return
            end
            if not require("ui/network/manager"):isConnected() then
                toast(_("未联网，无法搜索"))
                return
            end
            require("features.reviews.lender").search(source, title, function(books, err)
                if not books then
                    toast(err or _("搜索失败"))
                    return
                end
                if #books == 0 then
                    toast(_("没有找到这本书"))
                    return
                end
                local items = {}
                for i, book in ipairs(books) do
                    items[i] = {
                        text = book.title,
                        subtitle = Link.credit(book),
                        callback = function() choose(ui, source, book, identity) end,
                    }
                end
                require("ui.themes.widgets.list"):new{ title = T(_("选择%1书目"), require("features.reviews.lender").label(source.id)), items = items }:show()
            end, author)
        end,
    }:show()
end

--- 当前文档能关联：排版引擎文档（EPUB、AZW3、TXT、FB2…，不含 PDF / 漫画）。
--- 微信读书的书也放开：自己上传的书在平台上没有段评，要借正版那本；本章自己有段评时不借。
---@param ui table ReaderUI
---@return boolean
function Link.available(ui)
    local identity = identityOf()
    -- 订阅文章（ephemeral 源）不是书，没有可关联的书目。
    if not identity or identity.ephemeral then return false end
    if not require("features.reviews.lender").registered() then return false end
    return Linked.supported(ui.document)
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
    local local_by_key, entries = {}, {}
    for _idx, item in ipairs((ui.document and ui.document:getToc()) or {}) do
        local title = tostring(item.title or "")
        if title ~= "" then local_by_key[require("features.reviews.linked").norm(title)] = title end
    end
    local linked = require("features.reviews.linked")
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
                                map[entry.key] = tostring(ch.uid or "")
                                link.chapter_map = map
                                require("utils.settings").save("features.reviews",
                                    require("utils.settings").get("features.reviews"))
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
        local items = {
            { text = _("重新绑定"), callback = function() searchWith(id) end },
            { text = _("已绑定章节"), callback = function() Link.listChapterMap(ui, mine, nil) end },
        }
        -- 来源能按书目回报阅读数据（有对应上行接口）时，给上报开关。
        local owner = id and require("source.registry").resolve(id)
        if owner and (type(owner.syncProgressAsync) == "function"
                or type(owner.syncNotesAsync) == "function") then
            local function reportItem(field, text)
                return {
                    text = text,
                    checked = mine[field] == true,
                    -- 单选列表的 callback 不带参数，自己翻状态；关窗后重开一次刷新勾选。
                    callback = function()
                        local on = not mine[field]
                        mine[field] = on
                        writeLinks(ui, identity, withLink(ui, identity, mine))
                        -- 第一次开启：把这本书之前攒的时长全部作废，只报之后新读的。
                        -- 否则会把本地旧帐一次性灌到云端书上。
                        if on and field == "report_progress" and identity and identity.stable_id then
                            require("book.stats").discardPending(identity.source_id, identity.stable_id)
                        end
                        UIManager:nextTick(function() openSource(id) end)
                    end,
                }
            end
            if type(owner.syncProgressAsync) == "function" then
                -- 时长和进度在来源那边是同一条请求（服务端要同请求才改坐标），一个开关就够。
                items[#items + 1] = reportItem("report_progress", _("上报阅读时间和进度"))
            end
            if type(owner.syncNotesAsync) == "function" then
                items[#items + 1] = reportItem("report_notes", _("上报阅读标注"))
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
            title = T(_("已关联：%1（%2）"), mine.title or "", label),
            items = items,
        }:show()
    end

    local items = {}
    for _idx, item in ipairs(Lender.list()) do
        local mine
        for _jdx, link in ipairs(links) do
            if link.source_id == item.id then mine = link end
        end
        items[#items + 1] = {
            text = mine and T(_("%1（已关联）"), item.label) or item.label,
            mandatory = mine and (mine.title or "") or _("段评来源"),
            callback = function() openSource(item.id) end,
        }
    end
    if #items == 0 then
        toast(_("没有可用的段评来源"))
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
    require("ui.themes.widgets.list"):new{ centered = true, title = _("关联段评"), items = items }:show()
end

return Link
