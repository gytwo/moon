--[[--
书籍级阅读会话门面。

`on*` 入口与 KOReader 阅读事件同名、同参数（首参为插件实例），main.lua 直接挂到插件上。

ReaderSessionSnapshot 随单个文档 ReaderReady/CloseDocument 创建和销毁；
ReaderChapterSession 跨 switchDocument 保留到真正关书。物理路径解析出的 BookIdentity
是身份真相，目录、下载和入库由属主源负责，本模块只编排阅读生命周期与切章。

关书与休眠对 progress / notes / stats 一律只推不拉；切章带 skip_pull。
已读：fraction>=1 或 EndOfBook 标记；可选 99% 自动标记。源事件发给 identity.source，不回落 current。

@module koplugin.book.reader.session
--]]

local Store = require("book.store")
local Snapshot = require("reader.session.snapshot")
local ChapterMode = require("reader.session.chapter")
local Toc = require("reader.session.toc")
local Guard = require("ui.guard")
local _ = require("gettext")
local T = require("ffi/util").template

---@class BookReaderSession
---@field _snapshot ReaderSessionSnapshot|nil
local Session = {
    ---@type ReaderSessionSnapshot|nil
    _snapshot = nil,
    --- ReaderReady 超过这个毫秒数按 WARN 记分段耗时
    SLOW_READY_MS = 3000,
}

--- 属主源把静读天下的章号 / 字符偏移 / 页码换成这份文档上的坐标。
--- 换不出来的位置保持原样，百分比由源在写入时就算好。
---@param identity BookIdentity|nil
---@param pos ProgressPosition|nil
---@param ui table|nil
---@return ProgressPosition|nil
function Session.resolvePosition(identity, pos, ui)
    if type(pos) ~= "table" then return pos end
    local source = identity and identity.source
    if not source or type(source.refinePosition) ~= "function" then return pos end
    if pos.stable_id == nil then pos.stable_id = identity.stable_id end
    return source:refinePosition(pos, ui) or pos
end

--- 月读是否认这份文档：会话身份就是 Store.identityFor 按这份文件解析的，再看是章节文件还是书架成员。
--- deleted=1 是书架已移除的成员，交回原生。
---@param snapshot ReaderSessionSnapshot|nil
---@return boolean
local function moonRecognizes(snapshot)
    if not snapshot or not snapshot.identity then return false end
    local id = snapshot.identity
    if id.chapter_idx ~= nil then return true end
    -- deleted=1 是 touch 非成员；缺省 / 0 = 书架上的书
    return id.book ~= nil and tonumber(id.book.deleted) ~= 1
end

--- 按全书进度收敛已读状态：100% 是事实，99% 仅是用户可选便利规则。
---@param session ReaderSessionSnapshot|nil
---@param complete boolean|nil EndOfBook 的完成兜底
local function updateReadState(session, complete)
    if not session or not session.identity then return end
    local book = session.identity.book
    local read_state = tonumber(book and book.read_state) or 0
    local finished = complete == true or (tonumber(session.fraction) or 0) >= 1
    local BookDB = require("book.books_db")
    local ok, kind
    -- 写库失败或没有 book 缓存可回写时，同一会话不再每次翻页重试。
    local tried = session.read_marks or {}
    session.read_marks = tried
    if finished and read_state ~= 1 and not tried.complete then
        kind = "complete"
        ok = BookDB.markReadComplete(session.identity.source_id, session.identity.stable_id)
    elseif not finished and session.percent >= 99 and read_state == 0 and not tried.auto
        and require("utils.settings").get("reader").auto_mark_read_at_99 == true then
        kind = "auto"
        ok = BookDB.markReadAutomatically(session.identity.source_id, session.identity.stable_id)
    end
    if kind and not (ok and book) then tried[kind] = true end
    if ok and book then book.read_state = 1 end
end

--- 安装本插件的书籍结束处理。
--- 只接管 Store.identityFor 认得出的书（章节文件 / 书架成员）；库外顺手登记的不算，交回原生。
---@param plugin table
---@param ui table
local function installEndOfBookHandler(plugin, ui)
    local status = ui and ui.status
    if not status or type(status.onEndOfBook) ~= "function"
        or ui._book_end_of_book_handler then
        return
    end
    ui._book_end_of_book_handler = true
    local original = status.onEndOfBook
    status.onEndOfBook = Guard.wrap("onEndOfBook", function(self, ...)
        local snapshot = Session._snapshot
        require("utils.log").info("book end of book", snapshot and snapshot.identity and snapshot.identity.chapter_idx)
        if ChapterMode.onChapterBoundary(snapshot, 1) then
            return true
        end
        if moonRecognizes(snapshot) then
            updateReadState(snapshot, true)
            require("reader.end_dialog").show(plugin, snapshot.identity)
            return true
        end
        if snapshot then updateReadState(snapshot, true) end
        return original(self, ...)
    end)
end

---@param plugin table
---@param session ReaderSessionSnapshot
---@param skip_pull boolean|nil 连续章节切章导航：跳过云端进度拉取与注解拉取
---@param span PerfSpan reader.ready 分段；各步单独记，慢在 warn 行里能看见
local function bootstrapReading(plugin, session, skip_pull, span)
    require("reader.session.stats").start(session)
    span:lap("stats")
    -- page.onCreate 自己再拆 features / pos / menus。
    require("reader.page").onCreate(plugin, span)
    -- 首绘前同步写入注解：晚一个 tick 云端划线就要等下次刷新才出现。切章同样要重来，
    -- 因为注解按 chapter_idx 分片。applyLocal 再拆 note_snap / note_derived。
    require("reader.session.note").applyLocal(plugin.ui, session.identity, span)
    if skip_pull then return end
    require("reader.session.progress").pull(session)
    span:lap("progress")
    require("reader.session.note").pull(plugin.ui, session.identity)
    span:lap("pull")
end

--- 整书用已打开的文档补本地封面：云端没封面的书下载后靠它显示（书架/详情/锁屏认这个文件）。
--- 放到下一拍不拖首绘；已有封面直接跳过，文档已换掉就放弃。
---@param ui table
---@param identity BookIdentity
local function ensureCover(ui, identity)
    local doc = ui.document
    require("ui/uimanager"):nextTick(require("ui.guard").wrap("ensure cover", function()
        if ui.document ~= doc then return end
        local Paths = require("utils.paths")
        Paths.ensureLayout(identity.source_id)
        require("book.cover").save(doc, Paths.coverPath(identity.stable_id, identity.source_id))
    end))
end

--- 当前阅读快照；调用方只读，不得修改其字段。
---@return ReaderSessionSnapshot|nil
function Session.current()
    return Session._snapshot
end

--- 当前是否为连续章节阅读模式（身份带章序号即章节文件）。
---@return boolean
function Session.isChapterMode()
    local snapshot = Session._snapshot
    return snapshot ~= nil and snapshot.identity.chapter_idx ~= nil
end

--- 当前活跃书籍目录；整书来自 KOReader 文档 TOC，连续章节来自 books.toc。
---@return BookChapter[]|nil
function Session.toc()
    return Toc.list(Session._snapshot)
end

--- 当前目录章序号；两种模式在 toc 可用时均有效。
---@param snapshot ReaderSessionSnapshot|nil 缺省当前会话
---@return integer|nil
function Session.chapterIndex(snapshot)
    snapshot = snapshot or Session._snapshot
    local current = Toc.current(snapshot)
    return current and current.idx or nil
end

--- 当前章节标题；两种模式在 toc 可用时均有效。
---@param snapshot ReaderSessionSnapshot|nil 缺省当前会话
---@return string|nil
function Session.chapterTitle(snapshot)
    snapshot = snapshot or Session._snapshot
    local current = Toc.current(snapshot)
    return current and current.title or nil
end

--- 当前页在本章的序号与本章页数；两种模式均有效，不在任何章节内返回 nil。
---@param snapshot ReaderSessionSnapshot|nil 缺省当前会话
---@return integer|nil page
---@return integer|nil count
function Session.chapterPages(snapshot)
    return Toc.chapterPages(snapshot or Session._snapshot)
end

--- 全书页码。按章打开用目录估算（没字数就按本章页数外推，估不出退回文档页码）；
--- 整本书与章内页码同一套序号。顶栏 / 侧栏 / 锁屏共用。
---@param snapshot ReaderSessionSnapshot|nil 缺省当前会话
---@return integer page
---@return integer total
function Session.bookPages(snapshot)
    snapshot = snapshot or Session._snapshot
    if not snapshot then return 0, 0 end
    local page = tonumber(snapshot.page) or 0
    local total = tonumber(snapshot.total_pages) or 0
    local Pages = require("reader.session.pages")
    if snapshot.identity and snapshot.identity.chapter_idx ~= nil then
        local estimated, estimated_total = Pages.estimate(
            Toc.list(snapshot), snapshot.identity.chapter_idx, page, total)
        if estimated then return estimated, estimated_total end
        return page, total
    end
    return Pages.document(snapshot.ui, page, total)
end

--- 全书剩余阅读时间估算（秒）；数据不足或已读完返回 nil。
---@return number|nil
function Session.remainingSeconds()
    return Snapshot.remainingSeconds(Session._snapshot)
end

--- 按章打开时 sidecar / 文档属性用书名，不用章文件 <title>（旧缓存仍是章名）。
---@param doc_settings table
---@param document table
---@param identity BookIdentity|nil
local function applyChapterBookTitle(doc_settings, document, identity)
    local title = identity and identity.chapter_idx and identity.book and identity.book.title
    if type(title) ~= "string" or title == "" then return end
    local props = doc_settings:readSetting("doc_props") or {}
    if props.title == title and props.display_title == title then return end
    props.title = title
    props.display_title = title
    doc_settings:saveSetting("doc_props", props)
    if type(document.doc_props) == "table" then
        document.doc_props.title = title
        document.doc_props.display_title = title
    end
end

--- DocSettingsLoad：读 sidecar 前写入全书排版偏好、漫画 CBZ 对齐默认与状态栏偏好，由原生模块加载。
---@param _plugin table Book 插件实例
---@param doc_settings table
---@param document table
function Session.onDocSettingsLoad(_plugin, doc_settings, document)
    -- 三处都要身份：只查一次库（库外书每次查不到还要读设置、翻 meta.json）。
    local file = document and document.file
    local identity = type(file) == "string" and file ~= "" and Store.identityFor(file) or nil
    local prefs = require("reader.prefs")
    prefs.inject(doc_settings, document, identity)
    prefs.injectComic(doc_settings, document, identity)
    require("utils.extension").emit("reader.doc_settings", doc_settings, document)
    applyChapterBookTitle(doc_settings, document, identity)
end

--- KOReader 2026.07 书籍元数据归档的坏状态：选归档目录的回调 path 为 nil 时 saveSetting 把
--- document_metadata_arc_folder 删了，「关书时归档」开关却还开着；此后每次关书 saveSettingsArcFile
--- 对 nil 路径 LuaSettings:open 必炸，sidecar 落不了盘；菜单里那个开关又因没目录而灰掉，用户无法自救。
--- 没有目录的开关毫无意义，直接关掉。每次开书都查，状态在会话中重新出现也能在下一次关书前修好。
function Session.repairMetadataArc()
    if G_reader_settings:isTrue("document_metadata_arc_on_closing")
        and G_reader_settings:hasNot("document_metadata_arc_folder") then
        require("utils.log").warn("book metadata archive enabled without folder; disabling to keep book closing alive")
        G_reader_settings:delSetting("document_metadata_arc_on_closing")
    end
end

--- ReaderReady：按物理路径重建阅读快照并启动统计、进度和阅读 UI。
---@param plugin table Book 插件实例
function Session.onReaderReady(plugin)
    -- ReaderReady 期间 KOReader 屏蔽全部输入，这里慢几十秒用户就是「点什么都没反应」：分段计时，超阈值 warn。
    local span = require("utils.perf").begin("reader.ready")
    Session.repairMetadataArc()
    Session._snapshot = nil
    local ui = plugin.ui
    local identity = Store.ensureIdentity(ui.document.file)
    if not identity then
        ChapterMode.clearActiveChapter(nil)
        -- 库外的书月读不管：不建会话、不提示，交给原生阅读
        if not require("utils.paths").isMoonPath(ui.document.file) then return end
        require("ui.themes.widgets.confirm"):new{
            text = _("无法识别此书，请从月读打开。"),
            ok_text = _("关闭文档"),
            ok_callback = function() ui:onClose() end,
            cancel_text = _("仍要阅读"),
        }:show()
        return
    end
    span:lap("identity")
    -- 本地书关联了微信读书书目：把书目挂到身份上，关书时借它上报时长 / 进度 / 标注。
    if identity.source_id == "local" then
        local Linked = require("features.reviews.linked")
        local Registry = require("source.registry")
        -- 一本书可能同时关联多个来源（微信 + 番茄）。上报只认开了开关的那条，
        -- 不能拿第一条——顺序不保证，会挑到没开上报的那个源。
        local candidates = {}
        if identity.chapter_idx then
            local only = Linked.getFor(identity)
            if only then candidates[1] = only end
        else
            for _idx, item in ipairs(Linked.list(ui)) do candidates[#candidates + 1] = item end
        end
        local link, owner
        for _idx, item in ipairs(candidates) do
            -- 三个开关任意一个开着都算要上报；漏掉 hours 会让「只报时间」整条链不启动。
            if item.source_id and item.book_id
                    and (item.report_hours == true or item.report_progress == true
                        or item.report_notes == true) then
                link = item
                owner = Registry.resolve(item.source_id)
                if owner then break end
            end
        end
        if owner and link.book_id then
            identity.report_source = owner
            identity.report_book_id = link.book_id
            -- 开书这一刻的快照，只作日志 / 调试参考；真正判据由 reportSource 现读关联项，
            -- 否则书里改了开关要重开书才生效。
            local wechat = owner.id == "weread"
            identity.report = {
                hours = wechat and link.report_hours == true,
                progress = wechat and link.report_progress == true,
                notes = wechat and link.report_notes == true,
            }
        end
        require("utils.log").info("book.report ready",
            "picked", tostring(link and link.source_id))
    end
    Session._snapshot = Snapshot.new(ui, identity)
    installEndOfBookHandler(plugin, ui)
    local chapter_mode = identity.chapter_idx ~= nil
    local skip_pull
    if chapter_mode then
        skip_pull = ChapterMode.onReaderReady(plugin, Session._snapshot)
    else
        ChapterMode.clearActiveChapter(Session._snapshot)
        Snapshot.refresh(Session._snapshot)
        -- 边车缺失，或仍停在同步前的旧位置：用本地进度回落。
        -- 精确坐标由属主源先算好；算不出的，行里的百分比就是落点。
        -- 边车已经恢复了 xpointer 就别再细化：阅读的章内字符会变成页首坐标，
        -- 和边车不是同一串，fraction 又是占位 0，每次开书都跳到 0.0%。
        local ready_id = Session._snapshot.identity
        local ready = require("book.progress_db").get(ready_id.source_id, ready_id.stable_id)
        local restored = ui.rolling and type(ui.rolling.xpointer) == "string" and ui.rolling.xpointer ~= ""
        if ready and not restored then ready = Session.resolvePosition(ready_id, ready, ui) end
        require("reader.session.progress").applyLocalPending(Session._snapshot, ready)
        Snapshot.refresh(Session._snapshot)
        require("reader.session.auto_toc").start(Session._snapshot)
        ensureCover(ui, identity)
        local description = (ui.doc_props or {}).description
        if ((identity.book or {}).intro or "") == "" and type(description) == "string" then
            -- 首页「当前阅读」只读库，文件自带的简介要落库才显示得出来
            require("book.books_db").fillIntro(identity.source_id, identity.stable_id,
                require("utils.text").stripHtml(description))
        end
    end
    span:lap("snapshot")
    updateReadState(Session._snapshot)
    span:lap("state")
    bootstrapReading(plugin, Session._snapshot, skip_pull, span)
    if chapter_mode then
        ChapterMode.afterBootstrap(plugin, Session._snapshot)
        span:lap("after")
    end
    if identity.source then
        identity.source:onEvent("reading_started", {
            identity = identity,
            position = require("reader.session.progress").position(Session._snapshot),
        })
    end
    span:finish(Session.SLOW_READY_MS, identity.source_id, chapter_mode and "chapter" or "book")
    require("reader.page_diag").install()
end

--- 推送当前进度和注解。span 可选：关书 / 休眠把同步段拆进同一条 warn。
---@param plugin table
---@param span PerfSpan|nil
local function syncReading(plugin, span)
    local function lap(name)
        if span then span:lap(name) end
    end
    local identity = Session._snapshot and Session._snapshot.identity
    local source = identity and identity.source
    -- 进度要在时长之后推：微信开着的书时长先让给进度请求（坐标和时长同一条 /book/read），最后落地的才是本地位置。
    if source then source:onEvent("reading_stopped", { identity = identity }) end
    lap("event")
    --- 两件事（进度存盘、计时结清）都完成后才推，避免拿半截快照去上报。
    --- 以前靠 waiting 自减两次到期，任一路径没回调就永远推不了；改成两个标记各自置位。
    local done_progress, done_stats = false, false
    local pushed = false
    -- 标注来源章节 HTML 的快照：关书流程里同步取好，异步那一步只读它。
    -- 标注条目本身取自 notes 表（.sdr 的库内镜像，含删除墓碑），不在这里读 ui。
    local local_notes_snapshots
    --- 本地书把标注推给关联来源：逐章换算成来源的字符区间再上传。
    --- 必须在进度那条之后跑：两者都要来源章节原文，先跑的那条会把它拉下来缓存住。
    ---@param owner table 关联来源
    ---@param ui table ReaderUI
    ---@param id BookIdentity
    ---@param link table|nil 已解析好的关联项；不给就按 owner.id 现查
    --- 建（或取）某个来源的标注快照。必须在 ui 还活着的时候调。
    --- 快照按 owner.id 分开：一本书可能同时关联多个来源，各自推自己那份，
    --- 共用一个 snapshot 会让第二个来源拿着第一个的 link 去推。
    ---@param owner table 关联来源
    ---@param ui table ReaderUI
    ---@param id BookIdentity
    ---@param link table|nil 已解析好的关联项；不给就按 owner.id 现查
    ---@return table snap
    local function notesSnapshot(owner, ui, id, link)
        local snap = local_notes_snapshots and local_notes_snapshots[owner.id]
        if snap then return snap end
        local htmls, doc = {}, ui and ui.document
        local items = require("book.note.normalize").decode(
            (require("book.note_db").get(id.source_id, id.stable_id, 0) or {}).payload
        ) or {}
        for _idx, item in ipairs(items) do
            local pos0 = item.pos0
            if type(pos0) == "string" then
                local frag = pos0:match("DocFragment%[(%d+)%]")
                if frag and not htmls[frag] and type(doc) == "table"
                        and type(doc.getHTMLFromXPointer) == "function" then
                    local ok, html = pcall(doc.getHTMLFromXPointer, doc,
                        "/body/DocFragment[" .. frag .. "]", 0x0020)
                    htmls[frag] = (ok and type(html) == "string" and html ~= "") and html or false
                end
            end
        end
        if not link then
            local Linked = require("features.reviews.linked")
            for _idx, item in ipairs(Linked.list(ui)) do
                if item.source_id == owner.id and item.book_id then link = item break end
            end
        end
        local_notes_snapshots = local_notes_snapshots or {}
        snap = { htmls = htmls, link = link }
        local_notes_snapshots[owner.id] = snap
        return snap
    end

    ---@param warm_only boolean|nil 只建快照、不发请求（进度上报前先把原文取好）
    local function reportLocalNotes(owner, ui, id, link, warm_only)
        local snap = notesSnapshot(owner, ui, id, link)
        if warm_only then return end
        if not snap.link then
            require("utils.log").warn("book.reviews local notes no link", owner.id)
            return
        end
        require("features.reviews.annotations_push").run{
            owner = owner,
            link = snap.link,
            source_id = id.source_id,
            stable_id = id.stable_id,
            chapter_html = function(pos0)
                local frag = tostring(pos0):match("DocFragment%[(%d+)%]")
                return frag and snap.htmls[frag] or nil
            end,
            done = function(ok, pushed, err)
                if not ok then
                    require("utils.log").warn("book.reviews local notes failed", pushed, err)
                else
                    require("utils.log").info("book.reviews local notes reported", "count", pushed)
                end
            end,
        }
    end

    --- 只报时间：时长 + 来源已有的坐标。
    --- 不走 putProgressAsync —— 那条要先把本地位置换算成章节原文字符偏移，
    --- 必然下载一次原文。这里让来源自己用本地缓存的坐标，没有就取它云端的，
    --- 全程不下正文，是三种上报里代价最小的。
    ---@param owner table 关联来源
    ---@param ui table ReaderUI
    ---@param id BookIdentity
    ---@param on_done fun()|nil 上报结束（成功或失败）后调用，接着走标注那一步
    local function reportLocalHoursOnly(owner, ui, id, on_done)
        local Linked = require("features.reviews.linked")
        local link
        for _idx, item in ipairs(Linked.list(ui)) do
            if item.source_id == owner.id and item.book_id then link = item break end
        end
        if not link then
            require("utils.log").warn("book.progress local hours no link", owner.id)
            if on_done then on_done() end
            return
        end
        require("book.stats").pushLocalAsWechat(id.source_id, owner, link.book_id,
            function(ok, result)
                if not ok then
                    require("utils.log").warn("book.progress local hours failed", result)
                else
                    require("utils.log").info("book.progress local hours reported",
                        type(result) == "string" and result or "ok")
                end
                if on_done then on_done() end
            end)
    end

    --- 本地整本书的进度直接发给关联来源：只报「读到第几章 + 章内百分比 + 全书百分比」。
    --- 走源的 putProgressAsync：它优先读 pos.chapter_idx，不需要章节原文。
    --- 绕开 syncProgressAsync，那条路是给章节会话按章原文算字符偏移的，
    --- 本地书没有章节原文，硬走只会白拉一次章节包。
    ---@param owner table 关联来源
    ---@param ui table ReaderUI
    ---@param id BookIdentity
    ---@param on_done fun()|nil 上报结束（成功或失败）后调用，接着走标注那一步
    local function reportLocalProgress(owner, ui, id, on_done)
        if type(owner.putProgressAsync) ~= "function" then
            if on_done then on_done() end
            return
        end
        local Linked = require("features.reviews.linked")
        local link
        for _idx, item in ipairs(Linked.list(ui)) do
            if item.source_id == owner.id and item.book_id then link = item break end
        end
        if not link then
            require("utils.log").warn("book.progress local report no link", owner.id)
            if on_done then on_done() end
            return
        end
        -- 坐标从进度库读（关书前刚存下的那一行），不碰 ui：网络回调回来时 UI 早没了。
        Linked.reportTargetAsync(id.source_id, id.stable_id, owner, link, function(target, err)
            if not target then
                require("utils.log").warn("book.progress local report skipped", err)
                if on_done then on_done() end
                return
            end
            -- 时长必须和坐标同一条请求发：来源服务端读到阅读时长才肯改位置。
            -- 来源内部按 identity.stable_id 查 pendingHours，而时长行记的是本地书 id，
            -- 所以先把这些行临时挂到关联书目的名下，请求结束后再改回来。
            local restore = require("book.stats").rehomeHours(id.source_id, id.stable_id,
                owner.id, link.book_id)
            -- 临时身份：源 id / 书目换成关联的，章号用云端那一章的序号。
            local remote = {
                source_id = owner.id,
                stable_id = link.book_id,
                chapter_idx = target.idx,
                source = owner,
            }
            local ok_call, job_or_err = pcall(function()
                return owner:putProgressAsync(remote, {
                    fraction = target.book_fraction,
                    chapter_idx = target.idx,
                    chapter_fraction = target.chapter_fraction,
                }, function(ok, push_err)
                    if restore then restore() end
                    if not ok then
                        require("utils.log").warn("book.progress local report failed", push_err)
                    else
                        require("utils.log").info("book.progress local reported",
                            "chapter", target.idx, "book", target.book_fraction,
                            "in_chapter", target.chapter_fraction)
                    end
                    if on_done then on_done() end
                end)
            end)
            if not ok_call then
                require("utils.log").warn("book.progress local report threw", tostring(job_or_err))
                if restore then restore() end
                if on_done then on_done() end
            end
        end)
    end
    --- 本地书关联了段评来源、且开了对应上报时，用那个源替掉本地源。
    --- 每次现读关联项：书里改开关是即时的，开书时算好的那份会过期。
    ---@param field string report 表里的字段名（hours / progress / notes）
    ---@return table|nil 目标源（开了且确有该方法才返回）
    --- 本地书当前要拿去上报的来源；开关全关时返回 nil。
    --- 不依赖开书快照：书里改开关是即时的，而开书时若三个开关都关着，
    --- identity.report_source 压根没设过，后面点开也走不到这里。
    ---@return table|nil owner
    ---@return ReviewLink|nil link
    --- 本地书关联的所有「要替它上报」的来源。
    ---
    --- 一本书可以同时关联多个来源（微信读书 + 聚合源），每个都应该各自收到进度 ——
    --- 只挑一个上报，另一个就永远不知道用户读到哪里了。
    --- 不写死 weread：聚合源也能报进度（它把进度写进大灰狼书架条目）。
    ---@return { owner: table, link: table }[]
    local function reportTargets()
        if not identity or identity.chapter_idx then return {} end
        local Linked = require("features.reviews.linked")
        local out = {}
        for _idx, item in ipairs(Linked.list(plugin.ui)) do
            if item.book_id and (item.report_hours == true or item.report_progress == true
                    or item.report_notes == true) then
                local owner = require("source.registry").resolve(item.source_id)
                if owner then out[#out + 1] = { owner = owner, link = item } end
            end
        end
        return out
    end

    --- 按档位筛出要上报的来源。
    ---@param field string report 表里的字段名（hours / progress / notes）
    ---@return { owner: table, link: table }[]
    local function reportSources(field)
        local out = {}
        for _idx, target in ipairs(reportTargets()) do
            local link, owner = target.link, target.owner
            -- 互斥兜底：两档都开着时以进度为准（进度那条也带时长，不会丢）。
            local on
            if field == "hours" then
                on = link.report_hours == true and link.report_progress ~= true
            elseif field == "progress" then
                on = link.report_progress == true
            else
                on = link.report_notes == true
            end
            -- 源得真有对应的方法，否则报不了。
            local method = field == "notes" and "syncNotesAsync" or "putProgressAsync"
            if on and type(owner[method]) == "function" then
                out[#out + 1] = target
            end
        end
        return out
    end
    local function pushProgress()
        if pushed then return end
        if not (done_progress and done_stats) then return end
        pushed = true
        if not progress_saved then return end
        -- 本地整本书关联了来源：按用户开的那一档上报。
        --   只报时间   → 时长 + 来源已有的坐标，不去下章节原文（风险最小）
        --   时间和进度 → 时长 + 本地真实位置，要下原文才能换算字符偏移
        -- 标注排在其后：两条都要来源章节原文，先跑的这条会把它拉下来缓存住。
        --
        -- 一本书可能同时关联多个来源（微信读书 + 聚合源），每个都各报一次：
        -- 只挑一个报，另一个就永远停在旧位置。
        local targets = reportTargets()
        if #targets > 0 then
            -- 标注要用的章节 HTML 必须在**现在**取好：后面的进度上报是个异步往返
            -- （要下章节原文，几秒起步），回来时 ui.document 早拆了，那时再取快照
            -- 只会拿到空内容 —— 表现就是「进度和标注同时开时，标注一条都推不上去」。
            for _i, target in ipairs(targets) do
                if target.link.report_notes == true then
                    reportLocalNotes(target.owner, plugin.ui, identity, target.link, true)
                end
            end
            -- 每个来源独立计数；全部走完才算这一轮上报结束。
            ---@param done fun(result: table)
            ---@param progress fun(text: string|nil, count: integer|nil, total: integer|nil)|nil 上报进度
            local function run(done, progress)
                local pending, finished_n = #targets, 0
                local function step(index)
                    if index > #targets then return end
                    local target = targets[index]
                    local owner, link = target.owner, target.link
                    local function next_target()
                        pending = pending - 1
                        finished_n = finished_n + 1
                        -- 每报完一个来源就推一格。文字里别再写 "1/2"：任务详情本身
                        -- 会把 count/total 拼在后面，再写一遍就成了「1/2 1/2」。
                        if progress then
                            progress(T(_("已上报 %1 个来源"), finished_n), finished_n, #targets)
                        end
                        step(index + 1)
                        if pending == 0 then done({ ok = true }) end
                    end
                    local function doNotes()
                        if link.report_notes == true and type(owner.syncNotesAsync) == "function" then
                            reportLocalNotes(owner, plugin.ui, identity, link)
                        end
                        next_target()
                    end
                    if link.report_progress == true and type(owner.putProgressAsync) == "function" then
                        reportLocalProgress(owner, plugin.ui, identity, doNotes)
                    elseif link.report_hours == true and type(owner.putProgressAsync) == "function" then
                        reportLocalHoursOnly(owner, plugin.ui, identity, doNotes)
                    else
                        doNotes()
                    end
                end
                step(1)
            end
            -- 进后台任务队列：上报要拉章节原文 / 走几趟网络，几秒到几十秒都有可能。
            -- 关书时不该把界面卡在这里，用户在「后台任务」里能看到进度和完成状态。
            -- 队列忙不过来（同类任务正在跑 / 队列满）就退回前台直跑，保证不丢这次上报。
            local Tasks = require("workers.tasks")
            -- 标题里点明「本地书」：后台任务里和源书自己的同步同名同 kind，
            -- 不标出来分不清这次推的是哪个。
            local label = T(_("本地书 · 上报阅读进度（%1 处）"), #targets)
            local task = Tasks.enqueue{
                key = "local-report\0" .. tostring(identity.source_id) .. "\0" .. tostring(identity.stable_id),
                kind = "sync", title = label,
                run = function(report, finish)
                    report(_("正在上报本地书进度"), 0, #targets)
                    run(finish, report)
                end,
            }
            if not task then
                run(function() end)
            end
            return
        end
        -- 源书：走它自己的进度同步。
        local target = source
        if not (target and target.syncProgressAsync) then return end
        if not require("book.progress").canPush(identity) then return end
        -- 关书只负责把本地新版本推上去。立即回拉可能读到微信尚未收敛的
        -- 旧值，再把刚上传的进度覆盖掉；远端拉取统一留给下次 ReaderReady。
        target:syncProgressAsync({
            identity = identity,
            dirty_only = true,
        }, function() end)
    end
    if source and identity then
        require("reader.session.progress").save(Session._snapshot, function(ok)
            progress_saved, done_progress = ok, true
            pushProgress()
        end)
        lap("progress")
        require("reader.session.note").save(plugin.ui, identity, nil, function(ok)
            if not ok then return end
            -- 开了「上报标注」的关联来源各推一次；一个都没开就走源自己。
            local pushed_any = false
            for _idx, target in ipairs(reportSources("notes")) do
                pushed_any = true
                -- 关书只推脏注解；完整 pull 留给下次 ReaderReady，避免未收敛远端盖本地。
                target.owner:syncNotesAsync({
                    identity = identity,
                    dirty_only = true,
                }, function() end)
            end
            if not pushed_any and source and source.syncNotesAsync then
                source:syncNotesAsync({
                    identity = identity,
                    dirty_only = true,
                }, function() end)
            end
        end)
        lap("notes")
    end
    require("reader.session.stats").stop(function()
        -- 计时结清后统一收口。本地书按用户开的那一档上报（见 pushProgress）；
        -- 源书走原有的 stats 同步。
        done_stats = true
        -- 本地书只要开了任意一档（含只开标注）都由 pushProgress 分流。
        -- 这里现读开关：书里刚点开的那一档也要在本次关书就生效。
        if #reportTargets() > 0 then
            pushProgress()
            return
        end
        if source and source.syncStatsAsync then
            source:syncStatsAsync({ dirty_only = true }, function()
                if identity then pushProgress() end
            end)
            return
        end
        pushProgress()
    end)
    lap("stats")
end

--- CloseDocument：结清阅读状态；切章保留目录，真正关书清除全部章节状态。
---@param plugin table Book 插件实例
function Session.onCloseDocument(plugin)
    require("reader.page_diag").uninstall()
    local span = require("utils.perf").begin("reader.close")
    if Session._snapshot and plugin.ui then
        require("reader.prefs").captureAndSave(plugin.ui, Session._snapshot.identity)
    end
    span:lap("prefs")
    syncReading(plugin, span)
    require("reader.session.auto_toc").stop(Session._snapshot)
    if ChapterMode.onCloseDocument(Session._snapshot) then
        require("reader.session.progress").clearConflicts(Session._snapshot and Session._snapshot.identity)
    end
    Session._snapshot = nil
    span:lap("rest")
    span:finish(Session.SLOW_READY_MS)
    -- Restart → quit(85) 不发 Exit。进度已经在上面落盘，这里再走退出收尾，清掉 .running。
    if plugin._restarting then
        plugin._restarting = nil
        plugin:onExit()
    end
end

--- PageUpdate（分页视图）：结清上一页统计、刷新快照，并通知属主源。重画归 ReaderView，这里不再 setDirty（会多一次整屏刷新）。
---@param plugin table Book 插件实例
---@param page number|nil
function Session.onPageUpdate(plugin, page)
    local session = Session._snapshot
    if not session then
        require("reader.session.stats").onPage(nil)
        return
    end
    -- 每翻一页都走这里，这里慢就是「翻不动」：超 100ms 记下来，并带上各步耗时。
    local Perf = require("utils.perf")
    local started_at = Perf.now()
    local span = Perf.begin("page.update")
    Snapshot.refresh(session, page)
    span:lap("snapshot")
    updateReadState(session)
    span:lap("read_state")
    require("reader.session.stats").onPage(session)
    span:lap("stats")
    require("utils.extension").emit("reader.page_updated", plugin)
    span:lap("ext")
    local source = session.identity.source
    if source then
        source:onEvent("page_changed", {
            identity = session.identity,
            page = session.page,
            total_pages = session.total_pages,
            percent = session.percent,
            position = session.position,
        })
    end
    span:lap("source")
    ChapterMode.refreshTocIfNeeded(session)
    span:lap("toc")
    if Perf.elapsedMs(started_at) >= 100 then span:finish(100) end
    require("reader.page_diag").notePageUpdate(started_at, session.page)
end

--- PosUpdate（滚动视图）：同 PageUpdate。
---@param plugin table Book 插件实例
---@param _pos number
---@param page number|nil
function Session.onPosUpdate(plugin, _pos, page)
    Session.onPageUpdate(plugin, page)
end

--- 注解变化：落盘后已在线才 dirty push；离线留脏给源 onNetworkConnected，不弹联网提示。
---@param plugin table Book 插件实例
---@param items table|nil KOReader 变更描述；完整数据从 annotation.annotations 读取，删除判据在 index_modified
function Session.onAnnotationsModified(plugin, items)
    if not Session._snapshot then return end
    local identity = Session._snapshot.identity
    require("reader.session.note").save(plugin.ui, identity, items, function(ok)
        if not ok then return end
        local source = identity and identity.source
        if not source or not source.syncNotesAsync then return end
        if not require("ui/network/manager"):isConnected() then return end
        source:syncNotesAsync({ identity = identity, dirty_only = true }, function() end)
    end)
end

--- 休眠前：结清计时并同步当前进度和注解；会话继续保留。
---@param plugin table Book 插件实例
function Session.onSuspend(plugin)
    if not plugin.ui.document then return end
    local span = require("utils.perf").begin("reader.suspend")
    if Session._snapshot then
        require("reader.prefs").captureAndSave(plugin.ui, Session._snapshot.identity)
    end
    span:lap("prefs")
    syncReading(plugin, span)
    span:finish(Session.SLOW_READY_MS)
end

--- 唤醒后恢复当前阅读会话的统计计时，并通知属主源（休眠时停掉的定时任务在这里重启）。
---@param plugin table Book 插件实例
function Session.onResume(plugin)
    if not plugin.ui.document then
        return
    end
    -- KOReader 在唤醒时可能重新应用 ReaderFooter/status_line 设置。
    -- 月读的用户偏好是持久状态，恢复阅读时必须再次收敛原生栏状态。
    require("utils.extension").emit("reader.preferences", plugin.ui)
    -- screensaver 关 widget 后若不刷，eInk 上会留白；无 screensaver widget 的路径
    -- （disable / no_cover）也不会走 Kindle 的 setDirty("all","full")。
    require("ui/uimanager"):setDirty(plugin.ui.dialog or "all", "full")
    local session = Session._snapshot
    if not session then return end
    require("reader.session.stats").start(session)
    local source = session.identity.source
    if source then
        source:onEvent("reading_resumed", {
            identity = session.identity,
            position = require("reader.session.progress").position(session),
        })
    end
    ChapterMode.refreshTocIfNeeded(session)
end

--- 联网后补试当前章节书的目录；离线开书不会消耗联网节流。
---@param plugin table
function Session.onNetworkConnected(plugin)
    if not plugin.ui.document then return end
    ChapterMode.refreshTocIfNeeded(Session._snapshot)
end

--- 从目录或其他阅读 UI 切换到指定章节；只有连续章节会话能切，整书返回 false。
---@param idx integer 目标章节序号
---@param opts { within: number|nil, direction: "prev"|"next"|nil, xpointer: string|nil }|nil
---@return boolean started
function Session.gotoChapter(idx, opts)
    return ChapterMode.gotoChapter(Session._snapshot, idx, opts)
end

--- 重新下载当前章（只清本章缓存）；只有连续章节会话可用。
---@return boolean started
function Session.reloadChapter()
    return ChapterMode.reloadChapter(Session._snapshot)
end

--- 手动强制刷新目录；只有连续章节会话可用，绕过开书节流。
---@return boolean started
function Session.refreshToc()
    return ChapterMode.refreshToc(Session._snapshot)
end

--- 手动重新生成整书自动目录，忽略已扫描标记；连续章节会话不可用。
---@return boolean started
function Session.autoToc()
    return require("reader.session.auto_toc").rerun(Session._snapshot)
end

return Session
