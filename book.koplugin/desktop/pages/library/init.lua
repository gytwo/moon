--[[--
图书馆：分组页签 + 工具条 + 封面网格 / 列表 / 分组列表 + 分页。

布局：
  +-----------------------------------------------+
  |   书籍   |   作者   |   系列   |   分类        |
  | 467 本书     [排序▾] [全部▾] [☰] [⌕] [↻]      |
  | +----+ +----+ +----+ +----+                   |   网格（默认）
  | |封面| |封面| |封面| |封面|                   |   或列表：一行一本（rows.lua）
  | |书名| |书名| |书名| |书名|                   |
  | +----+ +----+ +----+ +----+                   |
  | [<]              N / M                   [>]  |
  +-----------------------------------------------+

作者 / 系列 / 分类页签先列分组（空桶排最后）。默认名称行，合集文件夹由工具条打开，落盘 desktop.library_group_view。
点进去是该组的书，工具条左侧换成「上级 + 组名」。
分组只在内存里，书籍视图（网格 / 列表）落盘 desktop.library_view。
书城复用 build（网格 + 搜索/清除/上级工具条）与 gridMetrics，不带页签。

@module koplugin.book.ui.library
--]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local CoverCell = require("ui.widgets.cover")
local Filter = require("desktop.pages.library.filter")
local Rows = require("desktop.pages.library.rows")
local Theme = require("ui.themes")
local Box = require("ui.themes.widgets.box")
local Button = require("ui.themes.widgets.button")
local Input = require("ui.themes.widgets.input")
local Pager = require("ui.themes.widgets.pager")
local WindowInput = require("ui.input")
local Tap = require("ui.themes.widgets.tap")
local Text = require("ui.themes.widgets.text")
local MoonSettings = require("utils.settings")
local _ = require("gettext")
local T = require("ffi/util").template

-- 列表书行的目标高度（逻辑像素）：768×1024 一页约 6 行。
local LIST_ROW_H = 120

--- 选择模式直接借用 KOReader 原生的那一套：FileManager.selected_files 非 nil 即处于
--- 选择模式，键是文件的绝对路径。好处是云端书库这类插件执行完批量操作会自己
--- onToggleSelectMode 退出，手势里也能直接切进来，不用月读再维护一份状态。
---
--- 原生那个函数不发任何事件，所以这里 hook 一次：不管谁调的（月读按钮、别的插件、
--- 手势），切换后都让书库重画一次，图标和勾选状态立刻跟上。
local function hookSelectMode()
    local FM = require("apps/filemanager/filemanager")
    if not FM or FM._book_select_hooked then return end
    local orig = FM.onToggleSelectMode
    if type(orig) ~= "function" then return end
    -- 标记放在确认 orig 可用之后再设，否则一次失败就永久挂不上。
    FM._book_select_hooked = true
    FM.onToggleSelectMode = function(self, ...)
        local ok = orig(self, ...)
        -- 通知当前打开的月读桌面重画内容区。
        local UIManager = require("ui/uimanager")
        UIManager:nextTick(function()
            local stack = UIManager._window_stack or {}
            for _idx, w in ipairs(stack) do
                local d = w.widget
                if type(d) == "table" and d.book_window and not d.closed then
                    d:updateView("content")
                    break
                end
            end
        end)
        return ok
    end
end

--- 让底下的 FM 真正切到月读当前浏览的目录。
--- FM 平时停在 ko-empty（启动时不列整个书库的优化），它自己的 item_table 是空的，
--- KOReader 的 Plus 菜单里「新建文件夹 / 选择文件夹内所有文件 / 粘贴」全按这套走，
--- 所以只改 file_chooser.path 没用，得让 item_table 也对应上。
--- 不用 fm:showFiles：那会把文件管理器整个重画并顶到月读桌面前面（表现为直接退出桌面）。
--- genItemTableFromPath 只生成列表数据，不碰界面。
---@param dir string
---@return boolean ok
local function syncFileManagerTo(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    local chooser = fm and fm.file_chooser
    if not chooser then return false end
    if chooser.path == dir and chooser.item_table and #chooser.item_table > 0 then
        return true
    end
    if type(chooser.genItemTableFromPath) ~= "function" then
        chooser.path = dir
        return false
    end
    local ok, table_new = pcall(chooser.genItemTableFromPath, chooser, dir)
    if not ok or type(table_new) ~= "table" then
        require("utils.log").warn("book.sync fm failed", table_new)
        chooser.path = dir
        return false
    end
    chooser.path = dir
    chooser.item_table = table_new
    return true
end

--- 记下当前打开的书库实例：hook 里要用它的当前目录。
local active_library

--- hook FileManager.onShowPlusMenu：每次弹批量菜单前先把 FM 切到月读当前浏览的目录。
--- Plus 菜单里「新建文件夹 / 选择文件夹内所有文件 / 粘贴」全按 file_chooser.path
--- 和它自己的 item_table 走，而 FM 平时停在 ko-empty，不切过去这些操作就落在空目录上。
--- hook 在函数本身而不是调用点：长按空白处、书格子、KOReader 自己的入口都经过它。
local function hookPlusMenu()
    local FM = require("apps/filemanager/filemanager")
    if not FM or FM._book_plus_menu_hooked then return end
    local orig = FM.onShowPlusMenu
    if type(orig) ~= "function" then return end
    FM._book_plus_menu_hooked = true
    FM.onShowPlusMenu = function(self, ...)
        local lib = active_library
        if lib and not lib.desktop.closed and lib.group == "folder" then
            syncFileManagerTo(lib:currentDir())
        end
        return orig(self, ...)
    end
end

--- 弹 KOReader 原生的批量（Plus）菜单。
---@param library table 书库实例（要知道当前目录）
local function showPlusMenu(library)
    active_library = library
    hookPlusMenu()
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    if not (fm and fm.onShowPlusMenu) then return end
    fm:onShowPlusMenu()
end

---@return table|nil selected_files
local function selectionState()
    local FM = package.loaded["apps/filemanager/filemanager"]
    local fm = FM and FM.instance
    return fm and fm.selected_files or nil
end

--- 是否处于选择模式。
---@return boolean
local function inSelectMode()
    return selectionState() ~= nil
end

--- 这本书能不能参与选择：只有带真实本地文件路径的书才有意义（云端书库那三个
--- 批量动作吃的就是文件路径）。在线书 / WebDAV 远端书直接排除。
---@param book table
---@return string|nil path
local function selectablePath(book)
    if book.is_folder then return nil end
    if book.source_id ~= "local" then return nil end
    local path = book.path
    if type(path) ~= "string" or path == "" then return nil end
    if require("source.local.client").isRemote(path) then return nil end
    return path
end

--- 切换一本书的选中状态。只动原生的 selected_files，月读自己不留状态。
---@param path string
local function toggleSelection(path)
    local FM = require("apps/filemanager/filemanager")
    local fm = FM and FM.instance
    local sel = fm and fm.selected_files
    if not sel then return end
    sel[path] = not sel[path] and true or nil
end

--- 选择模式下重画书库。
--- 封面遮罩自己会每帧查当前选中状态，所以这里只要让界面重绘一遍（不动 widget 树、
--- 不重新查库），勾选就跟着变，不会闪；只刷内容区，顶栏和底栏不动。
---@param library table
local function redrawForSelection(library)
    local desktop = library.desktop
    if not desktop or desktop.closed then return end
    local top_h = require("ui.themes.widgets.titlebar").height()
    local bottom_h = require("ui.themes.widgets.tabbar").height()
    UIManager:setDirty(desktop, "ui", Geom:new{
        x = 0, y = top_h, w = desktop.dimen.w, h = desktop.dimen.h - top_h - bottom_h,
    })
end

---@class BookLibrary
---@field desktop BookDesktop
---@field filter table
---@field sort string
---@field view "grid"|"list"
---@field group string 当前分组页签 id
---@field group_view "folder"|"rows" 分组是合集文件夹还是名称行
---@field dir string|nil 文件夹页签当前目录，nil 为书库根目录
---@field groups { rows: { value: string, count: integer }[], err: string|nil }|nil 当前页签的分组缓存
---@field group_page number
---@field page number
---@field page_size number
---@field total number
---@field state table|nil
---@field fetch_cancel CancelHandle|nil
---@field random_cancel CancelHandle|nil 随机一本的在飞查询
---@field filter_cancel CancelHandle|nil
---@field _opening_cover table|nil
---@field _opening_bar table|nil
---@field _open_token table|nil
---@field _verify_job table|nil 下载标记后台校验任务
local Library = {}
Library.__index = Library

--- 分组页签：key/flag 是筛选字段（组名 / 空桶），column 是 books 的分组列（也是计数行的取值键）。
---@return table[]
local function groupTabs()
    return {
        { id = "books", text = _("书籍") },
        { id = "author", text = _("作者"), key = "author", flag = "unauthor",
            column = "authors", empty = _("未知作者") },
        { id = "series", text = _("系列"), key = "series", flag = "unseries",
            column = "series", empty = _("无系列") },
        { id = "category", text = _("分类"), key = "category", flag = "uncategorized",
            column = "category", empty = _("未分类") },
        { id = "folder", text = _("文件夹") },
    }
end

Library.tabOptions = groupTabs

--- 本地书库目录；没配置（纯 WebDAV）为空串。
---@return string
local function localRoot()
    return require("source.local.common").rootPath(MoonSettings.getSource("local"))
end

--- 当前可见的页签：按设置 ui.library_tabs 选（书籍恒有）；文件夹只在本地源且配了目录时有。
---@return table[]
function Library:visibleTabs()
    local chosen = {}
    for _idx, id in ipairs(MoonSettings.get("ui").library_tabs) do chosen[id] = true end
    local source = self.desktop.source
    local folder = source and source.id == "local" and localRoot() ~= ""
    local tabs = {}
    for _idx, g in ipairs(groupTabs()) do
        if (g.id == "books" or chosen[g.id]) and (g.id ~= "folder" or folder) then tabs[#tabs + 1] = g end
    end
    return tabs
end

--- 当前页签被设置或换源隐藏后，落到第一个可见页签（不触发查询，随后 updateView 会补拉）。
function Library:normalizeGroup()
    local tabs = self:visibleTabs()
    for _idx, g in ipairs(tabs) do
        if g.id == self.group then return end
    end
    -- 搜索结果显示在书籍页签，书籍页签恒在，不会走到这里。
    for _idx, g in ipairs(groupTabs()) do
        if g.key then self.filter[g.key], self.filter[g.flag] = nil, nil end
    end
    self.group, self.group_page, self.groups = tabs[1].id, 1, nil
    self.dir, self.page, self.state = nil, 1, nil
end

--- 文件夹视图当前所在目录（默认书库根目录）。
---@return string
function Library:currentDir()
    return self.dir or localRoot()
end

--- 进入文件夹；dir 为 nil 回根目录。
---@param dir string|nil
function Library:openDir(dir)
    self.dir = dir
    self:refetch()
end

--- 创建图书馆实例，独立持有筛选、分页和请求句柄。
---@param opts table
---@return BookLibrary
function Library:new(opts)
    local display = MoonSettings.get("desktop")
    opts.filter = opts.filter or {}
    opts.page = opts.page or 1
    opts.page_size = opts.page_size or 12
    opts.total = opts.total or 0
    opts.sort = opts.sort or (display.library_sort or "recent_added")
    opts.view = opts.view or (display.library_view == "list" and "list" or "grid")
    opts.group_view = opts.group_view or (display.library_group_view == "folder" and "folder" or "rows")
    opts.group = opts.group or "books"
    opts.group_page = opts.group_page or 1
    return setmetatable(opts, self)
end

--- 当前分组页签。
---@return table
function Library:currentGroup()
    for _idx, g in ipairs(groupTabs()) do
        if g.id == self.group then return g end
    end
    return groupTabs()[1]
end

--- 是否停在分组列表（分组页签且还没点进某一组）。
---@return boolean
function Library:inGroupList()
    local g = self:currentGroup()
    return g.key ~= nil and self.filter[g.key] == nil and not self.filter[g.flag]
end

--- 改设置项并落盘。
---@param key string
---@param value any
local function persist(key, value)
    local display = MoonSettings.get("desktop")
    display[key] = value
    MoonSettings.save("desktop", display)
end

--- 换书籍列表的条件后回第一页重拉。
function Library:refetch()
    self.page, self.state = 1, nil
    self.desktop:updateView("content")
end

--- 翻页条与滑动作用的页码：分组列表本地分页，书籍按查询分页。
---@return number
function Library:currentPage()
    return self:inGroupList() and self.group_page or self.page
end

--- 切换分组页签（点当前页签即回到它的首页）：丢掉所有分组下钻条件。
---@param id string
function Library:selectGroup(id)
    local left_folder = self.group == "folder" and id ~= "folder"
    for _idx, g in ipairs(groupTabs()) do
        if g.key then self.filter[g.key], self.filter[g.flag] = nil, nil end
    end
    self.group, self.group_page, self.groups, self.dir = id, 1, nil, nil
    -- 从文件夹页签切走时把底层 FM 也复位回书库根目录：它之前被同步到了刚浏览的那个
    -- 子目录，不还原的话别的页签上按目录操作（Plus 菜单里的新建 / 粘贴等）还会落在
    -- 那个文件夹里。
    if left_folder then syncFileManagerTo(localRoot()) end
    self:refetch()
end

--- 点进一组；空串是空桶。
---@param value string
function Library:openGroup(value)
    local g = self:currentGroup()
    if value == "" then
        self.filter[g.flag] = true
    else
        -- 作者 / 分类 / 系列都是多值字段（一本书可以有多个作者、多个分类或系列），
        -- 点进分组相当于只勾中这一项。
        self.filter[g.key] = { value }
    end
    self:refetch()
end

--- 把当前页各分组下的本地书路径一次性查出来，用于判断「整组是否被全选」。
--- 本地源走 book_terms（一本书可能属于多个组），所以按 kind 查全量再分桶。
---@param g table 当前分组页签
---@param rows table[] groupCountsAsync 的行
---@return table<string, string[]> value -> 本地路径数组
function Library:groupMemberPaths(g, rows)
    local out = {}
    local BookDB = require("book.books_db")
    local scope = require("book.catalog").libraryScope(self.desktop.source.id)
    local is_local = scope == "local"
        or (type(scope) == "table" and #scope == 1 and scope[1] == "local")
    if not is_local then
        -- 在线书没有本地路径，谈不上「被全选」。
        return out
    end
    local TermsDB = require("book.terms_db")
    local kind = (g.column == "authors") and "author" or g.column
    local DB = require("utils.db")
    local result, nrows = DB.query(
        "SELECT t.term, b.stable_id FROM book_terms t"
            .. " JOIN books b ON b.source_id=t.source_id AND b.stable_id=t.stable_id"
            .. " WHERE b.source_id='local' AND b.deleted=0 AND b.hidden=0"
            .. " AND t.kind=? AND b.stable_id<>'';", kind)
    for i = 1, nrows or 0 do
        local value = result[1][i]
        local stable_id = result[2][i]
        if type(value) == "string" and type(stable_id) == "string"
            and not require("source.local.client").isRemote(stable_id) then
            local list = out[value]
            if not list then list = {}; out[value] = list end
            list[#list + 1] = stable_id
        end
    end
    return out
end

--- 选择模式下长按分组：把这一组下的本地书全选中。
---@param g table 当前分组页签
---@param value string 分组值，空串是空桶
function Library:selectGroupMembers(g, value)
    if not inSelectMode() or not g.column then return end
    local BookDB = require("book.books_db")
    local scope = require("book.catalog").libraryScope(self.desktop.source.id)
    local members = BookDB.membersOf(g.column, scope, value)
    local sel_state = selectionState()
    if not sel_state then return end
    local n = 0
    for _idx, book in ipairs(members) do
        -- 只收本地真实文件：在线书没有路径，批量动作也用不上。
        if book.source_id == "local" and type(book.stable_id) == "string"
            and not require("source.local.client").isRemote(book.stable_id) then
            sel_state[book.stable_id] = true
            n = n + 1
        end
    end
    if n == 0 then
        require("ui.themes.widgets.toast"):new{ text = _("这一组没有可选的本地书"), timeout = 2 }:show()
        return
    end
    require("ui.themes.widgets.toast"):new{ text = T(_("已选中 %1 本"), n), timeout = 2 }:show()
    self.desktop:updateView("content")
end

--- 从一组退回分组列表（group_page 保留）。
function Library:closeGroup()
    local g = self:currentGroup()
    self.filter[g.key], self.filter[g.flag] = nil, nil
    self.state = nil
    self.desktop:updateView("content")
end

--- 返回键：分组下钻退回列表；文件夹非根退上级。根页返回 false 让桌面吞掉。
---@return boolean
function Library:onBack()
    local g = self:currentGroup()
    if g.key and not self:inGroupList() then
        self:closeGroup()
        return true
    end
    if g.id == "folder" then
        local root = localRoot()
        local dir = self:currentDir()
        if dir ~= root then
            local parent = dir:match("^(.*)/[^/]+$")
            self:openDir(parent and #parent > #root and parent or nil)
            return true
        end
    end
    return false
end

--- 合集文件夹 / 名称行互切，尽量停在原来第一组所在页。
function Library:toggleGroupView()
    local desktop = self.desktop
    local w, h = desktop.dimen.w, desktop:contentHeight()
    local old = self:groupLayout(w, h).page_size
    local first = (self.group_page - 1) * old
    self.group_view = self.group_view == "rows" and "folder" or "rows"
    persist("library_group_view", self.group_view)
    local per = self:groupLayout(w, h).page_size
    local n = #(self.groups and self.groups.rows or {})
    local pages = math.max(1, math.ceil(math.max(n, 1) / per))
    self.group_page = math.min(pages, math.floor(first / per) + 1)
    desktop:updateView("content")
end

--- 网格 / 列表互切，尽量停在原来第一本书所在页。
function Library:toggleView()
    local first = (self.page - 1) * self.page_size
    self.view = self.view == "list" and "grid" or "list"
    persist("library_view", self.view)
    self.page = math.floor(first / self:syncPageSize()) + 1
    self.state = nil
    self.desktop:updateView("content")
end

--- 取筛选计数；离开图书馆或换源后丢弃结果。
---@param done fun(data: table|nil, err: string|nil)
function Library:loadFilters(done)
    local desktop = self.desktop
    local source = desktop.source
    if not source then done(nil, _("当前数据源不可用")); return end
    if self.filter_cancel then self.filter_cancel:cancel() end
    self.filter_cancel = require("book.catalog").filtersAsync(source.id, function(res, err)
        self.filter_cancel = nil
        if desktop.closed or desktop.tab ~= "library" or desktop.source ~= source then return end
        done(res and res.data, res and nil or (err or _("加载失败")))
    end)
end

--- 排序下拉。
---@param anchor table
function Library:showSort(anchor)
    Filter.openSort(anchor, self.sort, function(sort)
        self.sort = sort
        persist("library_sort", sort)
        self:refetch()
    end)
end

--- 筛选下拉（阅读状态 / 已下载 / 数据源）。
---@param anchor table
function Library:showStatus(anchor)
    self:loadFilters(function(data, err)
        if not data then
            require("ui.themes.widgets.toast"):new{ text = err, timeout = 2 }:show()
            return
        end
        Filter.openStatus(anchor, data, self.filter, function(filter)
            self.filter = filter
            self:refetch()
        end)
    end)
end

--- 系列下拉。
---@param anchor table
function Library:showSeries(anchor)
    self:loadFilters(function(data, err)
        if not data then
            require("ui.themes.widgets.toast"):new{ text = err, timeout = 2 }:show()
            return
        end
        Filter.openSeries(anchor, data, self.filter, function(filter)
            self.filter = filter
            self:refetch()
        end)
    end)
end

--- 标签（分类）下拉。
---@param anchor table
function Library:showTag(anchor)
    self:loadFilters(function(data, err)
        if not data then
            require("ui.themes.widgets.toast"):new{ text = err, timeout = 2 }:show()
            return
        end
        Filter.openTag(anchor, data, self.filter, function(filter)
            self.filter = filter
            self:refetch()
        end)
    end)
end

--- 作者下拉。
---@param anchor table
function Library:showAuthor(anchor)
    self:loadFilters(function(data, err)
        if not data then
            require("ui.themes.widgets.toast"):new{ text = err, timeout = 2 }:show()
            return
        end
        Filter.openAuthor(anchor, data, self.filter, function(filter)
            self.filter = filter
            self:refetch()
        end)
    end)
end

--- 拉当前页签的分组计数；分组变少（删书、改元数据后返回）时页码夹回末页，不停在空页。
function Library:fetchGroups()
    local g = self:currentGroup()
    local desktop = self.desktop
    local source = desktop.source
    if not source then
        self.groups = { rows = {}, err = _("当前数据源不可用") }
        desktop:updateView("content")
        return
    end
    if self.filter_cancel then self.filter_cancel:cancel() end
    self.filter_cancel = require("book.catalog").groupCountsAsync(source.id, g.column, function(counts, err)
        self.filter_cancel = nil
        if desktop.closed or desktop.tab ~= "library" or desktop.source ~= source then return end
        local rows = {}
        for i, row in ipairs(counts or {}) do
            rows[i] = { value = row[g.column], count = row.count, books = row.books }
        end
        self.groups = { rows = rows, err = not counts and (err or _("加载失败")) or nil }
        self.group_page = math.min(self.group_page, self:pages())
        desktop:updateView("content")
    end, MoonSettings.get("ui").library_group_cover ~= false)
end

--- 应用书名搜索：搜索面向全部书籍，回到书籍页签。
---@param value string|nil 当前设置项的值
function Library:applySearch(value)
    self.filter = value and value ~= "" and { search = value } or {}
    self.group, self.groups = "books", nil
    self:refetch()
end

--- 工具条与翻页条的固定高度。
---@param t table
---@return number top_h, number bottom_h
local function barHeights(t)
    return Button.heightOf("small") + Theme.px(t.space.sm) * 2, Theme.px(t.control.height)
end

--- 分组页签条高度（含底线）。
---@return number
function Library.tabsHeight()
    local t = Theme.current()
    return Theme.px(t.control.height) + Theme.px(t.row.divider)
end

--- 按内容区尺寸算出网格容量；请求 page_size 必须与此一致。
---@param w number 可用宽度，单位像素
---@param h number 可用高度，单位像素
---@param head_h number|nil 工具条上方另占的高度（图书馆的分组页签），书城不传
---@param lib table|nil CoverCell.libraryConf()；书城不传
---@return table
function Library.gridMetrics(w, h, head_h, lib)
    local t = Theme.current()
    w = math.max(1, w)
    h = math.max(1, h)
    local pad = Theme.px(t.space.md)
    local top_h, bottom_h = barHeights(t)
    local grid_h = math.max(1, h - (head_h or 0) - top_h - bottom_h)
    local avail = math.max(1, w - pad * 2)
    local slot_w, cw, ch, cols, gap, row_gap, cell_h = CoverCell.denseCoverMetrics(avail, grid_h, {
        title_extra = lib and require("ui.widgets.book").captionExtra(lib.title, lib.author, lib.kobo)
            or require("ui.widgets.book").captionExtra(),
    })
    local rows = math.max(1, math.floor((grid_h + row_gap) / (cell_h + row_gap)))
    return {
        pad = pad,
        top_h = top_h,
        bottom_h = bottom_h,
        grid_h = grid_h,
        gap = gap,
        row_gap = row_gap,
        cols = cols,
        rows = rows,
        slot_w = slot_w,
        cw = cw,
        ch = ch,
        cell_h = cell_h,
        page_size = cols * rows,
    }
end

--- 作者 / 系列 / 分类的文件夹网格：和书籍网格同一套列数。组名画在卡片里，封面下不再留字。
---@param w number
---@param h number
---@return table
function Library.groupMetrics(w, h)
    return Library.gridMetrics(w, h, Library.tabsHeight(), { title = false })
end

--- 当前分组页的度量。名称行按分组行高分页，文件夹按网格。
---@param w number
---@param h number
---@return table
function Library:groupLayout(w, h)
    if self.group_view == "rows" then
        local m = Library.listMetrics(w, h)
        m.page_size = math.max(1, math.floor(m.grid_h / Rows.groupHeight()))
        return m
    end
    return Library.groupMetrics(w, h)
end

--- 列表度量：正文均分成书行。
---@param w number
---@param h number
---@return table
function Library.listMetrics(w, h)
    local t = Theme.current()
    local top_h, bottom_h = barHeights(t)
    local body_h = math.max(1, h - Library.tabsHeight() - top_h - bottom_h)
    local rows = math.max(1, math.floor(body_h / Theme.px(LIST_ROW_H)))
    return {
        pad = Theme.px(t.space.md),
        width = math.max(1, w),
        top_h = top_h,
        bottom_h = bottom_h,
        grid_h = body_h,
        rows = rows,
        row_h = math.floor(body_h / rows),
        page_size = rows,
    }
end

--- 当前视图的度量。
---@return table
function Library:metrics()
    local desktop = self.desktop
    local w, h = desktop.dimen.w, desktop:contentHeight()
    if self.view == "list" and self.group ~= "folder" then return Library.listMetrics(w, h) end
    return Library.gridMetrics(w, h, Library.tabsHeight(), CoverCell.libraryConf())
end

--- 某个目录下（含子目录）的全部本地书路径，给「整夹全选」用。
---@param dir string
---@return string[]
local function folderLocalPaths(dir)
    if type(dir) ~= "string" or dir == "" then return {} end
    local DB = require("utils.db")
    local prefix = dir .. "/"
    local result, nrows = DB.query(
        "SELECT stable_id FROM books WHERE source_id='local' AND deleted=0 AND hidden=0"
            .. " AND stable_id>=? AND stable_id<?;", prefix, prefix .. "\255")
    local out = {}
    for i = 1, nrows or 0 do
        local p = result[1][i]
        if type(p) == "string" and not require("source.local.client").isRemote(p) then
            out[#out + 1] = p
        end
    end
    return out
end

--- 按网格度量铺满一页封面格子（放不下的整行丢弃）。首页书架 / 最近阅读列表也用它。
---@param ctx table 构建上下文，提供尺寸、数据源和桌面宿主
---@param books table 按展示顺序排列的书籍列表
---@param m table 网格度量：rows / cols / pad / gap / row_gap / slot_w / cw / ch
---@param on_open fun(book: table, cover: table, cw: number, ch: number)
---@param show_status boolean|nil 是否显示书籍状态信息
---@param lib table|nil CoverCell.libraryConf()（title / author 即封面下是否显示书名 / 作者）；书城不传
---@return table
local function buildGrid(ctx, books, m, on_open, show_status, lib)
    -- 文件夹条目（文件夹视图里的子目录）走 Rows.folder：纸片叠层 + 方框 + 册数角标，
    -- 一眼能认出是目录。拿它当普通书渲染的话，封面是从夹内挑来的、标题又是目录名，
    -- 结果就是一本书配了个不相干的名字，认不出来。
    --
    -- 对齐：书籍卡片的封面下面还有书名 / 作者行，文件夹卡片只有封面那块。
    -- 同一个格子里上下居中会把它顶到「封面 + 标题」的正中间，看着歪。
    -- 下方补一块等高的空白，让两者的封面顶边齐平。高度直接取网格度量里
    -- cell_h - ch，就是 captionExtra 那份，不必重算。
    local caption_extra = math.max(0, (m.cell_h or m.ch) - m.ch)
    local grid = VerticalGroup:new{ align = "left" }
    local rows = math.min(m.rows, math.ceil(#books / m.cols))
    for r = 1, rows do
        if r > 1 then grid[#grid + 1] = VerticalSpan:new{ width = m.row_gap } end
        local row = HorizontalGroup:new{ HorizontalSpan:new{ width = m.pad } }
        for c = 1, m.cols do
            local book = books[(r - 1) * m.cols + c]
            if not book then break end
            if c > 1 then row[#row + 1] = HorizontalSpan:new{ width = m.gap } end
            if book.is_folder then
                -- 选择模式下长按文件夹 = 选中夹内全部本地书；整夹都被选中时压暗。
                local sel = inSelectMode() and selectionState() or nil
                local hold, dim = nil, false
                if sel and lib and lib.on_select then
                    local paths = folderLocalPaths(book.dir)
                    if #paths > 0 then
                        hold = function()
                            for _i, p in ipairs(paths) do sel[p] = true end
                            require("ui.themes.widgets.toast"):new{
                                text = T(_("已选中 %1 本"), #paths), timeout = 2 }:show()
                            lib.on_select()
                        end
                        dim = true
                        for _i, p in ipairs(paths) do
                            if not sel[p] then dim = false; break end
                        end
                    end
                end
                local card = Rows.folder(ctx, nil, book.title, book.count or 0,
                    m.slot_w, m.cw, m.ch, function() on_open(book, nil, m.cw, m.ch) end, hold, dim)
                if caption_extra > 0 then
                    -- 只补下方留白，不撑高卡片本身：封面顶边与书籍封面齐平。
                    row[#row + 1] = VerticalGroup:new{
                        align = "left",
                        card,
                        VerticalSpan:new{ width = caption_extra },
                    }
                else
                    row[#row + 1] = card
                end
            else
                -- 选择模式下：点一下就是勾选 / 取消，不走原来的打开逻辑。
                local sel_path = inSelectMode() and selectablePath(book) or nil
                local open_fn = on_open
                if sel_path then
                    open_fn = function()
                        toggleSelection(sel_path)
                        if lib and lib.on_select then lib.on_select() end
                    end
                elseif inSelectMode() then
                    -- 在线书 / 文件夹不参与选择，点了不响应，免得误开。
                    open_fn = function() end
                end
                -- 选择模式下所有可选中的格子都挂遮罩（选中与否由遮罩自己每帧查），
                -- 这样勾选时只要重画那一格，不用重建整页。
                local cell_lib = lib
                if lib and sel_path then
                    cell_lib = {}
                    for k, v in pairs(lib) do cell_lib[k] = v end
                    cell_lib.dim_path = sel_path
                    cell_lib.dim = false
                end
                local cell = CoverCell.build(
                    ctx, book, m.slot_w, m.cw, m.ch, open_fn, show_status,
                    cell_lib and cell_lib.title, cell_lib and cell_lib.author, cell_lib
                )
                row[#row + 1] = cell
            end
        end
        grid[#grid + 1] = row
    end
    return grid
end
Library.buildGrid = buildGrid

--- 一页合集文件夹。item 带 value / name / count，开了分组封面时还有 books。
---@param ctx table
---@param items table[]
---@param m table
---@param on_tap fun(value: string)
---@param on_hold fun(value: string)|nil 长按（选择模式下一键选中整组）
---@return table
local function buildFolders(ctx, items, m, on_tap, on_hold)
    local grid = VerticalGroup:new{ align = "left" }
    local rows = math.min(m.rows, math.ceil(#items / m.cols))
    for r = 1, rows do
        if r > 1 then grid[#grid + 1] = VerticalSpan:new{ width = m.row_gap } end
        local row = HorizontalGroup:new{ HorizontalSpan:new{ width = m.pad } }
        for c = 1, m.cols do
            local item = items[(r - 1) * m.cols + c]
            if not item then break end
            if c > 1 then row[#row + 1] = HorizontalSpan:new{ width = m.gap } end
            row[#row + 1] = Rows.folder(ctx, item.books, item.name, item.count, m.slot_w, m.cw, m.ch, function()
                on_tap(item.value)
            end, on_hold and function() on_hold(item.value) end or nil, item.all_selected == true)
        end
        grid[#grid + 1] = row
    end
    return grid
end

--- 正文空态：加载中 / 错误 / 空列表；sub 是副文案；action 是可选按钮（去登录等）。
---@param w number
---@param h number
---@param msg string
---@param sub string|nil
---@param action { text: string, callback: fun() }|nil
---@return table
local function emptyBody(w, h, msg, sub, action)
    local t = Theme.current()
    local width = w - Theme.px(t.space.md) * 2
    local body = Text.line("body", msg, { color = t.color.muted, width = width })
    local parts = { body }
    if type(sub) == "string" and sub ~= "" then
        parts[#parts + 1] = VerticalSpan:new{ width = Theme.px(t.space.xs) }
        parts[#parts + 1] = Text.line("caption", sub, { color = t.color.muted, width = width })
    end
    if action and action.text and action.callback then
        parts[#parts + 1] = VerticalSpan:new{ width = Theme.px(t.space.md) }
        parts[#parts + 1] = Button:new{ text = action.text, variant = "primary", size = "small",
            callback = action.callback }
    end
    local inner = body
    if #parts > 1 then
        inner = VerticalGroup:new{ align = "center" }
        for i = 1, #parts do inner[i] = parts[i] end
    end
    return CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        inner,
    }
end

--- 工具条：左侧控件靠左，右侧控件靠右，中间留白撑满。
--- 不能对拼好的 HorizontalGroup 调 getSize 再追加：它会缓存子件偏移，后追加的子件绘制时偏移是 nil。
---@param w number
---@param h number
---@param left table[]|fun(avail: number): table[] 函数形式：按右侧用掉后剩余的宽度构建
---@param right table[]|fun(compact: boolean): table[] 函数形式：放不下时以 compact=true 重建
--- 工具条：左侧控件靠左，右侧控件靠右，中间留白撑满。
--- 可用宽度固定成 [pad, w-pad]，和下面书本网格同一个 space.md，左右边界对齐。
--- 排不下时依次退让：先压间距，再按 level 逐级舍按钮，最后才接受溢出。
---@param w number
---@param h number
---@param left table[]|fun(level: number): table[] 函数形式按裁剪级别重建
---@param right table[]|fun(compact: boolean, level: number): table[] 函数形式同理
---@return table
local function toolbar(w, h, left, right)
    local t = Theme.current()
    local pad, gap0 = Theme.px(t.space.md), Theme.px(t.space.sm)
    local avail = math.max(1, w - pad * 2)
    local function width(list)
        local n = 0
        for _idx, child in ipairs(list) do n = n + child:getSize().w end
        return n
    end
    --- 按某一档组装，返回左右列表、内容总宽（含压过后的间距）和该档的间距。
    local function layout(level, compact)
        local r = type(right) == "function" and right(compact, level) or right
        local rw = width(r)
        -- 左组的自适应文字（下钻时的组名）需要知道右侧占掉多少。
        local l = type(left) == "function" and left(level, avail - rw - gap0) or left
        local lw = width(l)
        local sep = math.max(0, #l - 1) + math.max(0, #r - 1) + (((#l > 0) and (#r > 0)) and 1 or 0)
        local g = gap0
        if lw + rw + g * sep > avail and sep > 0 then
            -- 间距只是视觉留白，先压它；压到刚好放下，最低 1px。
            g = math.max(1, math.floor((avail - lw - rw) / sep))
        end
        return l, r, lw + rw + g * sep, g
    end
    -- 从全套开始逐级舍按钮：0 全套、1 没视图、2 没随机、3 没刷新、4 没状态筛选、5 没册数。
    -- 每档先试文字版再试图标版；到 5 还排不下就接受溢出，不再继续舍。
    local best
    for level = 0, 5 do
        for _, compact in ipairs({ false, true }) do
            local l, r, used, g = layout(level, compact)
            best = best or { l = l, r = r, used = used, gap = g }
            if used <= avail then
                best = { l = l, r = r, used = used, gap = g }
                break
            end
        end
        if best.used <= avail then break end
    end
    local bar = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = pad } }
    local used = 0
    local function put(list)
        for _idx, child in ipairs(list) do
            if used > 0 then
                bar[#bar + 1] = HorizontalSpan:new{ width = best.gap }
                used = used + best.gap
            end
            bar[#bar + 1] = child
            used = used + child:getSize().w
        end
    end
    put(best.l)
    local filler = HorizontalSpan:new{ width = 0 }
    bar[#bar + 1] = filler
    put(best.r)
    -- 下限 0：内容刚好占满时 filler 不能硬撑出 gap，否则 bar 比 w 宽，
    -- CenterContainer 会把它居中推到屏幕外，左侧就看不见了。
    filler.width = math.max(0, avail - used)
    bar[#bar + 1] = HorizontalSpan:new{ width = pad }
    return CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, bar }
end

--- 页面骨架：头部各行 + 正文（不足补空）+ 翻页条，整页正好是内容区尺寸。
---@param w number
---@param h number
---@param head table[]
---@param body table
---@param body_h number
---@param pager table Pager.widget 参数（width 由这里补）
---@return table
local function frame(w, h, head, body, body_h, pager, library)
    local group = VerticalGroup:new{ align = "left" }
    for _idx, widget in ipairs(head) do group[#group + 1] = widget end
    group[#group + 1] = body
    group[#group + 1] = VerticalSpan:new{ width = math.max(0, body_h - body:getSize().h) }
    pager.width = w
    group[#group + 1] = Pager.widget(pager)
    local box = Box:new{ style = { bg = Theme.current().color.page }, width = w, height = h, group }
    -- 空白处的长按由 Desktop:onHoldContent 处理（桌面层手势），这里不包 Tap：
    -- 试过在 Box 外套一层，长按落不到，Blank 区域的事件到不了那个 Tap。
    return box
end

--- 分组页签条：当前页签粗体加下划线。
---@param w number
---@param tabs table[]
---@param active string
---@param on_tab fun(id: string)
---@return table
local function tabStrip(w, tabs, active, on_tab)
    local t = Theme.current()
    local tab_w = math.floor(w / #tabs)
    local line = Theme.px(2)
    local text_h = Theme.px(t.control.height) - line
    local strip = HorizontalGroup:new{}
    for _idx, g in ipairs(tabs) do
        local on = g.id == active
        strip[#strip + 1] = Tap.wrap(VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ w = tab_w, h = text_h },
                Text.line("body", g.text, { bold = on, color = on and t.color.accent or t.color.muted }),
            },
            on and Box:new{
                style = { bg = t.color.accent },
                width = tab_w, height = line, keep_bg = true,
            } or VerticalSpan:new{ width = line },
        }, function() on_tab(g.id) end)
    end
    return VerticalGroup:new{
        align = "left",
        strip,
        LineWidget:new{
            background = Blitbuffer.Color8(t.color.rule),
            dimen = Geom:new{ w = w, h = Theme.px(t.row.divider) },
        },
    }
end

local MAX_CHIP_ROWS = 2

--- chip 分组排成至多两行（靠左）：分组依次接在当前行后；放不下就换行，
--- 最后一行放不下的分组只留放得下的前几项（选中项必在其中）+「更多 ▾」（点开列出全部），并给后面分组的「更多」留出位置。
---@param w number
---@param groups { title: string|nil, chips: { id: string, title: string }[], active: string|nil }[]
---@param on_pick fun(id: string)|nil
---@return table[][] rows 每行是 { widget, gap_before }[]
local function chipLayout(w, groups, on_pick)
    local t = Theme.current()
    local pad, gap = Theme.px(t.space.md), Theme.px(t.space.sm)
    local avail = w - pad * 2
    local built = {}
    for gi, group in ipairs(groups) do
        local g = { chips = {}, full = 0 }
        for i, chip in ipairs(group.chips) do
            g.chips[i] = Button:new{
                text = chip.title, size = "small", variant = chip.id == group.active and "primary" or "ghost",
                callback = function() on_pick(chip.id) end,
            }
            g.full = g.full + g.chips[i]:getSize().w + (i > 1 and gap or 0)
        end
        for i, chip in ipairs(group.chips) do
            if chip.id == group.active then g.active_idx = i end
        end
        local dropdown
        dropdown = Button:new{
            text = group.title or _("更多"), icon = "arrow_drop_down", trailing = true, size = "small", variant = "ghost",
            callback = function()
                local items = {}
                for i, chip in ipairs(group.chips) do
                    items[i] = { text = chip.title, checked = chip.id == group.active, callback = function() on_pick(chip.id) end }
                end
                require("ui.themes.widgets.list"):new{
                    centered = true, anchor = dropdown.dimen, inner_width = Theme.px(160), items = items,
                }:show()
            end,
        }
        g.dropdown = dropdown
        built[gi] = g
    end

    local sep = gap * 2
    if #built == 0 then return {} end
    local rows = { {} }
    local used = 0
    --- 当前行（from 已用）还能给第 gi 组的宽度；最后一行要扣掉后面各组「更多」的位置。
    local function room(gi, from)
        local left = avail - from - (from > 0 and sep or 0)
        if #rows == MAX_CHIP_ROWS then
            for k = gi + 1, #built do left = left - sep - built[k].dropdown:getSize().w end
        end
        return left
    end
    --- 只留放得下的前几项 + 「更多」；选中项挤掉最后一个可见项。
    local function collapse(g, space)
        local more = g.dropdown
        space = space - more:getSize().w - gap
        local fit, w = 0, 0
        for i, widget in ipairs(g.chips) do
            local nw = w + (i > 1 and gap or 0) + widget:getSize().w
            if nw > space then break end
            w, fit = nw, i
        end
        local shown = {}
        for i = 1, fit do shown[i] = g.chips[i] end
        local a = g.active_idx
        if a and a > fit then
            if fit > 0 then
                shown[fit] = g.chips[a]
            elseif g.chips[a]:getSize().w <= space then
                shown[1] = g.chips[a]
            end
        end
        shown[#shown + 1] = more
        return shown
    end
    for gi, g in ipairs(built) do
        if g.full > room(gi, used) and used > 0 and #rows < MAX_CHIP_ROWS then
            rows[#rows + 1] = {}
            used = 0
        end
        local space = room(gi, used)
        local items = g.full <= space and g.chips or collapse(g, space)
        local row = rows[#rows]
        for i, widget in ipairs(items) do
            local before = i > 1 and gap or (used > 0 and sep or 0)
            row[#row + 1] = { widget, before }
            used = used + before + widget:getSize().w
        end
    end
    return rows
end

--- chip 区总高度（行数随宽度变化，书城据此算网格容量）。
---@param w number
---@param groups table[]
---@return number
function Library.chipHeight(w, groups)
    local row_h = Button.heightOf("small") + Theme.px(Theme.current().space.sm)
    return #chipLayout(w, groups) * row_h
end

---@param w number
---@param groups table[]
---@param on_pick fun(id: string)
---@return table[] 每行一个靠左容器
local function chipRows(w, groups, on_pick)
    local pad = Theme.px(Theme.current().space.md)
    local row_h = Button.heightOf("small") + Theme.px(Theme.current().space.sm)
    local out = {}
    for _idx, items in ipairs(chipLayout(w, groups, on_pick)) do
        local row = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = pad } }
        for _idx2, item in ipairs(items) do
            if item[2] > 0 then row[#row + 1] = HorizontalSpan:new{ width = item[2] } end
            row[#row + 1] = item[1]
        end
        out[#out + 1] = LeftContainer:new{ dimen = Geom:new{ w = w, h = row_h }, row }
    end
    return out
end

--- 构建书城页（网格 + 上级/搜索 + 总数）；清空搜索框再搜即退出搜索。
---@param ctx table 构建上下文，提供尺寸、数据源和桌面宿主
---@param state table 当前页面的数据和分页状态
---@param opts table groups = { { chips, active }... } 工具条下的 chip 行（点选回调 on_chip(id)）；on_open 接管点击；on_back 出现「上级」；on_search；provider={text,on_pick(anchor)} 工具条左侧的切换按钮；backend={text,on_pick(anchor)} 搜索后端切换按钮（同样在左侧）；show_status=false 不画角标
---@return table
function Library:build(ctx, state, opts)
    local t = Theme.current()
    local w, h = ctx.width, ctx.height
    local groups = opts.groups or {}
    local m = Library.gridMetrics(w, h, Library.chipHeight(w, groups))
    local left = {}
    if opts.on_back then
        left[#left + 1] = Button:new{ icon = "arrow_back", text = _("上级"), size = "small", callback = opts.on_back }
    end
    if opts.provider then
        local pick
        pick = Button:new{
            text = opts.provider.text, icon = "arrow_drop_down", trailing = true, size = "small",
            callback = function() opts.provider.on_pick(pick.dimen) end,
        }
        left[#left + 1] = pick
    end
    -- 搜索/取数用哪个后端（书山 / 大灰狼）：档位少，一个按钮足够，
    -- 选完由调用方重建页面刷新文案，和上面的来源按钮同一个路子。
    if opts.backend then
        local pick
        pick = Button:new{
            text = opts.backend.text, icon = "arrow_drop_down", trailing = true, size = "small",
            callback = function() opts.backend.on_pick(pick.dimen) end,
        }
        left[#left + 1] = pick
    end
    if opts.on_search then
        left[#left + 1] = Button:new{ icon = "search", variant = "ghost", size = "small", callback = opts.on_search }
    end
    local count_label = opts.loading_more and _("加载中…") or opts.has_more and _("已加载%1，仍有更多") or _("共%1")
    local total = Text.line("caption", T(count_label, opts.total or 0), { color = t.color.muted })
    local books = state.books
    local body
    if books and #books > 0 then
        -- 书城页长按：弹的按钮和点进详情页看到的一致（加入书库 / 开始阅读 / 导出 EPUB）。
        local lib = opts.on_hold and { extra = { hold = function(book, _cover, _cw, _ch, dimen)
            opts.on_hold(book, dimen)
        end } } or nil
        body = buildGrid(ctx, books, m, opts.on_open, opts.show_status, lib)
    else
        body = emptyBody(w, m.grid_h, not books and _("加载中…") or state.err or opts.empty_text or _("没有书籍"),
            opts.empty_sub, opts.empty_action)
    end
    local head = { toolbar(w, m.top_h, left, { total }) }
    for _idx, row in ipairs(chipRows(w, groups, opts.on_chip)) do head[#head + 1] = row end
    return frame(w, h, head, body, m.grid_h, {
        page = opts.page or 1,
        pages = opts.pages or 1,
        cycle = not opts.has_more,
        keys = false,
        on_page = opts.on_page,
    })
end

--- 书架刷新按钮：单击增量，长按全量。
---@param library BookLibrary
---@return BookThemeButton
local function refreshButton(library)
    return Button:new{
        icon = "refresh", variant = "ghost", size = "small",
        callback = function() library:rescan(false) end,
        hold_callback = function() library:rescan(true) end,
    }
end

--- 选择模式开关：图标本身表示当前状态（勾选框），点击切进 / 切出。
---@param library table
---@return BookThemeButton
local function selectButton(library)
    local on = inSelectMode()
    return Button:new{
        icon = on and "check_box" or "check_box_outline_blank",
        variant = on and "primary" or "ghost", size = "small",
        callback = function()
            local FM = require("apps/filemanager/filemanager")
            local fm = FM and FM.instance
            if fm and fm.onToggleSelectMode then fm:onToggleSelectMode(false) end
            -- 图标要跟着换，必须重建这一页（工具条按当前状态现造）。不清 state，
            -- 所以不会重新查库；范围只到内容区。hookSelectMode 里那次 nextTick 重画
            -- 会跟着再来一次，但同一帧内只是重建一次页面，不会额外闪。
            library.desktop:updateView("content")
        end,
    }
end

--- 书籍视图的工具条右侧：排序、筛选、搜索、刷新，有筛选时重置收尾。
---@param compact boolean|nil 放不下文字时换成纯图标
---@param level number|nil 空间不足时的裁剪级别：>=3 去掉刷新，>=4 再去掉状态筛选
---@return table[]
function Library:bookTools(compact, level)
    level = level or 0
    -- 系列 / 标签 / 作者这三个筛选按钮由设置 ui.library_filters 决定开不开（默认全关），
    -- 开着的才进工具栏。当前分组页签同维度的那个自动隐藏：系列页签再按系列筛只是在
    -- 当前组里过滤自己。
    local f = self.filter
    local column = self:currentGroup().column
    local enabled = {}
    for _idx, id in ipairs(MoonSettings.get("ui").library_filters or {}) do enabled[id] = true end
    local sort_btn, status_btn
    if compact then
        sort_btn = Button:new{
            icon = "sort", variant = "ghost", size = "small",
            callback = function() self:showSort(sort_btn.dimen) end,
        }
        status_btn = Button:new{
            icon = "filter_list", variant = "ghost", size = "small",
            callback = function() self:showStatus(status_btn.dimen) end,
        }
    else
        sort_btn = Button:new{
            text = Filter.sortText(self.sort), icon = "arrow_drop_down", trailing = true, size = "small",
            callback = function() self:showSort(sort_btn.dimen) end,
        }
        status_btn = Button:new{
            text = Filter.status(self.filter).text, icon = "arrow_drop_down", trailing = true, size = "small",
            callback = function() self:showStatus(status_btn.dimen) end,
        }
    end
    -- 三个可配置的筛选：id 对应 ui.library_filters 里的项，column 是它对应的分组页签。
    -- 顺序跟分组页签一致：作者、系列、标签。
    local filter_specs = {
        { id = "author", column = "authors", icon = "person", text = _("作者"),
            on = f.author ~= nil or f.unauthor ~= nil,
            open = function(btn) self:showAuthor(btn.dimen) end },
        { id = "series", column = "series", icon = "collections_bookmark", text = _("系列"),
            on = f.series ~= nil or f.unseries ~= nil,
            open = function(btn) self:showSeries(btn.dimen) end },
        { id = "category", column = "category", icon = "tag", text = _("标签"),
            on = f.category ~= nil or f.uncategorized ~= nil,
            open = function(btn) self:showTag(btn.dimen) end },
    }
    local filter_btns = {}
    for _idx, spec in ipairs(filter_specs) do
        if enabled[spec.id] and column ~= spec.column then
            local btn
            if compact then
                btn = Button:new{
                    icon = spec.icon, variant = spec.on and "primary" or "ghost", size = "small",
                    callback = function() spec.open(btn) end,
                }
            else
                btn = Button:new{
                    text = spec.text, icon = "arrow_drop_down", trailing = true, size = "small",
                    variant = spec.on and "primary" or "ghost",
                    callback = function() spec.open(btn) end,
                }
            end
            filter_btns[#filter_btns + 1] = btn
        end
    end
    -- 右侧：排序 → 状态 → 各筛选 → 搜索 → 刷新，有筛选时重置收尾（对齐 v0.7.3）。
    -- 空间不够时按 level 依次舍掉：>=4 先没状态筛选，>=3 再没刷新。
    local tools = {}
    tools[#tools + 1] = sort_btn
    if level < 4 then tools[#tools + 1] = status_btn end
    for _idx, btn in ipairs(filter_btns) do tools[#tools + 1] = btn end
    tools[#tools + 1] = Button:new{ icon = "search", variant = "ghost", size = "small",
        callback = function() self:showSearch() end }
    if level < 3 then tools[#tools + 1] = refreshButton(self) end
    -- 有筛选才给「重置」：一键清掉状态 / 系列 / 标签 / 搜索等全部条件，回到全量列表。
    -- 它涵盖原来单独的「清除搜索」，所以那个按钮不再单列。
    if self:hasFilters() then
        tools[#tools + 1] = Button:new{
            icon = "reset_shutter_speed", variant = "ghost", size = "small",
            callback = function() self:resetFilters() end,
        }
    end
    return tools
end

--- 书籍视图工具条左侧的图标按钮：随机（按设置决定是否出现）、视图切换。
--- 放到左边是为了给右边的筛选项腾地方：四个下拉加搜索 / 刷新 / 重置在窄屏上会挤爆。
---@param level number|nil 空间不足时的裁剪级别：>=1 去掉视图，>=2 去掉随机
---@return table[]
function Library:viewTools(level)
    level = level or 0
    -- 挂钩原生切换函数（幂等）：别的插件或手势切选择模式时，月读跟着重画。
    hookSelectMode()
    local tools = {}
    -- 选择模式只对本地书有意义（批量动作吃的是本地文件路径），在线源 / 书城页不给这个按钮。
    local source = self.desktop.source
    if source and source.id == "local" then
        tools[#tools + 1] = selectButton(self)
    end
    if level < 2 and self.total > 0 and MoonSettings.get("ui").library_random then
        tools[#tools + 1] = Button:new{
            icon = "casino", variant = "ghost", size = "small",
            callback = function() self:openRandom() end,
        }
    end
    if level < 1 then
        tools[#tools + 1] = Button:new{
            icon = self.view == "list" and "grid_view" or "view_list", variant = "ghost", size = "small",
            callback = function() self:toggleView() end,
        }
    end
    return tools
end

--- 一键清空所有筛选（含搜索词），回到未筛选的全量列表。排序不动。
function Library:resetFilters()
    -- 逐个字段置 nil 保留表本身：别处可能持有同一个 filter 引用。
    for _idx, key in ipairs({ "search", "category", "uncategorized", "series", "unseries",
        "author", "unauthor", "read_status", "downloaded", "hidden", "source_id" }) do
        self.filter[key] = nil
    end
    self:refetch()
end

--- 是否还有任何筛选生效（决定要不要给「重置」按钮）。
---@return boolean
function Library:hasFilters()
    local f = self.filter
    return (f.search and f.search ~= "")
        or f.category ~= nil or f.uncategorized ~= nil
        or f.series ~= nil or f.unseries ~= nil
        or f.author ~= nil or f.unauthor ~= nil
        or f.read_status ~= nil or f.downloaded ~= nil or f.hidden ~= nil
        or f.source_id ~= nil
end

--- 图书馆页面：页签 + 工具条 + 分组列表 / 书籍（网格或列表）+ 翻页。
---@param ctx table
---@return table
function Library:buildPage(ctx)
    local t = Theme.current()
    local w, h = ctx.width, ctx.height
    -- 记下自己是当前打开的书库，并挂上 Plus 菜单的目录同步（幂等）。
    active_library = self
    hookPlusMenu()
    -- 当前源不是本地源时，选择模式没有意义（选中的都是在线书，批量动作用不上），
    -- 顺手把残留的选择模式关掉，免得切回来还是一堆挂着勾的状态。
    do
        local src = self.desktop.source
        if src and src.id ~= "local" and inSelectMode() then
            local FM = require("apps/filemanager/filemanager")
            local fm = FM and FM.instance
            if fm and fm.onToggleSelectMode then fm:onToggleSelectMode(false) end
        end
    end
    -- 旋转或切换分组样式后每页变少，页码夹回末页，避免停在空页。
    if self:inGroupList() and self.groups and #self.groups.rows > 0 then
        local per = self:groupLayout(w, h).page_size
        local pages = math.max(1, math.ceil(#self.groups.rows / per))
        if self.group_page > pages then self.group_page = pages end
    end
    local tabs = tabStrip(w, self:visibleTabs(), self.group, function(id) self:selectGroup(id) end)
    local muted = { color = t.color.muted }
    local pager = {
        page = self:currentPage(),
        pages = self:pages(),
        keys = false,
        on_page = function(page) self:gotoPage(page) end,
    }

    if self:inGroupList() then
        local m = self:groupLayout(w, h)
        local g = self:currentGroup()
        local groups = self.groups
        local left = { Text.line("caption", T(_("共%1"), groups and #groups.rows or 0), muted) }
        -- 右侧给了函数而不是固定表：toolbar 才会按 level / compact 逐级收缩。
        -- 固定表会让 compact、level 全被忽略，一放不下就直接溢出屏幕。
        -- 档位跟书籍页签一致：0 全套、1 没视图、3 没刷新；5 再舍掉选择开关，留搜索。
        local right = function(_compact, level)
            level = level or 0
            local list = {}
            local gsrc = self.desktop.source
            if level < 5 and gsrc and gsrc.id == "local" then
                list[#list + 1] = selectButton(self)
            end
            if level < 1 then
                list[#list + 1] = Button:new{
                    icon = self.group_view == "rows" and "folder" or "view_list",
                    variant = "ghost", size = "small",
                    callback = function() self:toggleGroupView() end,
                }
            end
            list[#list + 1] = Button:new{ icon = "search", variant = "ghost", size = "small",
                callback = function() self:showSearch() end }
            if level < 3 then list[#list + 1] = refreshButton(self) end
            return list
        end
        local body
        if groups and #groups.rows > 0 then
            local page_items = {}
            local first = (self.group_page - 1) * m.page_size
            -- 选择模式下要判断「这一组是不是被全选了」：一次性把各组的本地书路径查出来，
            -- 逐组查库太慢。
            local selected = inSelectMode() and selectionState() or nil
            local group_paths = nil
            if selected and g.column then
                group_paths = self:groupMemberPaths(g, groups.rows)
            end
            for i = first + 1, math.min(#groups.rows, first + m.page_size) do
                local row = groups.rows[i]
                local all_selected = false
                if group_paths then
                    local paths = group_paths[row.value] or {}
                    all_selected = #paths > 0
                    for _i, p in ipairs(paths) do
                        if not selected[p] then all_selected = false; break end
                    end
                end
                page_items[#page_items + 1] = {
                    value = row.value,
                    name = row.value ~= "" and row.value or g.empty,
                    count = row.count,
                    books = row.books,
                    all_selected = all_selected,
                }
            end
            if self.group_view == "rows" then
                body = VerticalGroup:new{ align = "left" }
                for _idx, item in ipairs(page_items) do
                    -- 单击照常进组；选择模式下长按才是「选中整组」。
                    body[#body + 1] = Rows.group(item.name, item.count, w, function()
                        self:openGroup(item.value)
                    end, inSelectMode() and function()
                        self:selectGroupMembers(g, item.value)
                    end or nil)
                end
            else
                body = buildFolders(ctx, page_items, m,
                    function(value) self:openGroup(value) end,
                    inSelectMode() and function(value) self:selectGroupMembers(g, value) end or nil)
            end
        else
            body = emptyBody(w, m.grid_h, not groups and _("加载中…") or groups.err or _("没有书籍"))
        end
        return frame(w, h, { tabs, toolbar(w, m.top_h, left, right) }, body, m.grid_h, pager, self)
    end

    local m = self:metrics()
    local g = self:currentGroup()
    local dir = g.id == "folder" and self:currentDir()
    -- 下钻中（分组里 / 文件夹非根）：「上级」+ 当前名，返回与返回键同一条路。
    -- 分类 / 系列是多选数组，点进分组时只勾了一项，取第一项当标题。
    local gv = g.key and self.filter[g.key]
    if type(gv) == "table" then gv = gv[1] end
    local name = (g.key and (gv or g.empty))
        or dir and dir ~= localRoot() and (dir:match("([^/]+)$") or dir)
    local left, right
    if name then
        -- 下钻中：上级键 + 当前组名，右侧放筛选工具。
        local back = Button:new{
            icon = "arrow_back", variant = "ghost", size = "small",
            callback = function() self:onBack() end,
        }
        -- 组名宽度按剩余空间自适应（avail 由 toolbar 传入，已扣掉右侧工具）。
        -- 分组里的书同样要能批量选，所以 viewTools 也放进来；它们占的宽度要先扣掉，
        -- 否则组名按满宽排版，加上按钮就顶出屏幕。
        left = function(level, avail)
            local tools = self:viewTools(level)
            local tools_w, tools_n = 0, #tools
            for _i, btn in ipairs(tools) do tools_w = tools_w + btn:getSize().w end
            local gap = Theme.px(t.space.sm)
            local room = (avail or 0) - back:getSize().w - gap
                - tools_w - gap * tools_n
            local list = { back, Text.line("body", name, { bold = true, color = t.color.accent,
                width = math.max(Theme.px(t.space.md), room) }) }
            for _i, btn in ipairs(tools) do list[#list + 1] = btn end
            return list
        end
    else
        -- 左边：册数 + 随机 / 视图切换（按 level 可能被逐级舍掉）。
        left = function(level)
            local list = {}
            if level < 5 then
                list[#list + 1] = Text.line("caption",
                    T(dir and _("%1 项") or _("%1 本书"), self.total), muted)
            end
            for _idx, btn in ipairs(self:viewTools(level)) do list[#list + 1] = btn end
            return list
        end
    end
    local state = self.state or {}
    local books = state.books
    local on_open = CoverCell.opener(self, ctx, require("desktop.open").book)
    local on_detail = function(book) require("desktop.detail").open(ctx.desktop, "library", book) end
    ctx.on_detail = on_detail
    local body
    if not books or #books == 0 then
        local source = self.desktop.source
        local need_login = books and #books == 0 and not state.err and g.id ~= "folder"
            and source and source.id ~= "local" and not source:configured()
            and not MoonSettings.get("source").library_mixed
        if books and #books == 0 and self.offline and not state.err and g.id ~= "folder" then
            body = emptyBody(w, m.grid_h, _("离线：Kavita 里还没有可离线阅读的书"),
                _("联网后可在漫画详情里下载卷"))
        elseif need_login then
            body = emptyBody(w, m.grid_h, _("需要登录后才能同步书库"), nil, {
                text = _("去登录"),
                callback = function()
                    require("desktop.pages.setting.source").openAccount(self.desktop, source.id)
                end,
            })
        else
            body = emptyBody(w, m.grid_h, not books and _("加载中…") or state.err or _("没有书籍"))
        end
    elseif self.view == "list" and g.id ~= "folder" then
        body = VerticalGroup:new{ align = "left" }
        for i = 1, math.min(#books, m.rows) do
            body[i] = Rows.book(ctx, books[i], w, m.row_h, on_open,
                CoverCell.moreAction(ctx, books[i], CoverCell.libraryConf().more))
        end
    else
        local lib = CoverCell.libraryConf()
        local on_tap = on_open
        if lib.tap_detail then on_tap = function(book) on_detail(book) end end
        local ACTIONS = {
            open = on_open,
            detail = function(book) on_detail(book) end,
            -- 「弹出菜单」：月读自己的详情操作菜单，锚在封面位置。
            menu = function(book, _cover, _cw, _ch, dimen)
                require("desktop.detail").openMenu(self.desktop, book, dimen)
            end,
            -- 「KOReader 菜单」：原生文件对话框（重命名、转格式、导出高亮…）。
            native = function(book)
                require("desktop").nativeMenu(self.desktop, book)
            end,
        }
        -- 文件夹条目没有书可开，只响应单击进目录。
        local function bookOnly(action)
            if not action then return nil end
            return function(book, ...)
                if not book.is_folder then action(book, ...) end
            end
        end
        -- 单击也走同一套：设置成「弹出菜单 / KOReader 菜单」时点封面直接弹，不再只是开关书。
        if lib.tap ~= "open" and lib.tap ~= "detail" and ACTIONS[lib.tap] then
            on_tap = bookOnly(ACTIONS[lib.tap])
        end
        lib.extra = { double = bookOnly(ACTIONS[lib.double]), hold = bookOnly(ACTIONS[lib.hold]) }
        -- 勾选后重画：遮罩跟着变。
        lib.on_select = function() redrawForSelection(self) end
        lib.selected = selectionState()
        -- 选择模式下长按任意一本就是弹批量操作菜单（KOReader 原生 Plus 菜单，
        -- 云端书库的批量上传 / 下载就注册在那里）。
        do
            local hold = lib.extra.hold
            lib.extra.hold = function(book, ...)
                if inSelectMode() then
                    local FM = require("apps/filemanager/filemanager")
                    local fm = FM and FM.instance
                    if fm and fm.onShowPlusMenu then fm:onShowPlusMenu() end
                    return
                end
                if hold then return hold(book, ...) end
            end
        end
        if g.id == "folder" then
            local tap_book = on_tap
            on_tap = function(book, ...)
                if book.is_folder then self:openDir(book.dir) else tap_book(book, ...) end
            end
        end
        body = buildGrid(ctx, books, m, on_tap, true, lib)
    end
    ---@type function|table
    local right = function(compact, level) return self:bookTools(compact, level) end
    if g.id == "folder" then
        right = {
            Button:new{ icon = "search", variant = "ghost", size = "small", callback = function() self:showSearch() end },
            refreshButton(self),
        }
    end
    return frame(w, h, { tabs, toolbar(w, m.top_h, left, right) }, body, m.grid_h, pager, self)
end

--- 异步拉取图书馆列表。
function Library:fetch()
    --- 写入图书馆状态并重建。
    ---@param books table 按展示顺序排列的书籍列表
    ---@param err string|nil 操作失败的原因
    local function done(books, err)
        if self.desktop.closed or self.desktop.tab ~= "library" then
            return
        end
        self.state = {
            books = books,
            err = err,
        }
        self.desktop:updateView("content")
    end

    if self.fetch_cancel then
        self.fetch_cancel:cancel()
        self.fetch_cancel = nil
    end

    self:syncPageSize()
    local source = self.desktop.source
    if not source then done({}, _("当前数据源不可用")); return end
    local Catalog = require("book.catalog")
    local request, query = Catalog.listLibraryAsync, self:query()
    -- 离线空态用它区分「真的没有书」和「断网收窄后没有」（A6）。
    self.offline = query.offline_only == true
    if self.group == "folder" then
        request = Catalog.folderPageAsync
        query = { dir = self:currentDir(), root = localRoot(), page = self.page, page_size = self.page_size, sort = self.sort }
    end
    self.fetch_cancel = request(source.id, query, function(res, err)
        self.fetch_cancel = nil
        if self.desktop.closed or self.desktop.tab ~= "library"
            or self.desktop.source ~= source then
            return
        end
        if not res then
            done({}, err or _("加载失败"))
            return
        end
        self.total = res.count
        -- 书变少（删书、对账）后当前页可能越界：退到末页重拉。
        local pages = math.max(1, math.ceil(self.total / self.page_size))
        if self.page > pages then
            self.page = pages
            self:fetch()
            return
        end
        done(res.data)
    end)
end

--- 当前页的书库查询参数：分页 + 筛选 + 排序。
---@return BookListOpts
function Library:query()
    local f = self.filter
    local Catalog = require("book.catalog")
    -- 离线书架只在断网且源声明了书架缓存的源上收窄可见集；其它源一行不改（05 A4）。
    local offline = false
    if not require("ui/network/manager"):isConnected() then
        offline = Catalog.hasShelfCache(Catalog.libraryScope(self.desktop.source and self.desktop.source.id))
    end
    return {
        page = self.page,
        page_size = self.page_size,
        search = f.search or "",
        category = f.category,
        uncategorized = not not f.uncategorized,
        series = f.series,
        unseries = not not f.unseries,
        author = f.author or "",
        unauthor = not not f.unauthor,
        read_status = f.read_status,
        downloaded = f.downloaded,
        offline_only = offline or nil,
        hidden = f.hidden,
        source_id = f.source_id or "",
        sort = self.sort,
    }
end

--- 从当前筛选结果里随机抽一本并打开它的介绍页：按总数随机一页、每页一本，只取那一行。
--- 筛选没限定阅读状态时按随机范围设置抽（见 home.random.statuses），范围内没有书就提示。
function Library:openRandom()
    local source = self.desktop.source
    if not source or self.total < 1 then return end
    if self.random_cancel then self.random_cancel:cancel() end
    local Catalog = require("book.catalog")
    local function run(opts, fn)
        local done = false
        local handle = Catalog.listLibraryAsync(source.id, opts, function(res)
            done, self.random_cancel = true, nil
            if not self.desktop.closed and self.desktop.source == source then fn(res) end
        end)
        -- 同步回调时句柄已作废，不能再记成在飞。
        if not done then self.random_cancel = handle end
    end
    local function pick(opts, total)
        opts.page, opts.page_size = math.random(total), 1
        run(opts, function(res)
            local book = res and res.data[1]
            if book then require("desktop.detail").open(self.desktop, "library", book) end
        end)
    end
    if self.filter.read_status then return pick(self:query(), self.total) end
    local statuses = require("desktop.pages.home.random").statuses()
    local function probe(idx)
        if not statuses[idx] then
            require("ui.themes.widgets.toast"):new{ text = _("没有符合随机范围的书") }:show()
            return
        end
        local opts = self:query()
        opts.read_status, opts.page, opts.page_size = statuses[idx], 1, 1
        run(opts, function(res)
            local count = res and res.count or 0
            if count > 0 then pick(opts, count) else probe(idx + 1) end
        end)
    end
    probe(1)
end

--- 按当前视图容量同步 page_size。
---@return number
function Library:syncPageSize()
    local n = self:metrics().page_size
    if self.page_size ~= n then
        self.page_size = n
        self.state = nil
        local pages = math.max(1, math.ceil(self.total / n))
        if self.page > pages then
            self.page = pages
        end
    end
    return self.page_size
end

--- 总页数：分组文件夹按网格容量，书籍按 page_size（由 updateView / fetch 同步）。
---@return number
function Library:pages()
    if self:inGroupList() then
        local d = self.desktop
        local per = self:groupLayout(d.dimen.w, d:contentHeight()).page_size
        return math.max(1, math.ceil(#(self.groups and self.groups.rows or {}) / per))
    end
    return math.max(1, math.ceil(self.total / self.page_size))
end

--- 跳转到指定页；分组列表本地翻页，不发请求。
--- 书籍页保留旧内容直接查，结果回来才重建：先画「加载中…」再画结果是两次墨水屏刷新。
---@param page number 当前页码，从 1 开始
function Library:gotoPage(page)
    page = WindowInput.page(page, self:pages())
    if self:inGroupList() then
        if page == self.group_page then return end
        self.group_page = page
        self.desktop:updateView("content")
        return
    end
    if page == self.page and self.state and self.state.books then
        return
    end
    self.page = page
    self:fetch()
end

--- 手动刷新书库。force 为真时全量，否则增量；源不支持同步时直接返回。
--- 进度弹窗归任务队列：源把刷新入队并前台跟随，刷新中再点只重新弹出进度。
---@param force boolean|nil
function Library:rescan(force)
    local source = self.desktop.source
    if not source or not source.syncBooksAsync then return end
    self:verifyDownloads()
    require("desktop.sync").refresh(self.desktop, force == true)
end

--- 后台校验已下载标记（文件可能被手动删掉），撤掉了登记且仍在图书馆就重拉当前页。
--- 离开页面不取消：写库纠正本身要落地，回调只在仍停留图书馆时刷新界面。
function Library:verifyDownloads()
    if self._verify_job then return end
    local scope = require("book.catalog").libraryScope(self.desktop.source.id)
    self._verify_job = require("book.store").verifyDownloadsAsync(scope, function(changed)
        self._verify_job = nil
        local desktop = self.desktop
        if changed == 0 or desktop.closed or desktop.tab ~= "library" then return end
        -- 下载标记变了要把列表重拉一遍。不要 state=nil 后立刻 updateView：那样会先画一版
        -- 空列表再等 fetch 回来画第二版，屏幕闪两次。直接走 fetch，结果到了再重画一次。
        self:fetch()
    end)
end

--- 弹出搜索输入框；提交空串等同清除。
---@param on_apply fun(query: string)|nil 调用方没给时落到书库的独占搜索筛选
---@param initial_query string|nil 搜索框初始文字
function Library:showSearch(on_apply, initial_query)
    Input:new{
        title = _("搜索书籍"),
        fields = { { text = initial_query or self.filter.search or "", hint = _("书名或作者") } },
        ok_text = _("搜索"),
        callback = on_apply or function(query) self:applySearch(query) end,
    }:show()
end

--- Desktop 入口：同步 page_size、缺数据就下一 tick 补拉、拼页面。
---@return table
function Library:updateView()
    self:normalizeGroup()
    self:syncPageSize()
    local load
    if self:inGroupList() then
        load = not self.groups and self.fetchGroups
    else
        load = not self.state and self.fetch
    end
    if load then
        UIManager:nextTick(require("ui.guard").wrap("library fetch", function()
            if self.desktop.closed or self.desktop.tab ~= "library" then return end
            load(self)
        end))
    end
    return self:buildPage(self.desktop:ctx())
end

--- 仅取消本实例当前的列表查询，并清空请求句柄；同步本身归源管。
function Library:cancel()
    if self.fetch_cancel then
        self.fetch_cancel:cancel()
        self.fetch_cancel = nil
    end
    if self.filter_cancel then
        self.filter_cancel:cancel()
        self.filter_cancel = nil
    end
    if self.random_cancel then
        self.random_cancel:cancel()
        self.random_cancel = nil
    end
end

--- 取消旧查询并清除筛选、分页及列表缓存（分组页签与视图保留）。
function Library:reset()
    self:cancel()
    self.filter = {}
    self.page = 1
    self.group_page = 1
    self.total = 0
    self.state = nil
    self.groups = nil
    self.dir = nil
end

-- 取消、暂停、销毁都只需停掉在飞查询，避免离开页面后旧结果继续更新界面。
Library.onCancel = Library.cancel
Library.deactivate = Library.cancel
Library.destroy = Library.cancel

--- 处理换源重置、书架变化和左右滑动分页，忽略不属于图书馆的事件。
---@param event string 父组件转发的事件名称或事件对象
---@param payload any 与事件一起传入的数据
function Library:onEvent(event, payload)
    if event == "source_changed" then
        self:reset()
        return
    end
    if event == "shelf_changed" then
        self.state, self.groups = nil, nil
        return
    end
    if event ~= "swipe" then return end
    if payload.direction == "west" then
        self:gotoPage(self:currentPage() + 1)
    elseif payload.direction == "east" then
        self:gotoPage(self:currentPage() - 1)
    end
end

--- 内容区空白处长按：桌面层手势调这里（见 Desktop:onHoldContent）。
Library.showPlusMenu = showPlusMenu

return Library
