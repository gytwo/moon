--[[--
图书馆工具条的两个下拉：排序、筛选（阅读状态 / 已下载 / 软删除，混合源时加数据源）。
主题 List 居中面板贴着按钮弹出（带遮罩、点外面关），当前项画单选圈，点选即关窗回调新值。
分类 / 系列 / 作者归顶部分组页签，不在这里。

  [最近阅读 ▾]          [全部 ▾]
  +-------------+       +----------------+
  | ( ) 最近添加 |       | (•) 全部        |
  | (•) 最近阅读 |       | ( ) 未读（210） |
  | ( ) 书名     |       | …              |
  +-------------+       | ▣ 微信读书（3） |
                        +----------------+

@module koplugin.book.desktop.pages.library.filter
--]]

require("l10n").apply()

local List = require("ui.themes.widgets.list")
local Theme = require("ui.themes")
local _ = require("gettext")
local T = require("ffi/util").template

local Filter = {}

-- 下拉内容宽（逻辑像素）：够放「最近阅读」「已下载（9999）」与数据源名。
local MENU_W = 220

--- 排序项，顺序即菜单顺序；id 即持久化的 library_sort。
---@return { id: string, text: string }[]
function Filter.sorts()
    return {
        { id = "recent_added", text = _("最近添加") },
        { id = "recent_read", text = _("最近阅读") },
        { id = "title", text = _("书名") },
        { id = "author", text = _("作者") },
    }
end

--- 阅读状态项：互斥单选，各项同时决定 read_status / downloaded / hidden 三个字段。
---@return { id: string, text: string, read_status: string|nil, downloaded: boolean|nil, hidden: boolean|nil }[]
function Filter.statuses()
    return {
        { id = "all", text = _("全部") },
        { id = "unread", text = _("未读"), read_status = "unread" },
        { id = "read", text = _("已读"), read_status = "read" },
        { id = "downloaded", text = _("已下载"), downloaded = true },
        { id = "hidden", text = _("软删除"), hidden = true },
    }
end

--- 筛选条件对应的状态项。
---@param filter table
---@return table
function Filter.status(filter)
    local list = Filter.statuses()
    for _idx, s in ipairs(list) do
        if s.read_status == filter.read_status and s.downloaded == filter.downloaded
            and s.hidden == filter.hidden then return s end
    end
    return list[1]
end

--- 排序 id 对应的文案。
---@param id string
---@return string
function Filter.sortText(id)
    for _idx, s in ipairs(Filter.sorts()) do
        if s.id == id then return s.text end
    end
    return Filter.sorts()[1].text
end

local function copy(src)
    local out = {}
    for k, v in pairs(src) do
        -- category / series 是多选数组，必须复制一份，否则各次回调共用同一张表。
        if type(v) == "table" then
            local dup = {}
            for i, item in ipairs(v) do dup[i] = item end
            out[k] = dup
        else
            out[k] = v
        end
    end
    return out
end

local function show(anchor, items)
    local list = List:new{ centered = true, anchor = anchor, inner_width = Theme.px(MENU_W), items = items }
    list:show()
    return list
end

--- 多选下拉（系列 / 标签共用）：勾选即回调刷新，不关窗。
--- 「全部」= 清空选择；「无标签 / 无系列」和具体值互斥。
--- multi=true 时 List 会把点击换成翻转 item.checked 并回调 on_toggle，不关窗。
---@param anchor table
---@param title string 「全部系列」/「全部标签」
---@param empty_text string 「无系列（N）」/「无标签（N）」
---@param field "series"|"category" 数组字段名
---@param flag "unseries"|"uncategorized" 空桶标记字段名
---@param rows table[] countsBy 结果
---@param filter table 当前筛选条件
---@param on_pick fun(filter: table)
---@return table list
local function openMulti(anchor, title, empty_text, field, flag, rows, filter, on_pick)
    -- on_pick 会把 self.filter 换成新表，闭包里的 filter 却是打开菜单那一刻的旧表。
    -- 不用这个可变变量跟上的话，第二次点击还按第一次的状态推算，勾选就和实际
    -- 筛选对不上了（取消一个却把另一个勾上）。
    local state = filter
    local chosen = {}
    for _idx, v in ipairs(state[field] or {}) do chosen[v] = true end
    local items = {
        -- 全部：字面意思，清空所有选择。
        {
            text = title,
            checked = next(chosen) == nil and not state[flag],
            value = "__all__",
        },
    }
    for _idx, row in ipairs(rows or {}) do
        local value = row[field]
        if value == "" then
            items[#items + 1] = {
                text = T(empty_text, tonumber(row.count) or 0),
                checked = state[flag] == true,
                value = "__empty__",
            }
        else
            items[#items + 1] = {
                text = T(_("%1（%2）"), value, tonumber(row.count) or 0),
                checked = chosen[value] == true,
                value = value,
            }
        end
    end
    -- 先声明再赋：on_toggle 里要 refresh 自己（闭包捕获这个局部变量）。
    local list
    list = List:new{
        centered = true,
        anchor = anchor,
        inner_width = Theme.px(MENU_W),
        items = items,
        multi = true,
        on_toggle = function(value, _checked)
            local f = copy(state)
            if value == "__all__" then
                -- 「全部」就是字面意思：清空所有标签选择。
                f[field], f[flag] = nil, nil
            elseif value == "__empty__" then
                -- 「无标签 / 无系列」和具体值互斥：勾上它就把具体值清掉，再点取消。
                f[field], f[flag] = nil, not f[flag] or nil
            else
                -- 具体值：翻转自己的勾选，其余保持不变；勾上具体值即离开空桶。
                f[flag] = nil
                local arr = {}
                local hit = false
                for _i, v in ipairs(f[field] or {}) do
                    if v == value then
                        hit = true          -- 原来就有，这次取消掉
                    else
                        arr[#arr + 1] = v
                    end
                end
                if not hit then arr[#arr + 1] = value end
                f[field] = #arr > 0 and arr or nil
            end
            -- 先记下新状态，再按它刷新所有勾选，最后才回调（回调会重建页面）。
            state = f
            local sel = {}
            for _i, v in ipairs(f[field] or {}) do sel[v] = true end
            for _idx, item in ipairs(items) do
                local v = item.value
                if v == "__all__" then
                    item.checked = next(sel) == nil and not f[flag]
                elseif v == "__empty__" then
                    item.checked = f[flag] == true
                else
                    item.checked = sel[v] == true
                end
            end
            list:refresh()
            on_pick(f)
        end,
    }
    list:show()
    return list
end

--- 排序下拉。
---@param anchor table 按钮矩形
---@param current string 当前排序 id
---@param on_pick fun(sort: string)
---@return table list
function Filter.openSort(anchor, current, on_pick)
    local items = {}
    for i, s in ipairs(Filter.sorts()) do
        items[i] = { text = s.text, checked = s.id == current, callback = function() on_pick(s.id) end }
    end
    return show(anchor, items)
end

--- 筛选下拉：阅读状态单选；混合源时接着列数据源（带源图标），再点已选源取消。
---@param anchor table 按钮矩形
---@param data table filtersAsync 返回的 data
---@param filter table 当前筛选条件（不修改，回调拿副本）
---@param on_pick fun(filter: table)
---@return table list
function Filter.openStatus(anchor, data, filter, on_pick)
    local counts = { read = 0, unread = 0, downloaded = data.downloaded_count or 0, hidden = data.hidden_count or 0 }
    for _idx, row in ipairs(data.read_counts or {}) do
        counts[row.status] = tonumber(row.count) or 0
    end
    local current = Filter.status(filter).id
    local items = {}
    for _idx, s in ipairs(Filter.statuses()) do
        items[#items + 1] = {
            text = counts[s.id] and T(_("%1（%2）"), s.text, counts[s.id]) or s.text,
            checked = s.id == current,
            callback = function()
                local f = copy(filter)
                f.read_status, f.downloaded, f.hidden = s.read_status, s.downloaded, s.hidden
                on_pick(f)
            end,
        }
    end
    for _idx, row in ipairs(data.source_counts or {}) do
        local on = filter.source_id == row.source_id
        items[#items + 1] = {
            text = T(_("%1（%2）"), row.name, tonumber(row.count) or 0),
            icon = "source",
            checked = on,
            callback = function()
                local f = copy(filter)
                f.source_id = not on and row.source_id or nil
                on_pick(f)
            end,
        }
    end
    return show(anchor, items)
end

--- 系列下拉（多选）：全部 / 无系列 / 具体系列。勾选即回调，不关窗。
---@param anchor table 按钮矩形
---@param data table filtersAsync 返回的 data
---@param filter table 当前筛选条件（不修改，回调拿副本）
---@param on_pick fun(filter: table)
---@return table list
function Filter.openSeries(anchor, data, filter, on_pick)
    return openMulti(anchor, _("全部系列"), _("无系列（%1）"),
        "series", "unseries", data.series_counts, filter, on_pick)
end

--- 标签下拉（多选）：全部 / 无标签 / 具体标签。勾选即回调，不关窗。
---@param anchor table 按钮矩形
---@param data table filtersAsync 返回的 data
---@param filter table 当前筛选条件（不修改，回调拿副本）
---@param on_pick fun(filter: table)
---@return table list
function Filter.openTag(anchor, data, filter, on_pick)
    return openMulti(anchor, _("全部标签"), _("无标签（%1）"),
        "category", "uncategorized", data.tag_counts, filter, on_pick)
end

--- 作者下拉（多选）：全部 / 未知作者 / 具体作者。勾选即回调，不关窗。
---@param anchor table 按钮矩形
---@param data table filtersAsync 返回的 data
---@param filter table 当前筛选条件（不修改，回调拿副本）
---@param on_pick fun(filter: table)
---@return table list
function Filter.openAuthor(anchor, data, filter, on_pick)
    return openMulti(anchor, _("全部作者"), _("未知作者（%1）"),
        "author", "unauthor", data.author_counts, filter, on_pick)
end

return Filter
