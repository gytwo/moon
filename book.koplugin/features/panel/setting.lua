--[[--
快捷面板配置键（settings/panel.lua）与设置：桌面 / 阅读两个面板编辑页，挂在根页对应分组。
编辑行与预览在 features.panel.settings。

@module koplugin.book.features.panel.setting
--]]

local _ = require("gettext")

local Setting = {}

-- 新安装默认启用的动作，顺序即面板顺序。feature 新开关不在这份列表里就保持关闭；已有配置仍保持用户选择。
Setting.defaults = {
    -- 面板整体开关：关掉就不再往菜单里注入对应 Tab（桌面与阅读各自独立）。
    quick_panel_desktop_enabled = true,
    quick_panel_reader_enabled = true,
    quick_panel_plugins = {},
    quick_panel_actions = {
        "night", "wifi", "tasks", "remote", "marketplace", "rotate", "refresh", "screenshot", "frontlight", "autolight", "suspend", "power",
    },
    quick_panel_brightness = true,
    quick_panel_warmth = true,
    quick_panel_reader_actions = { "toc", "auto_toc", "font", "reflow", "highlights", "cache", "bookorbit", "xray", "page_turn", "settings" },
}

--- 桌面 / 阅读面板是否启用；缺省启用。
---@param scope "desktop"|"reader"
---@return boolean
function Setting.enabled(scope)
    local conf = require("utils.settings").get("features.panel")
    if scope == "reader" then return conf.quick_panel_reader_enabled ~= false end
    return conf.quick_panel_desktop_enabled ~= false
end

---@param desktop BookDesktop
---@return BookSettingEntry[]
function Setting.entries(desktop)
    local QuickPanel = require("features.panel.settings")
    local T = require("ffi/util").template
    --- 面板整体开关行：关掉后不再往菜单注入对应 Tab，下拉菜单回到 KOReader 原生。
    ---@param scope "desktop"|"reader"
    ---@param on boolean
    ---@return table
    local function toggleRow(scope, on)
        local key = scope == "reader" and "quick_panel_reader_enabled" or "quick_panel_desktop_enabled"
        return function(iw)
            local Row = require("ui.themes.widgets.row")
            return Row.widget({
                width = iw, icon = "tab",
                title = scope == "reader" and _("启用阅读快捷面板") or _("启用桌面快捷面板"),
                toggle = on,
                callback = function()
                    local MoonSettings = require("utils.settings")
                    local conf = MoonSettings.get("features.panel")
                    conf[key] = not on
                    MoonSettings.save("features.panel", conf)
                    -- 菜单下次打开时按新设置重建；设置页自己也要立刻重画，否则行上的开关看起来没反应。
                    require("features.panel.native").refreshMenus()
                    desktop:updateView()
                end,
            })
        end
    end
    --- 面板整体开关行放最前，后面跟按钮列表，同一个分区里。
    ---@param scope "desktop"|"reader"
    ---@param title string
    ---@return table
    local function section(scope, title)
        local rows = { toggleRow(scope, Setting.enabled(scope)) }
        for _idx, row in ipairs(QuickPanel.rows(scope, desktop)) do rows[#rows + 1] = row end
        return { title = title, rows = rows }
    end
    return {
        {
            id = "desktop", group = "desktop", order = 30,
            icon = "dashboard_customize", title = _("桌面快捷面板"), subtitle = _("面板开关与顺序"),
            status = T(_("已启用 %1 项"), QuickPanel.enabledCount("desktop")), status_on = Setting.enabled("desktop"),
            page = {
                title = _("桌面快捷面板"),
                docs = "/manual/desktop/actions",
                preview = function(width) return QuickPanel.preview("desktop", width) end,
                sections = function() return { section("desktop", _("桌面")) } end,
            },
        },
        {
            id = "reader", group = "reader", order = 40,
            icon = "dashboard_customize", title = _("阅读快捷面板"), subtitle = _("面板按钮与顺序"),
            status = T(_("已启用 %1 项"), QuickPanel.enabledCount("reader")), status_on = Setting.enabled("reader"),
            page = {
                title = _("阅读快捷面板"),
                docs = "/manual/reader/ui/panel",
                preview = function(width) return QuickPanel.preview("reader", width) end,
                sections = function() return { section("reader", _("阅读")) } end,
            },
        },
    }
end

return Setting
