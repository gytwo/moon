--[[--
本地整本书的标注上报到关联书源。

本地书打开的是一整本 EPUB，标注的 pos0/pos1 是 EPUB 里的坐标；
章会话打开的是一章 HTML，坐标也落在那份 HTML 里。两边的差别只在
「坐标属于哪份文档」，对齐方式一样：

    wire = 来源章节原文（服务端那份，决定 range 的字符基数）
    flow = 本地这一章的 HTML（pos0/pos1 所属的坐标系）
    toWireRange(wire, flow, 引文, pos0, pos1) → range

来源的 pushNotesAsync 只从章节缓存路径读 local_html，本地书没有那份文件。
这里把从 EPUB 取到的章节 HTML 临时写到那个位置，推完立刻删掉：
既不动来源插件，也不在图库里留下本地书的东西。
来源原文（position.json）由 pushNotesAsync 自己按需拉取并缓存。

@module koplugin.book.features.reviews.annotations_push
--]]

local logger = require("utils.log")
local _ = require("gettext")

local AnnotationsPush = {}

--- 把本地标注按来源章节分组。
--- 只有标出文字的条目能上传：纯书签没有引文，来源不接受。
---@param items table[] KOReader 标注数组
---@param link ReviewLink
---@param norm fun(title: string): string
---@return table<string, table[]>, integer skipped 章 uid → 该章标注, 跳过的条数
local function groupByChapter(items, link, norm)
    local map = link.chapter_map or {}
    local out, skipped = {}, 0
    for _idx, item in ipairs(items) do
        local text = item.text
        local pos0 = item.pos0
        if type(text) == "string" and text ~= "" and type(pos0) == "string" then
            local title = tostring(item.chapter or "")
            local uid = title ~= "" and map[norm(title)] or nil
            if uid and uid ~= "" then
                out[uid] = out[uid] or {}
                table.insert(out[uid], item)
            else
                skipped = skipped + 1
            end
        else
            skipped = skipped + 1
        end
    end
    return out, skipped
end

--- 临时把本地章节 HTML 写到来源期望的位置，推完由调用方删除。
---@param source_id string
---@param stable_id string 来源侧书目 id
---@param chapter_idx integer 来源侧章号
---@param html string
---@return string|nil path 写入成功返回路径，失败 nil
local function placeChapterHtml(source_id, stable_id, chapter_idx, html)
    local path = require("utils.paths").chapterPath(stable_id, chapter_idx, source_id)
    local dir = path:match("^(.+)/[^/]+$")
    if dir then require("utils.paths").ensureDir(dir) end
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
---@param opts {
---   owner: table 关联来源,
---   link: ReviewLink,
---   items: table[] KOReader 标注数组（关书前同步取好的快照）,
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

    local grouped, skipped = groupByChapter(opts.items, link, opts.norm)
    local chapters = {}
    for uid, list in pairs(grouped) do
        -- 用第一条的 DocFragment 定位本章 HTML。
        local html = opts.chapter_html(list[1].pos0)
        if html then chapters[#chapters + 1] = { uid = uid, items = list, html = html } end
    end
    logger.info("book.reviews local notes push start", "chapters", #chapters, "skipped", skipped)
    if #chapters == 0 then
        done(true, 0)
        return nil
    end

    local cancelled, job = false, nil
    local pushed_items, last_err = 0, nil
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
            done(last_err == nil, pushed_items, last_err)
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
                    pushed_items = pushed_items + #payload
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
