--[[--
按书籍身份解析属主源，并打开源返回的物理文档。

Open.generation + pending_job：新的打开会取消尚未交接给 Reader 的旧打开，过期回调丢弃，调用方不必防抖。
用 book.source_id 解析属主源，不用 Registry.current()（换源串书的根因）；关桌面排在 Reader 入栈之后一拍，避免闪 FM。

@module koplugin.book.desktop.open
--]]

local UIManager = require("ui/uimanager")
local logger = require("utils.log")
local Perf = require("utils.perf")
local Store = require("book.store")
local Mem = require("utils.mem")
local _ = require("gettext")
local T = require("ffi/util").template
local Toast = require("ui.themes.widgets.toast")

local Open = {
    pending_job = nil,
    generation = 0,
}

--- 关闭仍属于本次打开动作的书架桌面与详情页。
---@param plugin table
---@param desktop table|nil
local function closeDesktop(plugin, desktop)
    if not plugin or not desktop or plugin.desktop ~= desktop then return end
    if desktop.detail then
        UIManager:close(desktop.detail)
        desktop.detail = nil
    end
    UIManager:close(desktop)
    plugin.desktop = nil
end

--- 取消上一次尚未交给 ReaderReady 的打开动作。
local function cancelPending()
    Open.generation = Open.generation + 1
    local job = Open.pending_job
    Open.pending_job = nil
    if job and job.cancel then job:cancel() end
end

--- 相对当前可用内存偏大、且从没开过（没有 sidecar）：首次打开最容易把设备内存吃光。
---@param path string
---@return boolean, number size
local function isHeavyFirstOpen(path)
    local size = require("libs/libkoreader-lfs").attributes(path, "size") or 0
    if require("docsettings"):hasSidecarFile(path) then return false, size end
    return Mem.isHeavy(size), size
end

--- 下一拍打开阅读器；用户已切到其他文档时丢弃本次交接。
---@param plugin table
---@param path string
---@param generation integer
---@param done fun(ok: boolean) 交接给 ReaderUI 时 true，因用户已在读别的文档而放弃时 false
local function showReader(plugin, path, generation, done, title)
    local ReaderUI = require("apps/reader/readerui")
    require("reader.engine_progress").patchOpen()
    UIManager:nextTick(require("ui.guard").wrap("open document", function()
        if generation ~= Open.generation then return end
        local ui = ReaderUI.instance
        if ui and ui.document and ui.document.file ~= path then
            logger.dbg("desktop.open showReader skip: user reading other doc")
            done(false)
            return
        end
        local desktop = plugin and plugin.desktop
        local function open()
            logger.info("desktop.open reader", path)
            done(true)
            require("reader.engine_progress").opening_name = title
            ReaderUI:showReader(path, nil, nil, nil, function()
                -- 回调在阅读器上屏前同步执行：此刻就交还整屏反色，否则阅读器首帧按桌面的不反色画出白底，
                -- 等下一拍关桌面才变黑（闪白）。
                require("utils.night").setDesktop(false)
                -- KOReader 在此回调返回后才把 ReaderUI 放入窗口栈；再排一拍，
                -- 避免先关全屏桌面导致底层 FileManager 被重绘出来。
                UIManager:nextTick(require("ui.guard").wrap("open document", function()
                    closeDesktop(plugin, desktop)
                end))
            end)
        end
        local heavy, size = isHeavyFirstOpen(path)
        if heavy then
            local file_mb = Mem.mb(size) or 1
            local free_mb = Mem.mb(Mem.availableBytes())
            local text = free_mb
                and T(_("这本书文件很大（约 %1 MB；当前可用运行内存约 %2 MB），首次打开时可能占满运行内存，导致卡死甚至被系统强制结束。这通常是 KOReader 处理超大文件的限制，不是月读的问题。对 EPUB 已默认关闭内嵌字体与内嵌样式以减轻负担；若仍卡死，建议先拆分书籍或压缩其中的图片。\n\n仍要打开吗？"), file_mb, free_mb)
                or T(_("这本书文件很大（约 %1 MB），首次打开时可能占满运行内存，导致卡死甚至被系统强制结束。这通常是 KOReader 处理超大文件的限制，不是月读的问题。对 EPUB 已默认关闭内嵌字体与内嵌样式以减轻负担；若仍卡死，建议先拆分书籍或压缩其中的图片。\n\n仍要打开吗？"), file_mb)
            require("ui.themes.widgets.confirm"):new{
                text = text,
                ok_text = _("仍然打开"),
                cancel_text = _("取消"),
                ok_callback = open,
                cancel_callback = function() done(false) end,
            }:show()
            return
        end
        open()
    end))
end

--- 章会话（微信 / 番茄）打开前先把云端进度拿到手，直接开读到的那一章。
--- 不这么做的话，源在没有本地进度时一律从第一章开，进去以后才拉云端进度、
--- 发现和当前页不一致又弹「用本地还是云端」——用户点这本书就是要接着读，不该再问。
--- 本地已有进度、或调用方指定了章节时不动，走原来的流程。
---@param source table
---@param identity BookIdentity
---@param opts table|nil
---@param startOpen fun(open_opts: table|nil)
---@return { cancel: fun() }|nil job 需要先等进度时返回句柄，nil 表示可以立刻打开
local function resolveChapterAsync(source, identity, opts, startOpen)
    -- 纯本地目录是整本书，没有云端进度可问，位置只认 .sdr：这里插一脚只会把
    -- 正确的位置拽走。WebDAV 本地书和其它来源一律不动。
    local client = source._client
    if client and type(client.isWebdav) == "function" and not client:isWebdav() then return nil end
    if opts and opts.chapter_idx then return nil end
    if type(source.getProgressAsync) ~= "function" then return nil end
    local pending = require("book.progress_db").get(identity.source_id, identity.stable_id)
    if pending and (tonumber(pending.chapter_idx) or (tonumber(pending.fraction) or 0) > 0) then
        return nil
    end
    if not require("ui/network/manager"):isConnected() then return nil end

    local cancelled, job = false, nil
    local handle = { cancel = function()
        cancelled = true
        if job and job.cancel then job.cancel() end
    end }
    job = source:getProgressAsync(identity, function(pos)
        if cancelled then return end
        job = nil
        local idx = pos and tonumber(pos.chapter_idx)
        if idx and idx >= 1 then
            -- 云端进度先落库：开进去以后 onReaderReady 再拉一次时两边一致，不会再弹冲突。
            local ok, err = pcall(function()
                require("book.progress_db").upsertRemote(identity.source_id, identity.stable_id, pos)
            end)
            if not ok then logger.warn("desktop.open store remote progress failed", err) end
            startOpen({ chapter_idx = idx })
            return
        end
        startOpen(opts)
    end)
    return handle
end

--- 打开书籍：Book 身份决定属主源，源负责返回已登记的物理文档。
---@param plugin table
---@param book Book
---@param on_done fun(ok: boolean)|nil 异步结束（成功开阅读器或失败）后回调；被更新一代打开取消时不调用
---@param opts table|nil 交给源 openBookAsync（如 chapter_idx 指定打开哪章）
function Open.book(plugin, book, on_done, opts)
    --- 只在本代打开仍有效时通知调用方。
    ---@param ok boolean
    local function done(ok)
        if on_done then on_done(ok) end
    end
    if not book or not book.source_id or not book.stable_id then
        Toast:new{ text = _("无效书籍身份") }:show()
        done(false)
        return
    end

    local source, err = require("source.registry").resolve(book.source_id)
    if not source then
        Toast:new{ text = err or _("数据源不可用") }:show()
        done(false)
        return
    end
    if not source.openBookAsync then
        Toast:new{ text = _("当前数据源不支持打开书籍") }:show()
        done(false)
        return
    end

    cancelPending()
    local generation = Open.generation
    Store.rememberMany({ book })
    local identity = {
        source_id = book.source_id,
        stable_id = book.stable_id,
        source = source,
        book = book,
    }
    local started_at = Perf.now()
    local source_settled = false
    --- 真正交给源打开。可能先等云端进度回来，见 resolveChapterAsync。
    ---@param open_opts table|nil
    local function startOpen(open_opts)
        if generation ~= Open.generation then return end
        local source_job = source:openBookAsync(identity, open_opts, function(path, open_err, meta)
            source_settled = true
            if generation ~= Open.generation then return end
            Open.pending_job = nil
            logger.dbg("book.perf open.source", Perf.elapsedMs(started_at), "ms", book.source_id, path ~= nil)
            if meta and meta.handled then
                done(true)
                return
            end
            if meta and meta.cancelled then
                done(false)
                return
            end
            if not path then
                -- 源已经就这个错误弹过自己的确认框（原因写在框里），这里只记日志，
                -- 别再叠一个 Toast 盖上去。
                if meta and meta.silent then
                    require("utils.log").info("desktop.open silent failure", tostring(open_err))
                else
                    Toast:new{ text = open_err or _("无法打开书籍") }:show()
                end
                done(false)
                return
            end
            -- 原书上次读的是衍生版（排版 / 双语）且文件还在：改开那个版本。
            local open_path = require("reader.session.derived_note").last(path) or path
            showReader(plugin, open_path, generation, done, book.title)
        end)
        if not source_settled then
            if generation == Open.generation then
                Open.pending_job = source_job
            elseif source_job and source_job.cancel then
                source_job:cancel()
            end
        end
    end

    local pending = resolveChapterAsync(source, identity, opts, startOpen)
    if pending then
        -- 先把句柄挂上，用户切走时能取消这次「拉进度 + 打开」。
        Open.pending_job = pending
        return
    end
    startOpen(opts)
end

return Open
