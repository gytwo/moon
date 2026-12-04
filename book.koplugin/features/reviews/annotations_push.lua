--[[--
本地整本书的标注上报到关联书源。

本地书打开的是一整本 EPUB，标注的 pos0/pos1 是 EPUB 里的坐标；章会话打开的
是一章 HTML，坐标也在那份 HTML 里。两边的差别只在「坐标属于哪份文档」，
对齐方式是一样的：

    wire = 来源章节原文（服务端那份，决定 range 的字符基数）
    flow = 本地这一章的 HTML（pos0/pos1 所属的坐标系）
    toWireRange(wire, flow, 引文, pos0, pos1) → range

数据取自 notes 表里这本书的快照（chapter_idx = 0）。那份快照就是阅读器侧
.sdr 的镜像，删除判据也已经在里面：saveNotes 每次用上一份快照和当前标注对比，
条目消失就补一条 wr_deleted 墓碑。直接读它，删除才能跟着同步出去。

来源的 pushNotesAsync 一次只处理一章（chapterUid 和 range 都绑在单章上，
那是云端按章下发的结构决定的），所以这里按章分组、逐章调用。
它只从章节缓存路径读 local_html，本地书没有那份文件：把从 EPUB 取到的
章节 HTML 临时写到那个位置，推完立刻删掉，既不动来源插件，也不在图库里
留下本地书的东西。

@module koplugin.book.features.reviews.annotations_push
--]]

local logger = require("utils.log")
local _ = require("gettext")

local AnnotationsPush = {}

--- 本书的标注快照（chapter_idx = 0：整本文件）。
---@param source_id string 本地书来源 id
---@param stable_id string 本地书 id
---@return table[]
local function snapshot(source_id, stable_id)
    local Normalize = require("book.note.normalize")
    local row = require("book.note_db").get(source_id, stable_id, 0)
    if not row then return {} end
    return Normalize.decode(row.payload) or {}
end

--- 快照编码成 payload 存进 pushed_payload，下次拿来对比。
---@param items table[]
---@return string
local function encode(items)
    local ok, payload = pcall(require("json").encode, items)
    return (ok and type(payload) == "string") and payload or "[]"
end

--- 一条标注的比对键。墓碑没有 page（contentKey 给不出），用源侧坐标自己拼。
---@param item table
---@return string|nil
local function itemKey(item)
    local Normalize = require("book.note.normalize")
    local key = Normalize.contentKey(item)
    if key then return key end
    local range = item.wr_range
    if type(range) ~= "string" or range == "" then return nil end
    return table.concat({
        tostring(item.chapter or ""), range,
        tostring(item.text or ""), tostring(item.note or ""),
        item.wr_deleted and "D" or "",
    }, "\31")
end

--- 和上次推送成功的快照比，挑出有变化的章。
--- 新增、内容改动、删除墓碑都算变化；没动过的章不必再去问云端。
---@param items table[] 当前整本快照
---@param pushed table[]|nil 上次推送时的快照
---@param link ReviewLink
---@param norm fun(title: string): string
---@return table<string, table[]> grouped 章 uid → 有变化的标注
---@return integer changed 有变化的章数
local function groupChanged(items, pushed, link, norm)
    local map = link.chapter_map or {}
    -- 上次推送时各条的状态：键 → 内容摘要，用来判断「这一条变了没有」。
    local before = {}
    for _idx, item in ipairs(pushed or {}) do
        local key = itemKey(item)
        if key then before[key] = true end
    end
    local grouped, tombstones = {}, {}
    local seen = {}
    for _idx, item in ipairs(items) do
        local key = itemKey(item)
        if key then seen[key] = true end
        local changed = not (key and before[key])
        if item.wr_deleted or item.wr_delete_review then
            -- 墓碑每次都要发（云端删掉才算数），但只发这次新出现的那些。
            if changed then
                local title = tostring(item.chapter or "")
                local uid = title ~= "" and map[norm(title)] or nil
                if uid and uid ~= "" then
                    tombstones[#tombstones + 1] = item
                    grouped[uid] = grouped[uid] or {}
                    table.insert(grouped[uid], item)
                end
            end
        elseif changed then
            local text = item.text
            if type(text) == "string" and text ~= "" and type(item.pos0) == "string" then
                local title = tostring(item.chapter or "")
                local uid = title ~= "" and map[norm(title)] or nil
                if uid then
                    grouped[uid] = grouped[uid] or {}
                    table.insert(grouped[uid], item)
                end
            end
        end
    end
    -- 上次推送过、这次没了的（内容里已找不到这条键）：那一条的章也要重推。
    for _idx, item in ipairs(pushed or {}) do
        local key = itemKey(item)
        if key and not seen[key] then
            local title = tostring(item.chapter or "")
            local uid = title ~= "" and map[norm(title)] or nil
            if uid then grouped[uid] = grouped[uid] or {} end
        end
    end
    local changed_count = 0
    for _uid in pairs(grouped) do changed_count = changed_count + 1 end
    return grouped, tombstones, changed_count
end

--- 临时把本地章节 HTML 写到来源期望的位置，推完由调用方删除。
---@param source_id string
---@param stable_id string 来源侧书目 id
---@param chapter_idx integer 来源侧章号
---@param html string
---@return string|nil path 写入成功返回路径，失败 nil
local function placeChapterHtml(source_id, stable_id, chapter_idx, html)
    local Paths = require("utils.paths")
    local path = Paths.chapterPath(stable_id, chapter_idx, source_id)
    local dir = path:match("^(.+)/[^/]+$")
    if dir then Paths.ensureDir(dir) end
    local f = io.open(path .. ".part", "wb")
    if not f then return nil end
    local ok = f:write(html)
    local closed = f:close()
    if not ok or not closed then
        os.remove(path .. ".part")
        return nil
    end
    if not os.rename(path .. ".part", path) then
        os.remove(path .. ".part")
        return nil
    end
    return path
end

--- 逐章上报：每章取来源目录序号 → 写临时章节 HTML → pushNotesAsync → 删临时文件。
--- 只推和上次成功上报相比有变化的章：没有变化就不发请求。
---@param opts {
---   owner: table 关联来源,
---   link: ReviewLink,
---   source_id: string 本地书来源 id,
---   stable_id: string 本地书 id,
---   chapter_html: fun(pos0: string): string|nil 取该标注所属章节的 HTML,
---   norm: fun(title: string): string,
---   done: fun(ok: boolean, pushed: integer, err: string|nil),
--- }
---@return { cancel: fun() }|nil
function AnnotationsPush.run(opts)
    local owner, link, done = opts.owner, opts.link, opts.done
    if type(owner.pushNotesAsync) ~= "function" then
        done(false, 0, "unsupported")
        return nil
    end

    local NoteDB = require("book.note_db")
    local Normalize = require("book.note.normalize")
    local items = snapshot(opts.source_id, opts.stable_id)
    -- 上次成功上报的快照；没有就是第一次，全部算变化。
    local pushed_payload = NoteDB.pushedPayload(opts.source_id, opts.stable_id)
    local pushed_items = pushed_payload and Normalize.decode(pushed_payload) or nil
    local grouped, changed = groupChanged(items, pushed_items, link, opts.norm)
    local chapters = {}
    for uid, list in pairs(grouped) do
        -- 只带非墓碑条目去推送：墓碑走来源的删除通道，这里先不发。
        local live = {}
        for _idx, item in ipairs(list) do
            if not (item.wr_deleted or item.wr_delete_review) then live[#live + 1] = item end
        end
        if #live > 0 then
            -- 用第一条的 DocFragment 定位本章 HTML。
            local html = opts.chapter_html(live[1].pos0)
            if html then chapters[#chapters + 1] = { uid = uid, items = live, html = html } end
        end
    end
    logger.info("book.reviews local notes push start", "chapters", #chapters,
        "changed", changed, "total", #items)
    if #chapters == 0 then
        -- 没有变化也要记账：把当前快照记为已推送，下次才有得比。
        NoteDB.setPushedPayload(opts.source_id, opts.stable_id, encode(items))
        done(true, 0)
        return nil
    end

    local cancelled, job = false, nil
    local sent, last_err = 0, nil
    local index = 1
    local placed_path

    --- 清掉临时写入的章节文件。
    local function cleanTemporary()
        if placed_path then
            os.remove(placed_path)
            placed_path = nil
        end
    end

    local function nextChapter()
        if cancelled then
            cleanTemporary()
            return
        end
        local chapter = chapters[index]
        index = index + 1
        if not chapter then
            cleanTemporary()
            if last_err == nil then
                -- 全部成功才记账：中途失败下轮还要重推这些章。
                NoteDB.setPushedPayload(opts.source_id, opts.stable_id, encode(items))
            end
            done(last_err == nil, sent, last_err)
            return
        end

        local function push(idx)
            if cancelled then
                cleanTemporary()
                return
            end
            placed_path = placeChapterHtml(owner.id, link.book_id, idx, chapter.html)
            if not placed_path then
                last_err = last_err or "cannot stage chapter html"
                nextChapter()
                return
            end
            -- 身份换成来源侧的：章号用来源目录里的序号，pos0/pos1 原样带过去。
            local remote = {
                source_id = owner.id,
                stable_id = link.book_id,
                chapter_idx = idx,
                source = owner,
            }
            local payload = {}
            for _i, item in ipairs(chapter.items) do
                payload[#payload + 1] = {
                    text = item.text,
                    pos0 = item.pos0,
                    pos1 = item.pos1,
                    note = item.note,
                    color = item.color,
                    drawer = item.drawer,
                    chapter_idx = idx,
                    -- 上次推送留下的源侧 id：有就说明云端已有，来源据此跳过重复新增。
                    wr_bookmark_id = item.wr_bookmark_id,
                    wr_review_id = item.wr_review_id,
                    wr_range = item.wr_range,
                }
            end
            job = owner:pushNotesAsync(remote, payload, function(ok, err)
                job = nil
                cleanTemporary()
                if cancelled then return end
                if not ok then
                    last_err = err or "notes push failed"
                    logger.warn("book.reviews local notes push failed", chapter.uid, last_err)
                else
                    sent = sent + #payload
                end
                nextChapter()
            end)
        end

        -- 来源目录里的章序号：uid 反查不到就先拉目录。
        local list = require("source.toc").read(owner.id, link.book_id) or {}
        for i, entry in ipairs(list) do
            if tostring(entry.uid or "") == chapter.uid then push(i); return end
        end
        job = owner:loadTocAsync({ source_id = owner.id, stable_id = link.book_id }, function(toc)
            job = nil
            if cancelled then cleanTemporary(); return end
            if type(toc) ~= "table" then
                last_err = last_err or "no toc"
                nextChapter()
                return
            end
            for i, entry in ipairs(toc) do
                if tostring(entry.uid or "") == chapter.uid then push(i); return end
            end
            last_err = last_err or "chapter not in toc"
            nextChapter()
        end)
    end

    nextChapter()
    return { cancel = function()
        cancelled = true
        if job and job.cancel then job:cancel() end
        cleanTemporary()
    end }
end

return AnnotationsPush
