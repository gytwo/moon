--[[--
上下进度条（ReaderView view module）。

纯绘制叠加层：叠在 KOReader 原生顶栏 / 底栏之上，背景不透明盖住引擎内容。
几何跟系统状态栏同步；开启跟随系统，替代开关决定要不要盖住原栏。
底栏短按透传给原生翻页区，长按只用于阻止 ReaderFooter 切换模式。

刷新：翻页由 ReaderView 整页重画带上；时钟每分钟、设备状态事件经 refreshBars
只刷栏区域；原生底栏的「只重画底栏」快路径被改成整页重画，免得盖住月读底栏。
熄屏中（Device.screen_saver_mode）禁止栏 dirty / footer 重画，避免盖到 screensaver 上。

@module koplugin.book.features.bars.init
--]]

local Device = require("device")
local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local Widget = require("ui/widget/widget")
local Layout = require("features.bars.layout")
local Guard = require("ui.guard")
local _ = require("gettext")
local Screen = Device.screen

--- 底栏文字向屏幕内侧偏移，避免视觉上贴住边缘。
local BOTTOM_CONTENT_INSET = 4
--- 栏文字字体：跟随月读界面字体。ui.fonts.applyCurrent 把 ffont 等 UI 别名映射到用户所选字体；
--- 每次绘制现取 face（Font 自带缓存），换字体后下一次重绘即生效，不用重开书。
--- 不读 ReaderFooter.footer_text_face：它在 footer init 时取一次，早于插件改 fontmap 或之后换字体都会过期。
local BAR_FONT = "ffont"
--- 不随翻页变化、要靠时钟或设备事件重画的组件。
local LIVE_ITEMS = { clock = true, battery = true, wifi = true, brightness = true, remaining = true, memory = true }

---@class BookReaderBars
---@field view table|nil
---@field ui table|nil
---@field _clock fun()|nil
---@field _paint_widgets table
---@field _paint_widget_keys table
local Bars = {
    view = nil,
    ui = nil,
    _clock = nil,
    -- paintTo 是 ReaderView 的热路径。缓存文本控件，避免每次局部刷新都重新
    -- 分配 xtext 缓冲和做一次完整排版。
    _paint_widgets = {},
    _paint_widget_keys = {},
}

local function clearPaintWidgets()
    for slot, widget in pairs(Bars._paint_widgets) do
        if widget.free then
            widget:free()
        end
        Bars._paint_widgets[slot] = nil
        Bars._paint_widget_keys[slot] = nil
    end
end

--- 顶条时间文案。
---@param now number|nil os.time 时间戳（缺省当前）
---@return string
function Bars.timeText(now)
    local text = os.date("%H:%M", now)
    ---@cast text string
    return text
end

--- 剩余阅读时间文案；不足一分钟时为空。
---@param remaining_seconds number|nil
---@return string
function Bars.remainingText(remaining_seconds)
    if not remaining_seconds or remaining_seconds < 60 then
        return ""
    end
    local hours = math.floor(remaining_seconds / 3600)
    local minutes = math.floor((remaining_seconds % 3600) / 60)
    if hours > 0 then
        return string.format(_("约 %d 小时 %d 分"), hours, minutes)
    end
    return string.format(_("约 %d 分钟"), minutes)
end

--- 写偏好；值没变不落盘（原生入口回写时每次事件都会调到这里）。
---@param key string
---@param on boolean
local function savePreference(key, on)
    local MoonSettings = require("utils.settings")
    local settings = MoonSettings.get("features.bars")
    if settings[key] == on then
        return
    end
    settings[key] = on
    MoonSettings.save("features.bars", settings)
end

--- 设置系统顶栏开/关（同步 configurable + crengine，与 Aa 菜单一致）。
--- 开着时若页眉高度为 0（子项全关 → setPageHeaderInfo(0)），先开时钟占位再发事件。
---@param ui table ReaderUI
---@param enabled boolean
function Bars.setSystemTop(ui, enabled)
    if not ui.rolling or not ui.document then
        return
    end
    local doc = ui.document
    local config = doc.configurable
    -- 顶栏透明时不用 CRE 原生页眉（它画进页面位图，没法透明），占位改由顶部页边距预留。
    enabled = enabled and not Layout.transparent("top")
    local next_val = enabled and 0 or 1
    local height_ok = not enabled
        or (type(doc.getHeaderHeight) == "function" and doc:getHeaderHeight() > 0)
    if config.status_line == next_val and height_ok then
        return
    end
    local cre = doc._document
    local settings = require("utils.settings").get("features.bars")
    if enabled and not height_ok then
        -- 改的是 KOReader 全局设置：记下原值，关顶栏时还原，免得关 bars 后 CREngine 自带页眉时钟莫名开着。
        if settings.cre_header_clock_prev == nil then
            settings.cre_header_clock_prev = G_reader_settings:readSetting("cre_header_clock") or false
            require("utils.settings").save("features.bars", settings)
        end
        if cre and type(cre.setIntProperty) == "function" then
            cre:setIntProperty("window.status.clock", 1)
        end
        G_reader_settings:saveSetting("cre_header_clock", 1)
    elseif not enabled and settings.cre_header_clock_prev ~= nil then
        local prev = settings.cre_header_clock_prev
        G_reader_settings:saveSetting("cre_header_clock", prev or nil)
        if cre and type(cre.setIntProperty) == "function" then
            cre:setIntProperty("window.status.clock", prev == 1 and 1 or 0)
        end
        settings.cre_header_clock_prev = nil
        require("utils.settings").save("features.bars", settings)
    end
    local Event = require("ui/event")
    ui:handleEvent(Event:new("ConfigChange", "status_line", next_val))
    ui:handleEvent(Event:new("SetStatusLine", next_val))
    config:saveSettings(ui.doc_settings, "copt_")
    ui.doc_settings:flush()
end

--- 设置系统底栏开/关（走原生 ReaderFooter 的模式切换）。
--- 目标状态与当前一致时不改 mode，但仍标脏：唤醒后可见性常已对，framebuffer 却可能是空白。
---@param ui table ReaderUI
---@param enabled boolean 是否显示系统底栏
function Bars.setSystemBottom(ui, enabled)
    if Bars.bottomVisible(ui) == enabled then
        if ui.dialog then
            require("ui/uimanager"):setDirty(ui.dialog, "ui")
        end
        return
    end
    local footer = ui.view.footer
    local mode
    if enabled then
        mode = footer._book_bars_mode or footer.mode_list.page_progress
    else
        footer._book_bars_mode = footer.mode
        mode = footer.mode_list.off
    end
    footer:applyFooterMode(mode)
    G_reader_settings:saveSetting("reader_footer_mode", mode)
    footer:onUpdateFooter(true)
    footer:rescheduleFooterAutoRefreshIfNeeded()
end

--- 顶栏偏好（默认开）。
---@return boolean
function Bars.topBarPreference()
    return require("utils.settings").get("features.bars").book_reader_top_bar
end

--- 底栏偏好（默认开）。
---@return boolean
function Bars.bottomBarPreference()
    return require("utils.settings").get("features.bars").book_reader_bottom_bar
end

--- 写入顶栏偏好，并在阅读中时立即应用。
---@param enabled boolean
---@param ui table|nil 正在阅读的 ReaderUI；不在阅读时为 nil，下次开书应用
function Bars.setTopBarPreference(enabled, ui)
    savePreference("book_reader_top_bar", enabled)
    if ui then
        Bars.setSystemTop(ui, enabled)
    end
end

--- 写入底栏偏好，并在阅读中时立即应用。
---@param enabled boolean
---@param ui table|nil 正在阅读的 ReaderUI；不在阅读时为 nil，下次开书应用
function Bars.setBottomBarPreference(enabled, ui)
    savePreference("book_reader_bottom_bar", enabled)
    if ui then
        Bars.setSystemBottom(ui, enabled)
    end
end

--- DocSettingsLoad：首次渲染前把顶栏偏好写进 sidecar。
--- 页眉高度变化会让 crengine 整本重排，拖到 ReaderReady 再切，新书就要排两遍。
---@param doc_settings table
---@param document table
function Bars.injectStatusLine(doc_settings, document)
    if type(document.setStatusLineProp) ~= "function" then
        return
    end
    doc_settings:saveSetting("copt_status_line", Bars.topBarPreference() and not Layout.transparent("top") and 0 or 1)
    Bars.hookTopMargin(document)
    document._book_bars_top_reserve = Bars.topReserve()
end

--- 顶栏边距要占正文空间：给这份文档的 setPageMargins 套一层，顶部页边距加上预留量（zen-os 同款做法）。
--- 在文档首次排版前挂上，新书不用排两遍；预留量由 syncTopMargin 维护。
---@param document table
function Bars.hookTopMargin(document)
    if document._book_bars_margin_hooked or type(document.setPageMargins) ~= "function" then
        return
    end
    document._book_bars_margin_hooked = true
    local orig = document.setPageMargins
    document.setPageMargins = function(self, left, top, right, bottom)
        return orig(self, left, top + (self._book_bars_top_reserve or 0), right, bottom)
    end
end

--- 顶栏边距要预留的像素：只有月读接管顶栏时才占，等于 topRect 的整个高度（含额外高度），否则正文第一行压在栏下。
---@return number
function Bars.topReserve()
    if Bars.topBarPreference() and Layout.replace("top") then
        return Screen:scaleBySize(Layout.TRANSPARENT_TOP_HEIGHT)
            + Screen:scaleBySize(Layout.topHeight() + Layout.topMargin())
    end
    return 0
end

--- 预留量变了（改边距、开关顶栏 / 替代）就重排正文；没变不动。
---@param ui table ReaderUI
function Bars.syncTopMargin(ui)
    local doc = ui.document
    if not doc or not ui.rolling or not doc._book_bars_margin_hooked then
        return
    end
    local reserve = Bars.topReserve()
    if doc._book_bars_top_reserve == reserve then
        return
    end
    doc._book_bars_top_reserve = reserve
    ui:handleEvent(require("ui/event"):new("SetPageMargins", ui.typeset.unscaled_margins))
end

--- 双栏底栏或更粗的进度条需要比系统状态栏默认更高的容器；只改运行时 footer.height，不写 KOReader 的 container_height。
--- 文档不适用（PDF / 漫画）时按系统默认高度算：这时月读根本不画栏，
--- 还按月读底栏的高度撑开只会让内容底下空出一块。
---@param footer table ReaderFooter
---@return number
local function bottomNeed(footer)
    local footer_settings = footer.settings
    local base = Screen:scaleBySize((footer_settings and footer_settings.container_height) or 14)
    local ui = footer.ui
    if Bars.bottomBarPreference() and Layout.replace("bottom")
            and (not ui or Bars.bottomVisible(ui)) then
        return math.max(base, Layout.bottomPaintHeight(footer_settings))
    end
    return base
end

---@param ui table ReaderUI
function Bars.syncBottomHeight(ui)
    local footer = ui and ui.view and ui.view.footer
    if not footer or type(footer.refreshFooter) ~= "function" then
        return
    end
    local need = bottomNeed(footer)
    if footer.height == need then
        return
    end
    footer.height = need
    footer:refreshFooter(true, true)
end

--- 按 Book 设置同步系统顶底栏。
---@param ui table ReaderUI
function Bars.applyPreferences(ui)
    Bars.setSystemTop(ui, Bars.topBarPreference())
    Bars.hookTopMargin(ui.document)
    Bars.syncTopMargin(ui)
    Bars.setSystemBottom(ui, Bars.bottomBarPreference())
    Bars.syncBottomHeight(ui)
    -- ReaderFooter:init 时 ui.view 还没就绪，buildBarWidget 返回 nil，底栏没塞进去。
    -- 这里 ui.view 已就绪，主动重建一次 footer 容器，把月读底栏换成 footer_content。
    local footer = ui.view and ui.view.footer
    if footer and type(footer.updateFooterContainer) == "function" then
        footer:updateFooterContainer()
        if type(footer.resetLayout) == "function" then
            footer:resetLayout(true)
        end
    end
end

--- 顶栏 overlay 是否应绘制（系统 Alt Status Bar 开）。
--- crengine 在滚动模式同样按屏留页眉高度并画原生页眉，两种模式都接管绘制；
--- KOReader 自己把滚动模式的 current_header_height 记 0 只是它内部约定，不影响这里。
--- 关书时 closeDocument 先清 document，ReaderUI 还在，这段时间不画。
---@param ui table ReaderUI
---@return boolean
function Bars.topVisible(ui)
    if not ui.document or not ui.rolling then
        return false
    end
    if Layout.transparent("top") then
        return Bars.topBarPreference()
    end
    return ui.document:getHeaderHeight() > 0
end

--- 底栏 overlay 是否应绘制（系统 ReaderFooter 开）。
--- 开头那两句和页眉一模一样：月读的栏是给流式排版文档做的，PDF / 漫画既没有
--- 滚动视图也没有这套分页信息，画上去只会盖住内容。
---@param ui table ReaderUI
---@return boolean
function Bars.bottomVisible(ui)
    if not ui.document or not ui.rolling then
        return false
    end
    return ui.view.footer_visible
end

--- 该栏此刻是否由月读画（系统栏开着且开了替代）。
---@param ui table ReaderUI
---@param which string "top"|"bottom"
---@return boolean
local function drawn(ui, which)
    local visible
    if which == "top" then
        visible = Bars.topVisible(ui)
    else
        visible = Bars.bottomVisible(ui)
    end
    return visible and Layout.replace(which)
end

--- 顶栏在 ReaderView paintTo 坐标下的矩形。
---@param ui table ReaderUI
---@param x number
---@param y number
---@return number header_h
---@return table rect
local function topRect(ui, x, y)
    local header_h = Layout.transparent("top") and Screen:scaleBySize(Layout.TRANSPARENT_TOP_HEIGHT)
        or ui.document:getHeaderHeight()
    -- ReaderView.state.offset 属于文档可视区，不是状态栏几何，不能混进来。
    return header_h, Geom:new{
        x = x,
        y = y,
        w = ui.view.dimen.w,
        h = header_h + Screen:scaleBySize(Layout.topHeight() + Layout.topMargin()),
    }
end

--- 底栏在 ReaderView paintTo 坐标下的矩形（对齐 BottomContainer 内容区，背景补到物理屏底；
--- 再向上让出 BOTTOM_CONTENT_INSET，不让文字或进度条漏到正文上）。
---@param ui table ReaderUI
---@param x number
---@param y number
---@return table|nil
local function bottomRect(ui, x, y)
    local view, footer = ui.view, ui.view.footer
    local pos = footer.footer_positioner
    local screen_h = Screen:getHeight()
    local view_h = view.dimen.h
    local band_y, band_h
    if pos and pos.contentRange then
        band_h = pos:contentRange().h
        band_y = y + (pos.dimen and pos.dimen.y or 0) + (pos.dimen and pos.dimen.h or view_h) - band_h
    else
        band_h = footer:getHeight()
        if band_h <= 0 then
            return nil
        end
        band_y = y + view_h - band_h
    end
    local inset = Screen:scaleBySize(BOTTOM_CONTENT_INSET)
    return Geom:new{
        x = x,
        y = band_y - inset,
        w = view.dimen.w,
        h = math.max(band_h, y + screen_h - band_y) + inset,
    }
end

--- 该栏布局里有没有随时间 / 设备状态变化的组件。
---@param which string
---@return boolean
local function hasLiveItems(which)
    for _idx, slot in ipairs(Layout.get(which)) do
        if LIVE_ITEMS[slot.id] then
            return true
        end
    end
    return false
end

--- 熄屏中：栏区域 dirty / footer 快路径会盖到 screensaver 上（widgetRepaint 绕过窗口栈）。
---@return boolean
local function screensaverActive()
    return Device.screen_saver_mode == true
end

--- 只刷新月读正在画、且含动态组件的栏区域；ReaderView 整页重画时会重新取数。
---@param ui table ReaderUI
local function refreshBars(ui)
    if screensaverActive() or not require("reader.session").current() then
        return
    end
    local UIManager = require("ui/uimanager")
    if drawn(ui, "top") and hasLiveItems("top") then
        local _header_h, rect = topRect(ui, 0, 0)
        UIManager:setDirty(ui.dialog, "ui", rect)
    end
    -- 底栏是塞进 ReaderFooter 的 widget，数据变了要重建那个 widget 再重绘，
    -- 单 setDirty 只会把旧内容再画一遍。
    local footer = ui.view and ui.view.footer
    if drawn(ui, "bottom") and footer and type(footer.updateFooterContainer) == "function" then
        footer:updateFooterContainer()
        if type(footer.refreshFooter) == "function" then
            footer:refreshFooter(true, false)
        end
    end
end

--- 顶栏文字 face：跟随月读界面字体；字号用顶栏自己的设置（未设置跟随底栏）；超出条带高度时等比缩小。
---@param footer table ReaderFooter
---@param bar_h number
---@return table
local function topTextFace(footer, bar_h)
    local s = footer.settings
    local size = Layout.fontSize("top", s)
    local scaled = Screen:scaleBySize(size)
    if bar_h > 2 and scaled > bar_h - 2 then
        size = math.max(8, math.floor(size * (bar_h - 2) / scaled))
    end
    return require("ui/font"):getFace(BAR_FONT, size)
end

--- 底栏文字 face：字体跟随月读界面字体，字号用底栏设置。
---@param footer table ReaderFooter
---@return table
local function bottomTextFace(footer)
    return require("ui/font"):getFace(BAR_FONT, Layout.fontSize("bottom", footer.settings))
end

-- hijackFooter 里要用到，但它们的定义在下面（buildBarWidget 依赖 liveContext 取上下文），
-- 先声明，避免闭包里抓到的还是 nil。
local buildBarWidget
local liveContext

--- 包装 ReaderFooter：
--- - 底栏由月读画时禁止切换模式；短按继续交给原生翻页区，兼容把蓝牙按钮转换为屏幕点击的翻页器。
--- - 长按只有落在底栏矩形内才阻止原生切换：footer 的 hold 触摸区是屏幕底部 1/13 且
---   overrides 选字，矩形上方那截（正文最后一行常在里面）无条件吞掉会让最后一行选不了字。
--- - 强制重画时原生走 widgetRepaint(footer) 只画底栏、不经 ReaderView，会把原栏盖回月读底栏上；
---   改走 full_repaint 分支（整页重画、只刷底栏区域）。
--- - 用户点底栏 / 手势切模式时回写偏好，否则下次开书又被偏好覆盖回去。不包 applyFooterMode：
---   翻页模式进出也调它，临时切换不是用户意图。
--- ReaderFooter:onReaderReady 会把 updateFooterText 指回原方法，所以包 onUpdateFooter（唯一调用口）。
---@param ui table
local function hijackFooter(ui)
    local footer = ui.view and ui.view.footer
    if not footer or footer._book_bars_hijacked then return end

    local function ours(self)
        return Guard.call("bars footer", drawn, self.ui, "bottom")
    end

    -- 翻页 / 滚动时更新 bar 固化的 ctx，让页码、进度跟着变。
    local function refreshBarCtx(self)
        local bar = self.footer_content
        if bar and bar._book_bars_container then
            bar._ctx = liveContext(self.ui)
        end
    end

    local orig_tap = footer.TapFooter
    footer.TapFooter = function(self, ges)
        if ours(self) then return false end
        return orig_tap(self, ges)
    end

    local orig_hold = footer.onHoldFooter
    footer.onHoldFooter = function(self, ges)
        return orig_hold(self, ges)
    end

    local orig_update = footer.onUpdateFooter
    footer.onUpdateFooter = function(self, force_repaint, full_repaint)
        if screensaverActive() then return end
        if force_repaint and ours(self) then
            full_repaint = true
        end
        local started = require("utils.perf").now()
        return (function(...)
            require("reader.page_diag").record("footer.update", started, {
                force = force_repaint and true or false,
                full = full_repaint and true or false,
            })
            return ...
        end)(orig_update(self, force_repaint, full_repaint))
    end

    local orig_page = footer.onPageUpdate
    footer.onPageUpdate = function(self, pageno, ...)
        local r = orig_page(self, pageno, ...)
        if ours(self) then refreshBarCtx(self) end
        return r
    end

    local orig_pos = footer.onPosUpdate
    footer.onPosUpdate = function(self, pos, pageno, ...)
        local r = orig_pos(self, pos, pageno, ...)
        if ours(self) then refreshBarCtx(self) end
        return r
    end

    local orig_toggle = footer.onToggleFooterMode
    footer.onToggleFooterMode = function(self)
        local handled = orig_toggle(self)
        Guard.call("bars save preference", savePreference, "book_reader_bottom_bar", self.view.footer_visible)
        return handled
    end

    footer._book_bars_hijacked = true
end

--- 安装底栏模式保护；偏好等 ReaderReady 收尾后再应用，此时 ReaderRolling 才会响应重排。
---@param ui table
function Bars.install(ui)
    if ui._book_bars_installed then
        return
    end
    ui._book_bars_installed = true
    ui:registerPostReaderReadyCallback(Guard.wrap("bars preferences", function()
        Bars.applyPreferences(ui)
    end))
end

--- 停时钟、释放文字控件；关书时调。
function Bars:stopClock()
    if self._clock then
        require("ui/uimanager"):unschedule(self._clock)
        self._clock = nil
    end
    clearPaintWidgets()
end

--- 每分钟刷一次含动态组件的栏；关书由 CloseDocument 停摆。
function Bars:startClock()
    local UIManager = require("ui/uimanager")
    self:stopClock()
    -- Bars 是单例，registerViewModule 每次开书都把 self.ui 覆写成新的 ReaderUI：
    -- 闭包里必须捕获本次的 ui，CloseDocument 没送达时旧链条也能自己停摆。
    local ui = self.ui
    -- 出错就停摆（不再续约），免得每分钟弹一次错误页。
    local tick
    tick = Guard.wrap("bars clock", function()
        if require("apps/reader/readerui").instance ~= ui then
            return
        end
        local started = require("utils.perf").now()
        refreshBars(ui)
        require("reader.page_diag").record("bars.clock", started)
        UIManager:scheduleIn(61 - tonumber(os.date("%S")), tick)
    end)
    self._clock = tick
    UIManager:scheduleIn(61 - tonumber(os.date("%S")), tick)
end

--- 当前阅读会话给栏组件用的上下文。
--- 页码：章节模式用 Session.bookPages（章节内 / 估算全书页码，和目录一致）；
--- 整书模式用原生 footer 的 pageno / pages，和原生状态栏同一套编号。
---@param ui table ReaderUI
---@return table|nil
function liveContext(ui)
    local Session = require("reader.session")
    local cur = Session.current()
    if not cur then return nil end
    local book = cur.identity.book
    local toc = Session.toc()
    local chapter_page, chapter_pages = Session.chapterPages(cur)

    local page, total_pages
    local is_chapter = cur.identity and cur.identity.chapter_idx ~= nil
    if is_chapter then
        page, total_pages = Session.bookPages(cur)
    else
        local footer = ui and ui.view and ui.view.footer
        if footer and footer.pageno then
            page = footer.pageno
            total_pages = footer.pages
        elseif ui and ui.document then
            local doc = ui.document
            if type(doc.getCurrentPage) == "function" then
                page = doc:getCurrentPage()
            end
            if type(doc.getPageCount) == "function" then
                total_pages = doc:getPageCount()
            end
        end
    end

    return {
        chapter = Session.chapterTitle(cur) or "",
        title = book and book.title or "",
        clock = Bars.timeText(),
        percent = cur.percent,
        percent_decimals = Layout.percentDecimals(),
        chapter_idx = Session.chapterIndex(cur) or cur.identity.chapter_idx,
        chapter_count = toc and #toc or nil,
        page = page,
        total_pages = total_pages,
        chapter_page = chapter_page,
        chapter_pages = chapter_pages,
        remaining = Bars.remainingText(Session.remainingSeconds()),
    }
end

--- 造一条底栏 widget：build 时把 ctx / 字体 / 布局固化下来，之后 paintTo 只画固化的数据。
--- 塞进 ReaderFooter.footer_content 当原生底栏内容用（替代系统状态栏）。
--- ui.view / ui.view.footer 未就绪时返回 nil（ReaderFooter:init 阶段会这样）。
---@param ui table ReaderUI
---@return table|nil
function buildBarWidget(ui)
    local view = ui and ui.view
    if not view or not view.footer then return nil end
    local footer = view.footer
    local bar_h = Layout.bottomPaintHeight(footer.settings)
    local self = Widget:new{
        dimen = Geom:new{
            w = Screen:getWidth(),
            h = math.max(1, bar_h),
        },
    }
    self._ui = ui
    self._footer = footer
    self._ctx = liveContext(ui)
    self._icons = Layout.icons()
    self._layout = Layout.get("bottom")
    self._face = bottomTextFace(footer)
    self._bottom_padding = footer.bottom_padding or 0

    function self:paintTo(bb, x, y)
        local ctx = self._ctx
        if not ctx then return end
        local Items = require("features.bars.items")
        local cache = { widgets = Bars._paint_widgets, keys = Bars._paint_widget_keys }
        local margin = Screen:scaleBySize(Layout.BAR_HORIZONTAL_PADDING)
        if Layout.divider("bottom") then
            bb:paintRect(x, y, self.dimen.w, 1, Blitbuffer.COLOR_BLACK)
        end
        local pad = Screen:scaleBySize(BOTTOM_CONTENT_INSET) + self._bottom_padding
        local paint_h = Layout.stackedBottom(self._layout) and self.dimen.h
            or math.max(1, self.dimen.h - pad)
        Items.paint(bb, x + margin, y, math.max(1, self.dimen.w - margin * 2), paint_h,
            self._layout, ctx, {
                face = self._face,
                fgcolor = Blitbuffer.COLOR_BLACK,
                cache = cache,
                stacked = Layout.stackedBottom(self._layout),
                prefix = "bottom:", icons = self._icons,
            })
    end

    return self
end

--- 绘制顶条 / 底条叠加层；替代开关关掉时不画，露出系统原栏。
---@param bb any blitbuffer
---@param x number ReaderView 原点
---@param y number
local function paint(self, bb, x, y)
    local ui = self.ui
    -- 底栏已经做成 widget 塞进 ReaderFooter.footer_content（见 hijackFooter），这里只管顶栏。
    if not drawn(ui, "top") then
        return
    end
    local ctx = liveContext(ui)
    if not ctx then
        return
    end
    local Items = require("features.bars.items")
    local bg = Blitbuffer.COLOR_WHITE
    local cache = { widgets = Bars._paint_widgets, keys = Bars._paint_widget_keys }
    local icons = Layout.icons()

    local header_h, rect = topRect(ui, x, y)
    if not Layout.transparent("top") then bb:paintRect(rect.x, rect.y, rect.w, rect.h, bg) end
    if Layout.divider("top") then
        bb:paintRect(rect.x, rect.y + rect.h - 1, rect.w, 1, Blitbuffer.COLOR_BLACK)
    end
    local margin = Screen:scaleBySize(Layout.BAR_HORIZONTAL_PADDING)
    local top_margin = Screen:scaleBySize(Layout.topMargin())
    Items.paint(
        bb, rect.x + margin, rect.y + top_margin, math.max(1, rect.w - margin * 2), rect.h - top_margin,
        Layout.get("top"), ctx, {
            face = topTextFace(ui.view.footer, header_h),
            fgcolor = Blitbuffer.COLOR_BLACK,
            cache = cache,
            prefix = "top:",
            icons = icons,
            stacked = false,
        }
    )
    -- ReaderView 先画书签折角再画扩展层；额外顶栏高度会盖住折角，需恢复到最上层。
    if ui.view.dogear_visible then ui.view.dogear:paintTo(bb, x, y) end
end

--- ReaderView 每次重绘都调；经 guard 隔离，画坏了只丢状态栏，不带崩阅读页。
---@param bb any blitbuffer
---@param x number
---@param y number
function Bars:paintTo(bb, x, y)
    -- 只画在真实屏幕上。页面预览（缩略图）是把页面渲染到离屏缓冲再缩小，
    -- 那上面不画栏：否则栏的白底会盖进缩略图，预览就成了一片空白。
    if bb ~= Screen.bb then return end
    Guard.paint("bars.paintTo", paint, self, bb, x, y)
end

--- 设备状态变了：重画含动态组件的栏。只在阅读器侧有意义；返回 nil 不吞事件。
---@param plugin BookPlugin
local function onDeviceStateChanged(plugin)
    if plugin.ui.document then
        local started = require("utils.perf").now()
        refreshBars(plugin.ui)
        require("reader.page_diag").record("bars.device", started)
    end
end

--- KOReader 事件。亮度调节由 DeviceListener 发 UpdateFooter，前光开关才发 FrontlightStateChanged。
Bars.events = {
    UpdateFooter = onDeviceStateChanged,
    FrontlightStateChanged = onDeviceStateChanged,
    Charging = onDeviceStateChanged,
    NotCharging = onDeviceStateChanged,
    NetworkConnected = onDeviceStateChanged,
    NetworkDisconnected = onDeviceStateChanged,
    --- 读设置、首次排版之前换上月读要的底栏高度：ReaderTypeset 按 footer:getHeight() 算正文底边距，
    --- ReaderReady 时排版已完成，那时再改高度正文不会让位，底栏压在最后几行上。
    DocSettingsLoad = function(plugin)
        hijackFooter(plugin.ui)
        plugin.ui.view.footer:updateFooterContainer()
    end,
    --- 用户经原生入口（Aa 菜单）开关顶栏时回写偏好；0 = 显示。
    -- 替代系统顶栏时原生页眉恒关（status_line=1 是月读自己设的），不能当成用户关了顶栏。
    SetStatusLine = function(_plugin, status_line)
        if Layout.transparent("top") then return end
        savePreference("book_reader_top_bar", status_line == 0)
    end,
    CloseDocument = function(_plugin)
        Bars:stopClock()
    end,
}

--- 阅读页创建、首绘之前安装。install 用点号调用：冒号会把模块自己绑成 ui。
---@param plugin BookPlugin
function Bars.onReaderReady(plugin)
    local ui = plugin.ui
    ui.view:registerViewModule("book_bars", Bars)
    Bars.install(ui)
    Bars:startClock()
end

-- 扩展点登记（features 加载器 require 本模块时执行一次；见 utils/extension.lua）。
local Ext = require("utils.extension")
Ext.add("reader.doc_settings", function(doc_settings, document) return Bars.injectStatusLine(doc_settings, document) end)
Ext.add("reader.preferences", function(ui) return Bars.applyPreferences(ui) end)

-- ============================================================
-- 类级 patch：ReaderFooter:updateFooterContainer + resetLayout
-- 必须在 ReaderFooter:init 之前生效，模块加载时就 patch 类。
--
-- 语义：月读 bar 是"替代系统底栏"的一套 UI。
--   Layout.replace("bottom") == true  → footer_content = 月读 bar，原生状态栏不显示；
--   Layout.replace("bottom") == false → 完全走原生，patch 直接 return，不碰任何字段。
-- ============================================================

local ReaderFooter = require("apps/reader/modules/readerfooter")
if not ReaderFooter._book_bars_class_patched then
    ReaderFooter._book_bars_class_patched = true

    --- 现在该由月读画底栏吗。文档适不适合和页眉同一套判断（Bars.bottomVisible
    --- 内部走 ui.rolling，PDF / 漫画没有滚动视图）：不适合就完全交回原生，
    --- 不能先把 bar 塞进 footer_content，那样关书前再改主意也晚了。
    ---@param footer table ReaderFooter
    ---@return boolean
    local function shouldReplace(footer)
        if not (Bars.bottomBarPreference() and Layout.replace("bottom")) then return false end
        local ui = footer and footer.ui
        if not ui then return true end
        return Bars.bottomVisible(ui)
    end

    local orig_updateFooterContainer = ReaderFooter.updateFooterContainer
    function ReaderFooter:updateFooterContainer()
        -- 不替代系统底栏：完全走原生，patch 不干预。
        if not shouldReplace(self) then
            return orig_updateFooterContainer(self)
        end

        orig_updateFooterContainer(self)

        local ui = self.ui
        if not ui then return end

        local bar = buildBarWidget(ui)
        if bar then
            self.footer_content = bar
            self.footer_content._book_bars_container = true
            self.footer_positioner[1] = self.footer_content
        end
    end

    local orig_resetLayout = ReaderFooter.resetLayout
    function ReaderFooter:resetLayout(force_reset)
        -- 不替代系统底栏：完全走原生。
        if not shouldReplace(self) then
            return orig_resetLayout(self, force_reset)
        end

        orig_resetLayout(self, force_reset)

        local fc = self.footer_content
        if not (fc and fc._book_bars_container) then return end
        if fc._book_bars_rebuilding then return end

        local ui = self.ui
        if not ui then return end

        fc._book_bars_rebuilding = true
        local bar = buildBarWidget(ui)
        if bar then
            self.footer_content = bar
            self.footer_content._book_bars_container = true
            self.footer_positioner[1] = self.footer_content
            self.dimen = self.footer_positioner:getSize()
        end
        fc._book_bars_rebuilding = nil
    end
end

return Bars
