--[[-- 书籍详情元信息编辑。 @module desktop.detail.editor --]]

local Book = require("ui.widgets.book")
local Input = require("ui.themes.widgets.input")
local Toast = require("ui.themes.widgets.toast")
local Text = require("utils.text")
local Common = require("desktop.detail.common")
local bookSupportsEdit = Common.bookSupportsEdit
local _ = require("gettext")

--- 编辑框初值：本地源读 book_terms 的合并值（一本书可以属于多个分类 / 系列），
--- 其它源读单值列。
---@param book table
---@param kind "author"|"series"|"category"
---@param fallback string|nil
---@return string
local function termText(book, kind, fallback)
    if book.source_id ~= "local" then return fallback or "" end
    local TermsDB = require("book.terms_db")
    return TermsDB.getTermsText(book.source_id, book.stable_id, kind, "、") or fallback or ""
end

return function(Detail)
--- 编辑元信息对话框（书名/作者/分类/系列）。
function Detail:openEditor()
    local book = self.book
    if not bookSupportsEdit(book, self.source) then
        Toast:new{ text = _("当前数据源不支持编辑"), timeout = 2 }:show()
        return
    end
    Input:new{
        title = _("编辑元信息"),
        fields = {
            { label = _("书名"), text = book.title or "" },
            { label = _("作者"), text = termText(book, "author", Book.author(book)) },
            { label = _("分类"), text = termText(book, "category", book.category) },
            { label = _("系列"), text = termText(book, "series", book.series) },
        },
        ok_text = _("保存"),
        callback = function(...) self:saveMeta({ ... }) end,
    }:show()
end

--- 保存编辑结果到 books 表（进度/简介/md5 保留），完成后 reload 重绘。
--- 编辑只写 user 层，**不碰文件**：目录结构是 folder 层（扫盘单向派生），
--- 内嵌元数据是 embedded 层（刷新时重读），三层各自独立，互不覆盖。
---@param fields table 对话框字段值：书名/作者/分类/系列
function Detail:saveMeta(fields)
    local book = self.book
    if not bookSupportsEdit(book, self.source) then
        return
    end
    --- 空串归一为 nil：空标题才能回退 stable_id 显示
    ---@param s string 输入框文本
    ---@return string|nil
    local function nonempty(s)
        s = Text.trim(s)
        return s ~= "" and s or nil
    end
    local title = nonempty(fields[1])
    local authors = nonempty(fields[2])
    local category = nonempty(fields[3])
    local series = nonempty(fields[4])
    local owner = Common.bookOwnerSource(book, self.source)
    local sid = book.stable_id
    local BookDB = require("book.books_db")
    local existing = BookDB.get(book.source_id, sid)
    local saved = BookDB.upsertLocal({
        source_id = book.source_id,
        stable_id = sid,
        title = title,
        authors = authors,
        category = category,
        series = series,
        intro = existing and existing.intro or nil,
        md5 = existing and existing.md5 or nil,
    })
    if saved then
        -- 用户手改的作者 / 系列 / 分类写进 book_terms 的 user 层：内嵌元数据刷新（embedded）
        -- 和目录结构派生（folder）都只动自己那层，改动不会被下次同步冲掉。
        if book.source_id == "local" then
            local TermsDB = require("book.terms_db")
            TermsDB.setTermsFromString(book.source_id, sid, "author", authors, "user")
            TermsDB.setTermsFromString(book.source_id, sid, "series", series, "user")
            TermsDB.setTermsFromString(book.source_id, sid, "category", category, "user")
        end
        owner:onEvent("book_meta_changed", {
            identity = { source_id = book.source_id, stable_id = sid },
            cover = false,
        })
    end
    if self.closed then return end
    book.stable_id = sid
    if not saved then
        Toast:new{ text = _("保存元信息失败"), timeout = 2 }:show()
        return
    end
    self:reload()
    Toast:new{ text = _("元数据已更新"), timeout = 1.5 }:show()
end
end

