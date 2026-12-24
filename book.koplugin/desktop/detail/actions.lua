--[[-- 书籍详情子模块。 @module desktop.detail --]]

local Book = require("ui.widgets.book")
local Confirm = require("ui.themes.widgets.confirm")
local Sheet = require("ui.themes.widgets.sheet")
local Toast = require("ui.themes.widgets.toast")
local Store = require("book.store")
local _ = require("gettext")
local T = require("ffi/util").template


local Common = require("desktop.detail.common")
local Cache = require("desktop.detail.cache")
local storeBackend = Common.storeBackend
local bookOwnerSource = Common.bookOwnerSource
local bookSupportsScrape = Common.bookSupportsScrape
local bookSupportsEdit = Common.bookSupportsEdit
local cacheKey = Cache.key

return function(Detail)
--- 书城详情：已在架可开读的书（书源在架行，或本页刚装进本地书库的书）。
---@return table|nil
function Detail:storeReadableBook()
    if self._installed then return self._installed end
    local book = self.book
    if storeBackend(book) or not (book.source_id and book.stable_id) then return nil end
    local row = require("book.books_db").get(book.source_id, book.stable_id)
    -- 软删除（hidden=1）的书不在书架上：书城仍给「加入书库」，点按经 upsertLocal 清 hidden 重新可见。
    if not row or tonumber(row.deleted) ~= 0 or tonumber(row.hidden) == 1 then return nil end
    if book.percent == nil then
        local prog = require("book.progress_db").get(book.source_id, book.stable_id)
        if prog then book.percent = math.floor((tonumber(prog.fraction) or 0) * 100 + 0.5) end
    end
    return book
end

--- 书城详情主按钮：未入库「加入书库」；已在架 / 刚加入成功则「开始阅读」。
--- 书城详情主按钮：未入库「加入书库」；已在架则「开始阅读」。仅在可导出时附带「导出 EPUB」。
---@return table primary, table[] tools
function Detail:storePrimary()
    local readable = self:storeReadableBook()
    local tools = {}
    -- 属主源：只有章节源才有分章目录（zlib / OPDS 这类整本条目不该给「目录」）。
    local owner = bookOwnerSource(readable or self.book, self.source)
    local chapter_source = owner ~= nil and owner.type == "chapter"
        and type(owner.loadTocAsync) == "function"
    -- 只在当前书籍的属主源支持按章缓存时才加上导出按钮。
    -- 书城条目（zlib / opds）的 source_id 指向 store 门面而不是 BookSource，
    -- resolve 不出来会退到当前活跃源，于是「番茄活跃时看 zlib 书」也会冒出导出按钮，
    -- 点下去还会拿番茄的目录去查。这类书直接没有属主源，不出按钮。
    if not storeBackend(self.book) and Cache.supported(readable or self.book, self.source) then
        tools[#tools + 1] = { id = "export_epub", icon = "book", text = _("导出 EPUB") }
    end
    -- 「目录」要有真实身份（source_id + stable_id）才拉得到：书城条目入库后才有，
    -- 再加上必须是章节源（整本条目没有分章目录）。
    if readable and chapter_source then
        tools[#tools + 1] = { id = "toc", icon = "menu_book", text = _("目录") }
    end
    if readable then
        local pct = Book.pct(readable)
        return {
            id = "open",
            icon = "play_arrow",
            text = pct > 0 and pct < 100 and _("继续阅读") or _("开始阅读"),
            callback = function() self:openBook() end,
        }, tools
    end
    return {
        id = "install",
        icon = "add",
        text = _("加入书库"),
        callback = function() self:installStoreBook() end,
    }, tools
end

--- 续读目标按详情页缓存：updateView 与 openBook 复用，一次打开只算一次。
--- `false` 表示算过、没有目标（继续走原开书流程），避免每帧重试。
---@return BookReadingTarget|nil
function Detail:readingTarget()
    if self._reading_target == nil then
        local owner = bookOwnerSource(self.book, self.source)
        local target = owner and owner.readingTarget and owner:readingTarget(self.book)
        self._reading_target = target or false
    end
    return self._reading_target or nil
end

--- 主按钮：源提供了阅读目标就直接开，否则保持原开书流程。
function Detail:openBook()
    local plugin = self.plugin
    local b = self:storeReadableBook() or self.book
    local target
    if b == self.book then
        target = self:readingTarget()
    else
        local owner = bookOwnerSource(b, self.source)
        target = owner and owner.readingTarget and owner:readingTarget(b)
    end
    self:close()
    if not plugin then return end
    require("desktop.open").book(plugin, target and target.book or b)
end

--- 「选择卷」：不直接开目标卷，走原来的选卷列表。
function Detail:chooseVolume()
    local plugin = self.plugin
    local b = self.book
    self:close()
    if plugin then require("desktop.open").book(plugin, b) end
end

--- 「目录」：列出这本书的目录，点哪章直接开哪章。
---
--- 用途：某些章节源的上游偶发取不到正文（封面 / 版权页这类条目常见），
--- 从第一章开不进去时，用户能在这里换一章；平时也能当跳章入口用。
---@param want_idx integer|nil 打开目录后定位到哪一章（刚失败的那章）；nil 用当前进度
function Detail:showToc(want_idx)
    local book = self.book
    if not book or storeBackend(book) then
        Toast:new{ text = _("书城条目请先加入书库"), timeout = 2 }:show()
        return
    end
    local source = bookOwnerSource(book, self.source)
    if not source then
        Toast:new{ text = _("数据源不可用"), timeout = 2 }:show()
        return
    end
    local plugin = self.plugin
    local identity = { source_id = book.source_id, stable_id = book.stable_id, book = book, source = source }

    local function show(toc)
        if not toc or #toc == 0 then
            Toast:new{ text = _("目录为空"), timeout = 2 }:show()
            return
        end
        local cur = tonumber(want_idx)
        if not cur then
            local pos = require("book.progress_db").get(book.source_id, book.stable_id)
            cur = pos and tonumber(pos.chapter_idx) or 1
        end
        require("reader.chapter_toc").show(toc, cur, function(idx)
            if not idx then return end
            self:close()
            -- 直接开这一章：opts.chapter_idx 会一路传到源的 openBookAsync。
            if plugin then require("desktop.open").book(plugin, book, nil, { chapter_idx = idx }) end
        end)
    end

    -- loadTocAsync 自己就是「先读缓存，没有再拉，拉完立刻缓存」：
    -- 这里不用再判一次有没有缓存，免得两套缓存判断各说各话。
    if type(source.loadTocAsync) ~= "function" then
        Toast:new{ text = _("目录为空"), timeout = 2 }:show()
        return
    end
    local ProgressDialog = require("ui/themes/widgets/progress_dialog")
    local dlg = ProgressDialog:new{
        title = _("目录"),
        text = _("正在获取目录..."),
        dismissable = false,
    }
    dlg:show()
    source:loadTocAsync(identity, function(t, err)
        dlg:close()
        if not t or #t == 0 then
            Toast:new{ text = err or _("目录为空"), timeout = 3 }:show()
            return
        end
        show(t)
    end)
end

--- 选择缓存范围：全本 / 当前进度到结尾 / 当前进度往后 N 章（当前章取本地进度，无进度即第 1 章）。
--- 源支持段评时多一个开关：同时缓存段评（每句只缓存前 10 条评论，请求频繁有封号风险）。
function Detail:chooseCacheRange(with_reviews)
    if self.closed then return end
    Cache.chooseRange(self.book, self.source, with_reviews)
end

--- 缓存章节正文（可带段评）：入队并前台显示进度（同一本书已在缓存时拒绝并提示）。
---@param range ChapterCacheRange|nil 缺省全本
---@param with_reviews boolean|nil 正文缓存完后接着缓存段评
function Detail:cacheAllChapters(range, with_reviews)
    if self.closed then return end
    Cache.cacheAll(self.book, self.source, range, with_reviews)
end

--- 整本书源的未下载书（WebDAV、moon）：入队只落盘不开书，openBookAsync 负责下载并登记路径。
function Detail:downloadBook()
    if self.closed then return end
    if not require("ui/network/manager"):isConnected() then
        Toast:new{ text = _("网络不可用，请先连接 Wi-Fi"), timeout = 3 }:show()
        return
    end
    local book = self.book
    local source = bookOwnerSource(book, self.source)
    if not source then return end
    local identity = { source_id = book.source_id, stable_id = book.stable_id, source = source, book = book }
    require("workers.ui.task_dialog").start{
        key = cacheKey(book),
        kind = "cache",
        title = book.title or book.stable_id,
        on_done = function(result)
            Toast:new{ text = result.ok and _("下载完成") or (result.err or _("下载失败")), timeout = 3 }:show()
            if not result.ok then return end
            if self.desktop then self.desktop:onEvent("shelf_changed") end
            if not self.closed then self:reload() end
        end,
        run = function(report, done)
            -- 进度交给任务窗。源自己再弹「正在下载」会盖住「后台运行」。
            return source:openBookAsync(identity, { report = report }, function(path, err)
                done({ ok = path ~= nil, err = err })
            end)
        end,
    }
end

--- 书城书（Z-Library / OPDS）：进后台下载任务，下载后导入本地书库；详情页关了也继续。
function Detail:installStoreBook()
    local book = self.book
    local store = storeBackend(book)
    if not store then
        self:addToShelf()
        return
    end
    if store.hasCredentials and not store.hasCredentials() then
        require("store." .. book.source_id .. ".setting").open(self.plugin)
        return
    end
    local local_src = require("source.registry").resolve("local")
    if local_src and not local_src:configured() then
        require("source.local.setting").open(function() self:installStoreBook() end)
        return
    end
    if not local_src or type(local_src.importBookAsync) ~= "function" then
        Toast:new{ text = _("当前数据源不支持导入书籍") }:show()
        return
    end
    local desk = self.desktop
    local total = tonumber(book.filesize)
    require("workers.ui.task_dialog").start{
        key = "install\0" .. tostring(book.source_id) .. "\0" .. tostring(book.stable_id),
        kind = "download",
        title = book.title,
        restartable = true,
        run = function(report, done)
            return store.installAsync(local_src, book, function(bytes)
                report(nil, bytes, total)
            end, function(ok, err, filename, path)
                done({ ok = ok, err = err, filename = filename, path = path })
            end)
        end,
        on_done = function(result)
            if not result.ok then
                Toast:new{ text = result.err or _("下载失败") }:show()
                return
            end
            Toast:new{
                text = _("已加入书库：") .. tostring(result.filename or book.title),
                timeout = 3,
            }:show()
            if desk and not desk.closed then
                desk:onEvent("shelf_changed")
                if desk.tab == "library" then desk:updateView() end
            end
            -- 本页还开着：记住刚导入的本地书，主按钮立刻改成「开始阅读」。
            if not self.closed and result.path then
                self._installed = {
                    source_id = "local",
                    stable_id = result.path,
                    path = result.path,
                    title = book.title,
                }
                self:refresh()
            end
        end,
    }
end

--- 书源搜索结果：本地先入库（脏行），在线且源已配置时顺手推上云端书架；离线不弹联网，等下次 pushDirty。
function Detail:addToShelf()
    local book = self.book
    Store.rememberMany({ book })
    if not require("book.books_db").upsertLocal(book) then
        Toast:new{ text = _("加入书库失败") }:show()
        return
    end
    Toast:new{ text = T(_("已加入书库：%1"), Book.title(book)), timeout = 3 }:show()
    local source = bookOwnerSource(book, nil)
    if source and source:configured() and require("ui/network/manager"):isConnected() then
        source:pushDirty()
    end
    local desk = self.desktop
    if desk and not desk.closed then desk:onEvent("shelf_changed") end
    if not self.closed then self:refresh() end
end

--- 手动切换已读 / 未读（语义与图书馆长按菜单相同）。
function Detail:toggleRead()
    local book = self.book
    local is_read = tonumber(book.read_state) == 1
    if not require("book.books_db").setRead(book.source_id, book.stable_id, not is_read) then
        Toast:new{ text = _("更新阅读状态失败"), timeout = 2 }:show()
        return
    end
    -- 标已读会写一条 100% 待上传进度：在线就当场推，不等下一次推脏行。
    local source = bookOwnerSource(book, self.source)
    if source and require("ui/network/manager"):isConnected() then
        source:syncProgressAsync({
            identity = { source_id = book.source_id, stable_id = book.stable_id, book = book, source = source },
            dirty_only = true,
        }, function() end)
    end
    self:reload()
end

--- 置顶 / 取消置顶：本地先落地（本地优先）；书源实现了 shelfTopAsync 且在线时当场同步平台，平台失败回滚。
function Detail:toggleTop()
    local book = self.book
    local is_top = tonumber(book.top) == 1
    if not require("book.books_db").setTop(book.source_id, book.stable_id, not is_top) then
        Toast:new{ text = _("更新置顶失败"), timeout = 2 }:show()
        return
    end
    self:reload()
    local source = bookOwnerSource(book, self.source)
    -- 源没实现 shelfTopAsync 就只做本地置顶，不能因此报错或回滚。
    if source and type(source.shelfTopAsync) == "function"
        and source:configured() and require("ui/network/manager"):isConnected() then
        source:shelfTopAsync(book, not is_top, function(ok, err)
            if ok then return end
            require("book.books_db").setTop(book.source_id, book.stable_id, is_top)
            Toast:new{ text = err or _("置顶失败"), timeout = 2 }:show()
            self:reload()
        end)
    end
end

--- 删除本书：先选软删除（清正文、进度划线可恢复）还是彻底删除。
function Detail:deleteBook()
    Sheet:new{
        title = _("删除"),
        items = {
            { text = _("软删除（清本地正文，进度划线可恢复）"), callback = function() self:softDelete() end },
            { text = _("彻底删除（进度、划线与书架一并清除）"), callback = function() self:hardDelete() end },
        },
    }:show()
end

--- 彻底删除：确认后走属主源 deleteBookAsync，成功则关详情并刷新桌面。
function Detail:hardDelete()
    local book = self.book
    Confirm:new{
        text = T(_("彻底删除《%1》？\n\n会清理：本地文件与缓存、书架条目、阅读进度、划线与笔记、统计\n有云端时下次同步也会从远端删除，无法从「软删除」筛选恢复。"), Book.title(book)),
        ok_text = _("删除"),
        ok_callback = function()
            local source = bookOwnerSource(book, self.source)
            if not source then
                Toast:new{ text = _("当前数据源不支持删除本书") }:show()
                return
            end
            source:deleteBookAsync({
                source_id = book.source_id,
                stable_id = book.stable_id,
                book = book,
                source = source,
            }, function(ok, err)
                if not ok then
                    Toast:new{ text = err or _("删除本书失败") }:show()
                    return
                end
                -- 书已删：书架缓存无论详情页是否还开着都要失效。
                if self.desktop then self.desktop:onEvent("shelf_changed") end
                if self.closed then return end
                self._dirty = true
                self:close()
            end)
        end,
    }:show()
end

--- 清理本书本地文件：keep_cover 为真保留封面；书籍元数据与进度保留。
--- 本书在后台缓存队列里时拒绝，避免边写边删。
---@param self table
---@param keep_cover boolean
---@param text string 确认文案
---@param ok_text string
---@param done_text string
local function purgeLocal(self, keep_cover, text, ok_text, done_text)
    local book = self.book
    Confirm:new{
        text = T(text, Book.title(book)),
        ok_text = ok_text,
        ok_callback = function()
            if require("workers.tasks").get(cacheKey(book)) then
                Toast:new{ text = _("本书正在后台缓存，请稍后再试"), timeout = 3 }:show()
                return
            end
            local ok, leftover = Store.clearCache(book.source_id, book.stable_id, keep_cover)
            local result = done_text
            if not ok then
                result = _("清理缓存失败")
            elseif leftover then
                result = _("部分缓存文件未能删除")
            end
            Toast:new{ text = result, timeout = 3 }:show()
            self:reload()
        end,
    }:show()
end

--- 清理本书本地缓存：正文、章节、图片、封面需重新下载；书籍元数据与进度保留。
function Detail:clearCache()
    purgeLocal(self, false, _("清理《%1》的本地缓存？\n正文、章节与图片需重新下载。"), _("清理"), _("缓存已清理"))
end

--- 软删除：清掉本地正文（封面留着），书留在库里（元数据、进度、标注都在），默认不在书架显示，
--- 在书架筛选「软删除」里能找到并恢复。纯本地操作，不动远端。
function Detail:softDelete()
    local book = self.book
    Confirm:new{
        text = T(_("软删除《%1》？\n\n会清理：本地正文与章节缓存\n会保留：书目、封面、阅读进度、划线与笔记\n书从书架隐藏，筛选「软删除」可恢复；不影响云端。"), Book.title(book)),
        ok_text = _("软删除"),
        ok_callback = function()
            if require("workers.tasks").get(cacheKey(book)) then
                Toast:new{ text = _("本书正在后台缓存，请稍后再试"), timeout = 3 }:show()
                return
            end
            if not Store.softDelete(book.source_id, book.stable_id) then
                Toast:new{ text = _("软删除失败"), timeout = 3 }:show()
                return
            end
            Toast:new{ text = _("已软删除"), timeout = 2 }:show()
            if self.desktop then self.desktop:onEvent("shelf_changed") end
            if self.closed then return end
            self._dirty = true
            self:close()
        end,
    }:show()
end

--- 恢复：软删除的书直接取消隐藏；书源墓碑（deleted=1）恢复在架，重新上架由源的同步推送收口。
function Detail:restore()
    local BookDB = require("book.books_db")
    local ok
    if tonumber(self.book.deleted) == 1 then
        ok = BookDB.setLibraryMembership(self.book.source_id, self.book.stable_id, true)
    else
        ok = BookDB.setHidden(self.book.source_id, self.book.stable_id, false)
    end
    if not ok then
        Toast:new{ text = _("恢复失败"), timeout = 2 }:show()
        return
    end
    Toast:new{ text = _("已恢复到书架"), timeout = 2 }:show()
    self:reload()
end

--- 库内书底栏动作：工具行 + 最后一行阅读主按钮。
--- 编辑/刮削/下载/清理缓存按属主源能力出现；已读切换与删除只要身份完整就给。
---@param book table 当前书籍
---@param owner table|nil 属主源
---@param target BookReadingTarget|nil|false 已算好的续读目标（详情页复用）；nil 时现算
---@return table tools, table|nil primary
function Detail.actionPlan(book, owner, target)
    local tools = {}
    if bookSupportsEdit(book, owner) then
        tools[#tools + 1] = { id = "edit", icon = "edit", text = _("编辑") }
    end
    if bookSupportsScrape(book, owner) then
        tools[#tools + 1] = { id = "scrape", icon = "search", text = _("刮削") }
    end
    local can_read = owner ~= nil and (owner.type == "book" or owner.type == "chapter")
    -- 「目录」：章节源才有分章目录。从菜单直接跳章，也是某一章取不到正文时的退路
    -- （封面 / 版权页这类上游条目偶发取不到）。
    if owner and owner.type == "chapter" and type(owner.loadTocAsync) == "function" then
        tools[#tools + 1] = { id = "toc", icon = "menu_book", text = _("目录") }
    end
    -- 章节源能缓存就一直给下载（「已下载」只看当前章起连续，缓存一段后后面仍可能要缓存），
    -- 已离线到 cache 再给清理；整本书源下载与清理互斥；本地原书（path 即文件本身）两者都没有
    local cached = can_read and Store.isCached(book)
    if can_read and owner.type == "chapter" and type(owner.cacheAllChaptersAsync) == "function" then
        tools[#tools + 1] = { id = "download", icon = "download", text = _("下载") }
        -- 按章书源都可以导出：导出前会先把缺的章补进缓存，再打包成标准 EPUB。
        tools[#tools + 1] = { id = "export_epub", icon = "book", text = _("导出 EPUB") }
    elseif can_read and not cached and owner.type == "book" and book.source_id and book.stable_id
        and not require("book.books_db").isDownloaded(book.source_id, book.stable_id, false) then
        tools[#tools + 1] = { id = "download_book", icon = "download", text = _("下载") }
    end
    if cached then
        tools[#tools + 1] = { id = "clear_cache", icon = "cleaning_services", text = _("清理缓存") }
    end
    if owner and type(owner.bookReviewsAsync) == "function" then
        tools[#tools + 1] = { id = "reviews", icon = "forum", text = _("书评") }
    end
    -- 纯本地书：单本重读文件内嵌元数据（作者 / 丛书 / 分类关键词 / 简介）。
    -- WebDAV 书内容在远端，不该在这里开本地文件；用书级 isRemote 判断，
    -- 配置了 WebDAV 源之后仍按本地绝对路径登记的书照旧给按钮。
    if owner and owner.type == "book" and book.source_id == "local" and book.stable_id
        and type(owner.refreshBookMetaAsync) == "function"
        and not require("source.local.client").isRemote(book.stable_id) then
        tools[#tools + 1] = { id = "refresh_meta", icon = "refresh", text = _("刷新") }
    end
    -- 装了 QuickUI 且开了「元数据编辑器」时，给一个入口直接调它的编辑器。
    -- 和「刷新」同一条路子：只对本地书有真实文件路径可用，WebDAV 的远端书不给。
    if owner and owner.type == "book" and book.source_id == "local" and book.stable_id
        and not require("source.local.client").isRemote(book.stable_id)
        and Detail.quickuiMetaAvailable and Detail.quickuiMetaAvailable() then
        tools[#tools + 1] = { id = "quickui_meta", icon = "edit_note", text = _("Qui_编辑") }
    end
    -- 装了 CloudLibrary 时给三个同步入口，条件同上（要真实本地文件）。
    if owner and owner.type == "book" and book.source_id == "local" and book.stable_id
        and not require("source.local.client").isRemote(book.stable_id)
        and Detail.cloudLibraryAvailable and Detail.cloudLibraryAvailable() then
        tools[#tools + 1] = { id = "cl_upload_meta", icon = "cloud_upload", text = _("CL_上传元数据") }
        tools[#tools + 1] = { id = "cl_download_meta", icon = "cloud_download", text = _("CL_下载元数据") }
        tools[#tools + 1] = { id = "cl_upload_book", icon = "cloud_upload", text = _("CL_上传书籍") }
    end
    -- 置顶是本地态（books.top，图书馆排序永远置顶优先），身份完整就给，不依赖书源是否能同步平台。
    if book.source_id and book.stable_id then
        tools[#tools + 1] = { id = "top", icon = "push_pin",
            text = tonumber(book.top) == 1 and _("取消置顶") or _("置顶") }
    end
    if book.source_id and book.stable_id then
        if tonumber(book.read_state) == 1 then
            tools[#tools + 1] = { id = "unread", icon = "undo", text = _("未读") }
        else
            tools[#tools + 1] = { id = "read", icon = "done_all", text = _("已读") }
        end
        if tonumber(book.hidden) == 1 or tonumber(book.deleted) == 1 then
            tools[#tools + 1] = { id = "restore", icon = "restore_from_trash", text = _("恢复") }
        end
        tools[#tools + 1] = { id = "delete", icon = "delete", text = _("删除") }
    end
    local primary
    if target == nil and can_read and owner.readingTarget then
        target = owner:readingTarget(book)
    end
    if can_read then
        local text
        if target and target.text then
            text = target.text
        else
            local pct = Book.pct(book)
            text = pct > 0 and pct < 100 and _("继续阅读") or _("开始阅读")
        end
        primary = { id = "open", icon = "play_arrow", text = text,
            caption = target and target.caption or nil }
    end
    if target and target.select_text then
        tools[#tools + 1] = { id = "volumes", icon = "list", text = target.select_text }
    end
    return tools, primary
end

function Detail:showReviews()
    local owner = bookOwnerSource(self.book, self.source)
    if not owner or type(owner.bookReviewsAsync) ~= "function" then return end
    require("ui/network/manager"):runWhenConnected(function()
        local cancelled, job = false, nil
        local waiting = require("ui.themes.widgets.progress_dialog"):new{
            title = _("书评"), text = _("正在加载书评…"), dismissable = false,
            on_cancel = function()
                cancelled = true
                if job and job.cancel then job.cancel() end
            end,
        }
        job = waiting:showWhile(owner.bookReviewsAsync, owner, self.book, function(page, err)
            waiting:close()
            if cancelled or self.closed then return end
            if not page then
                Toast:new{ text = err or _("请求失败"), timeout = 3 }:show()
                return
            end
            local items = page.items or {}
            if #items == 0 then
                Toast:new{ text = _("暂无书评"), timeout = 2 }:show()
                return
            end
            local show = require("utils.extension").last("desktop.comments")
            if show then
                show(self.book, page)
                return
            end
            local lines = {}
            for _idx, item in ipairs(items) do
                local head = item.author or ""
                if item.time and item.time ~= "" then head = head .. "  " .. item.time end
                lines[#lines + 1] = head
                if item.grade and not item.reply_to then
                    lines[#lines + 1] = _("评分") .. " " .. tostring(item.grade)
                end
                local body = item.text or ""
                if item.reply_to and item.reply_to ~= "" then
                    body = T(_("回复 %1：%2"), item.reply_to, body)
                end
                lines[#lines + 1] = body
                lines[#lines + 1] = ""
            end
            if page.pages and page.pages > 1 then
                lines[#lines + 1] = _("还有更多书评")
            end
            require("ui.themes.widgets.text_viewer"):new{
                title = page.title or _("书评"), text = table.concat(lines, "\n"),
            }:show()
        end)
    end)
end

function Detail:startScrape()
    local book = self.book
    if not bookSupportsScrape(book, self.source) then
        Toast:new{ text = _("当前数据源不支持刮削"), timeout = 2 }:show()
        return
    end
    require("desktop.detail.scrape.ui").start(book, book.title, function()
        if not self.closed then self:reload() end
    end, self)
end

--- 单本重读文件内嵌元数据（只写 embedded 层，不动用户手改的 user 层）。
function Detail:refreshMeta()
    local book = self.book
    local owner = bookOwnerSource(book, self.source)
    if not owner or type(owner.refreshBookMetaAsync) ~= "function" then
        Toast:new{ text = _("当前数据源不支持") }:show()
        return
    end
    Toast:new{ text = _("正在读取内嵌元数据…"), timeout = 1 }:show()
    owner:refreshBookMetaAsync(book.stable_id, function(ok, err)
        if not ok then
            Toast:new{ text = err or _("读取失败") }:show()
            return
        end
        Toast:new{ text = _("元数据已刷新"), timeout = 1.5 }:show()
        if not self.closed then self:reload() end
    end)
end

--- 取 CloudLibrary 插件实例。它把自己挂在 ui.CloudLibrary 上（见其 main.lua 的 init）。
---@return table|nil
local function cloudLibraryPlugin()
    local FM = package.loaded["apps/filemanager/filemanager"]
    local fm = FM and FM.instance
    local cl = fm and fm.CloudLibrary
    if cl and type(cl.manual_sync) == "table" then return cl end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local rui = ReaderUI and ReaderUI.instance
    if rui and rui.CloudLibrary and type(rui.CloudLibrary.manual_sync) == "table" then
        return rui.CloudLibrary
    end
    return nil
end

--- CloudLibrary 是否可用（装了且初始化完）。
---@return boolean
function Detail.cloudLibraryAvailable()
    return cloudLibraryPlugin() ~= nil
end

--- 调 CloudLibrary 的元数据 / 书籍同步。单本，沿用它在长按菜单里的三个入口。
---@param which "upload_meta"|"download_meta"|"upload_book"
function Detail:cloudLibrarySync(which)
    local cl = cloudLibraryPlugin()
    local book = self.book
    local path = book.path
    if not cl then
        Toast:new{ text = _("CloudLibrary 不可用") }:show()
        return
    end
    if type(path) ~= "string" or path == "" then
        Toast:new{ text = _("找不到这本书的本地文件") }:show()
        return
    end
    local files = { [path] = true }
    -- CloudLibrary 是第三方插件，接口随时可能改名。方法缺失就提示，别让 nil 调用抛出去。
    local sync = cl.manual_sync
    local function needSync()
        if type(sync) == "table" and type(sync.processSelectedFiles) == "function" then return true end
        Toast:new{ text = _("CloudLibrary 不可用") }:show()
        return false
    end
    if which == "upload_meta" then
        if not needSync() then return end
        sync:processSelectedFiles(true, false, files)
    elseif which == "download_meta" then
        if not needSync() then return end
        local settings = cl.settings or {}
        sync:processSelectedFiles(false, settings.manual_download_mode == "merge", files)
    else
        -- CloudLibrary 用 dofile 加载 book_sync，不进 package.loaded；从插件根目录取。
        local root = cl.path
        local BookSync
        if type(root) == "string" and root ~= "" then
            local ok, mod = pcall(dofile, root .. "/book_sync.lua")
            if ok then BookSync = mod end
        end
        if type(BookSync) ~= "table" or type(BookSync.batchUploadFromSelectedFiles) ~= "function" then
            Toast:new{ text = _("CloudLibrary 不可用") }:show()
            return
        end
        local settings = cl.settings or {}
        BookSync.batchUploadFromSelectedFiles(files, settings.book_naming_mode or "title", settings, cl)
    end
end

--- 上传本书元数据到云库。
function Detail:cloudLibraryUploadMeta()
    self:cloudLibrarySync("upload_meta")
end

--- 从云库下载本书元数据。
function Detail:cloudLibraryDownloadMeta()
    self:cloudLibrarySync("download_meta")
end

--- 把本书文件上传到云库。
function Detail:cloudLibraryUploadBook()
    self:cloudLibrarySync("upload_book")
end

--- QuickUI 的元数据编辑器是否可用：插件装了、而且用户在 QuickUI 设置里开了这一项。
--- 读包内模块而不是全局：QuickUI 没装时 require 直接失败，不会牵连到本插件。
---@return boolean
function Detail.quickuiMetaAvailable()
    local ok, qm = pcall(require, "qui_metadata.qm_init")
    if not ok or type(qm) ~= "table" or type(qm.edit) ~= "function" then return false end
    local cfg = rawget(_G, "__QUICKUI_CONFIG")
    return type(cfg) == "table" and cfg.metadata_enabled == true
end

--- 用 QuickUI 的编辑器改这本本地书的文件内嵌元数据。
--- 它改的是文件本身（EPUB 的 OPF），改完要重读一遍让书库跟着更新。
function Detail:quickuiEditMeta()
    if not Detail.quickuiMetaAvailable() then
        Toast:new{ text = _("QuickUI 元数据编辑器不可用") }:show()
        return
    end
    local book = self.book
    local ok_read, qm = pcall(require, "qui_metadata.qm_init")
    if not ok_read or type(qm) ~= "table" or type(qm.edit) ~= "function" then
        Toast:new{ text = _("QuickUI 元数据编辑器不可用") }:show()
        return
    end
    local path = book.path
    if type(path) ~= "string" or path == "" then
        Toast:new{ text = _("找不到这本书的本地文件") }:show()
        return
    end
    local me = self
    local ok_open, open_err = pcall(qm.edit, path, function()
        -- 文件改了，重读内嵌元数据把 embedded 层刷新进书库。
        local owner = bookOwnerSource(book, me.source)
        if owner and type(owner.refreshBookMetaAsync) == "function" then
            owner:refreshBookMetaAsync(book.stable_id, function(done)
                if done and not me.closed then me:reload() end
            end)
        elseif not me.closed then
            me:reload()
        end
    end)
    if not ok_open then
        -- 第三方插件内部抛错不往外传，提示一下就收手。
        require("utils.log").warn("quickui metadata open failed", open_err)
        Toast:new{ text = _("QuickUI 元数据编辑器不可用") }:show()
    end
end

--- 导出为 EPUB：先把缺的章补进缓存，再用缓存的章节文件打包。
--- 不改变原有的章节下载逻辑，只是复用 cacheAllChaptersAsync 把章节补齐。
function Detail:exportEpub()
    if self.closed then return end
    local book = self.book
    -- 书城条目（zlib / opds）没有 BookSource 属主：resolve 不出来就会退到当前活跃源，
    -- 拿别的源的目录去查这本书，只会得到「目录为空」。这里直接拒掉。
    if storeBackend(book) then
        Toast:new{ text = _("书城条目请先加入书库再导出"), timeout = 2 }:show()
        return
    end
    local source = bookOwnerSource(book, self.source)
    if not source or type(source.cacheAllChaptersAsync) ~= "function" then
        Toast:new{ text = _("当前数据源不支持导出"), timeout = 2 }:show()
        return
    end
    -- 目录可能还没落地（没进过库、也没打开过），先拉一次再导出。
    local toc = require("source.toc").read(book.source_id, book.stable_id)
    if not toc or #toc == 0 then
        if type(source.loadTocAsync) ~= "function" then
            Toast:new{ text = _("目录为空，请先打开一次本书"), timeout = 2 }:show()
            return
        end
        local ProgressDialog = require("ui/themes/widgets/progress_dialog")
        local dlg = ProgressDialog:new{
            title = _("导出 EPUB"),
            text = _("正在获取目录..."),
            dismissable = false,
        }
        dlg:show()
        local identity = { source_id = book.source_id, stable_id = book.stable_id, book = book, source = source }
        source:loadTocAsync(identity, function(t, err)
            dlg:close()
            if not t or #t == 0 then
                Toast:new{ text = err or _("目录为空，无法导出"), timeout = 3 }:show()
                return
            end
            self:_do_export(book, source, t)
        end)
        return
    end
    self:_do_export(book, source, toc)
end

--- 确认输出位置后入队：补全章节 → 打包。漏章时让用户选重试还是跳过。
function Detail:_do_export(book, source, toc)
    local home_dir = G_reader_settings:readSetting("home_dir") or "/mnt/onboard"
    local safe_title = (book.title or book.stable_id):gsub("[/\\:%*%?\"<>|]", "_")
    local output_path = home_dir .. "/" .. safe_title .. ".epub"

    Confirm:new{
        text = T(_("导出前会自动检查并补全缺失的章节（共 %1 章，已下载的会跳过）。\n\n导出位置：%2\n\n是否继续？"),
            #toc, output_path),
        ok_text = _("开始导出"),
        ok_callback = function()
            os.execute("mkdir -p " .. string.format("%q", home_dir))

            require("workers.ui.task_dialog").start{
                key = "export\0" .. book.source_id .. "\0" .. book.stable_id,
                kind = "cache",
                title = book.title or book.stable_id,
                restartable = true,
                run = function(report, done)
                    local identity = { source_id = book.source_id, stable_id = book.stable_id, book = book, source = source }
                    report(_("检查缺失章节..."), 0, #toc)
                    local cache_job = source:cacheAllChaptersAsync(identity, function(cached, total)
                        report(_("补全章节"), cached, total)
                    end, function(ok, cached, err, total, failed, failed_idx)
                        if failed > 0 then
                            local shown = {}
                            for i = 1, math.min(#(failed_idx or {}), 10) do shown[#shown + 1] = failed_idx[i] end
                            local failed_str = table.concat(shown, _("、"))
                                .. (#(failed_idx or {}) > 10 and "…" or "")
                            Confirm:new{
                                text = T(_("有 %1 章下载失败（章号：%2）。\n\n是重试补全，还是跳过并导出当前已有章节？"),
                                    failed, failed_str),
                                ok_text = _("重试"),
                                ok_callback = function()
                                    local retry_job = source:cacheAllChaptersAsync(identity, function(c, t)
                                        report(_("重新补全章节"), c, t)
                                    end, function()
                                        report(_("准备打包..."), 0, 1)
                                        self:runEpubWorker(book, toc, output_path, report, done)
                                    end)
                                    if cache_job and cache_job.cancel then cache_job.cancel = retry_job.cancel end
                                end,
                                cancel_text = _("跳过并导出"),
                                cancel_callback = function()
                                    report(_("准备打包..."), 0, 1)
                                    self:runEpubWorker(book, toc, output_path, report, done)
                                end,
                            }:show()
                        else
                            report(_("准备打包..."), 0, 1)
                            self:runEpubWorker(book, toc, output_path, report, done)
                        end
                    end)
                    return {
                        cancel = function()
                            if cache_job and cache_job.cancel then cache_job.cancel() end
                        end,
                    }
                end,
                on_done = function(result)
                    if result.ok then
                        -- 导出的书归到同名 KOReader 收藏夹，方便在原生文件管理器里找。
                        pcall(function()
                            local ReadCollection = require("readcollection")
                            local COLLECTION_NAME = book.source_id or _("导出")
                            if not ReadCollection.coll then ReadCollection:_read() end
                            if not ReadCollection.coll[COLLECTION_NAME] then
                                ReadCollection:addCollection(COLLECTION_NAME)
                            end
                            if not ReadCollection:isFileInCollection(result.path, COLLECTION_NAME) then
                                ReadCollection:addItem(result.path, COLLECTION_NAME)
                                ReadCollection:write({ [COLLECTION_NAME] = true })
                            end
                        end)
                        Confirm:new{
                            text = T(_("导出成功：\n%1\n\n是否立即打开阅读？"), result.path),
                            ok_text = _("立即阅读"),
                            ok_callback = function()
                                require("desktop.open").book(self.plugin, {
                                    source_id = "local",
                                    stable_id = result.path,
                                    path = result.path,
                                    title = book.title,
                                })
                            end,
                            cancel_text = _("关闭"),
                        }:show()
                    else
                        Toast:new{ text = T(_("导出失败：%1"), result.error or _("未知错误")), timeout = 4 }:show()
                    end
                end,
            }
        end,
        cancel_text = _("取消"),
    }:show()
end

--- 子进程打包：章节文件与元数据交给 book.epub_worker。
function Detail:runEpubWorker(book, toc, output_path, report, done)
    local Paths = require("utils.paths")
    local Job = require("workers.job")
    local book_dir = Paths.bookWorkDir(book.stable_id, book.source_id)
    local BookDB = require("book.books_db")
    local full_row = BookDB.get(book.source_id, book.stable_id)
    local meta = (full_row and full_row.meta) or book.meta or {}

    local task = {
        book = {
            stable_id = book.stable_id,
            source_id = book.source_id,
            title = book.title or (full_row and full_row.title),
            authors = book.authors or (full_row and full_row.authors),
            intro = book.intro or (full_row and full_row.intro),
            category = book.category or (full_row and full_row.category),
            series = book.series or (full_row and full_row.series),
            tags = meta.tags,
            language = meta.language or "zh",
            publisher = meta.publisher,
            published = meta.published,
            isbn = meta.isbn,
        },
        toc = toc,
        output_path = output_path,
        book_dir = book_dir,
        container_xml = [[<?xml version="1.0" encoding="utf-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>]],
        css = "body{line-height:1.7;margin:5%;}p{text-indent:2em;margin:.45em 0;}img{max-width:100%;}",
    }

    Job.run(function()
        return require("book.epub_worker").run(task)
    end, {
        name = "export_epub",
        kind = "light",
        timeout = 300,
        on_done = done,
        on_failed = function(err)
            done({ ok = false, error = tostring(err) })
        end,
    })
end


end
