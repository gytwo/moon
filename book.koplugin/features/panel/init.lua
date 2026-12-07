--[[--
快捷面板：把桌面 / 阅读面板 Tab 注入 KOReader 原生顶部菜单。

实现在 `native.lua`；桌面其它模块（顶栏、夜间模式、设置页）直接 require 子模块，不经这里。

另外把面板里的常用动作登记成 KOReader 系统动作（`book_qp_*`），这样「手势管理」里
能直接绑到手势 / 快捷键上。所有动作走同一个事件 `BookQuickAction`，用 arg 区分。

@module koplugin.book.features.panel
--]]

require("l10n").apply()
local _ = require("gettext")

local Panel = {}

--- 要暴露成系统动作的面板动作：面板 registry 的 id + 显示标题。
--- title 统一带「月读：」前缀；general / reader 按动作实际能力标定。
--- 只列固定条目，不遍历 registry——内置动作一大堆，全暴露到手势列表里太长。
local DISPATCHER_ACTIONS = {
    { id = "remote",           title = _("月读：远程管理"),     general = true },
    { id = "toc",              title = _("月读：目录"),         reader = true },
    { id = "push_progress",    title = _("月读：上传进度"),     reader = true },
    { id = "pull_progress",    title = _("月读：拉取进度"),     reader = true },
    { id = "reload_chapter",   title = _("月读：重载章节"),     reader = true },
    { id = "bookorbit",        title = _("月读：BookOrbit"),    general = true },
    { id = "xray",             title = _("月读：X-Ray"),        reader = true },
    { id = "settings",         title = _("月读：阅读设置"),     reader = true },
    { id = "reviews_show",     title = _("月读：显示段评"),     reader = true },
    -- v0.7.3 有「关联书源 / 拉取微信评论 / 拉取番茄段评」三个独立开关，
    -- v0.8.3 并成一个 reviews_link，这里跟着收成一个。
    { id = "reviews_link",     title = _("月读：关联书源"),     reader = true },
    { id = "ai_report",        title = _("月读：读书报告"),     reader = true },
    { id = "ai_ask",           title = _("月读：问书"),         reader = true },
    { id = "typeset",          title = _("月读：排版"),         reader = true },
    { id = "bilingual",        title = _("月读：翻译"),         reader = true },
    { id = "underline",        title = _("月读：正文横线"),     reader = true },
    { id = "cache",            title = _("月读：缓存"),         reader = true },
}

--- 注册所有月读快捷面板动作为系统动作。
local function registerDispatcherActions()
    local Dispatcher = require("dispatcher")
    for _idx, item in ipairs(DISPATCHER_ACTIONS) do
        local opts = {
            category = "none",
            event    = "BookQuickAction",
            arg      = item.id,
            title    = item.title,
        }
        if item.reader then
            opts.reader = true
        else
            opts.general = true
        end
        Dispatcher:registerAction("book_qp_" .. item.id, opts)
    end
end

--- 该动作是否要求正在阅读文档。
---@param id string
---@return boolean
local function requiresDocument(id)
    for _idx, item in ipairs(DISPATCHER_ACTIONS) do
        if item.id == id then return item.reader == true end
    end
    return false
end

---@param plugin BookPlugin
function Panel.onCreate(plugin)
    require("features.panel.native").onCreate(plugin.ui)
    registerDispatcherActions()
    require("dispatcher"):registerAction("book_close_to_desktop", {
        category = "none",
        event = "BookCloseToDesktop",
        title = _("退出阅读回到月读"),
        reader = true,
    })
    -- 关闭桌面：把月读桌面关掉，交还给 FM。
    require("dispatcher"):registerAction("book_close_desktop", {
        category = "none",
        event = "BookCloseDesktop",
        title = _("月读：关闭桌面"),
        general = true,
    })
end

Panel.events = {
    ---@param plugin BookPlugin
    BookCloseToDesktop = function(plugin)
        if not plugin.ui.document then return false end
        require("desktop.reader_exit").closeToDesktop(plugin.ui)
        return true
    end,

    --- 系统动作统一入口：arg 为面板动作 id。
    ---@param plugin BookPlugin
    ---@param arg string|nil
    BookQuickAction = function(plugin, arg)
        if not arg then return false end
        local Registry = require("features.panel.actions.registry")
        local action = Registry.get(arg)
        if not action then return false end

        if requiresDocument(arg) and not (plugin.ui and plugin.ui.document) then
            return false
        end

        if action.scope == "reader" then
            require("features.panel.reader").executeAction(arg, plugin.ui, {})
        else
            require("features.panel.desktop").executeAction(arg, {})
        end
        return true
    end,

    --- 关闭月读桌面。
    --- 关之前必须把底下的 FM 目录还原成书库：FM 平时停在 ko-empty（启动时为了不列
    --- 整个书库而改的），关掉桌面后它就成了用户看到的界面，不还原就会落在空文件夹里。
    --- 设置页的「关闭桌面」也是这么做的（见 desktop/pages/setting/maintenance.lua 的 closeRow）。
    ---@param plugin BookPlugin
    BookCloseDesktop = function(plugin)
        local Desktop = require("desktop")
        local desktop = plugin.desktop
        if not desktop then
            -- 阅读页触发时桌面挂在 FM 实例上，换个实例去找。
            local FileManager = require("apps/filemanager/filemanager")
            local host = Desktop.hostPlugin(FileManager.instance) or Desktop.hostPlugin(plugin.ui)
            desktop = host and host.desktop
        end
        if not desktop then return false end
        Desktop.releaseFileManager()
        desktop:onClose()
        return true
    end,
}

---@param plugin BookPlugin
function Panel.onReaderReady(plugin)
    require("features.panel.native").onCreate(plugin.ui, { reader = true })
end

-- 扩展点登记（features 加载器 require 本模块时执行一次；见 utils/extension.lua）。
local Ext = require("utils.extension")
Ext.add("quickpanel.show", function(scope) return require("features.panel.native").show(scope) end)
require("features.panel.side_pages")
Ext.add("topbar.light_percent", function(kind) return require("features.panel.desktop").lightPercent(kind) end)

return Panel
