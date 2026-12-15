--[[--
段评列表：标题栏 + 原句引用 + 段评卡片，按卡片实际高度分页；翻到已加载内容末页时自动续拉。
缺省全屏。设置「显示方式」为小窗时改成居中卡片（宽度同其它弹窗，高度为屏高的 72%），带遮罩，点卡片外关闭。
标题栏左侧 [✦] 是「AI 归纳」（已加载到段评且 AI 已配置才有，见 digest.lua）。

  +-------------------------------+
  | [✦]  段评 · 共 321 条    [×]  |
  |-------------------------------|
  | ❝ 圣人对节帅的品位……          |
  |                               |
  | 👤 悠闲        👍 992 2025-… |
  | 学习了，先说别人想听的……      |
  | ----------------------------- |
  | 👤 包子铺      👍 403 2024-… |
  | ……                            |
  | 3 条回复                       |
  | [<]          2 / 5+       [>] |
  +-------------------------------+
有回复数、且属主源实现了 paragraphReviewRepliesAsync 或附带 reply_preview 时，卡片底部那行点开回复页
（同一张表，引用换成这条评论）。回复页不再往下开。楼中楼写在正文前缀「回复 某人：」。
长按一条评论，把已定位的原句划线、评论正文存成自己的笔记（见 save.lua）。回复页沿用原句坐标。

@module koplugin.book.features.reviews.sheet
--]]

require("l10n").apply()

local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Theme = require("ui.themes")
local Box = require("ui.themes.widgets.box")
local Icon = require("ui.themes.widgets.icon")
local Image = require("ui.themes.widgets.image")
local Modal = require("ui.themes.widgets.modal")
local Pager = require("ui.themes.widgets.pager")
local Text = require("ui.themes.widgets.text")
local TitleBar = require("ui.themes.widgets.titlebar")
local T = require("ffi/util").template
local _ = require("gettext")

local QUOTE_LINES = 6
local MAX_THUMBS = 3
local IMAGE_HEADERS = { Referer = "https://fanqienovel.com/" }
--- 小窗高度占屏高的比例。宽度用标准弹窗宽，翻页时尺寸不变。
local WINDOW_HEIGHT = 0.72

--- 全屏查看段评配图；按比例缩进屏幕（不拉变形），点任意处或返回键退出。
---@param picture { url: string, headers?: table<string, string> }
local function showImage(picture)
    local viewer = Modal:new{ covers_fullscreen = true, close_on_tap = true }
    local image = Image.widget{
        src = picture.url,
        headers = picture.headers or IMAGE_HEADERS,
        width = viewer.dimen.w,
        height = viewer.dimen.h,
        stretch = true,
    }
    viewer.close_callback = function() image[1]:cancel() end
    viewer:setPanel(Box:new{
        style = { bg = viewer.theme.color.page },
        width = viewer.dimen.w,
        height = viewer.dimen.h,
        image,
    })
    viewer:show()
end

---@class ReviewSheetItem: ParagraphReview
---@field time integer|string
---@field likes number|nil
---@field grade number|nil

---@class ReviewSheet : BookThemeModal
---@field identity BookIdentity
---@field spot { range: string, text: string, total: integer, inline_images?: table }
---@field reply_page boolean|nil 打开的是某条评论的回复，而不是段评本身
---@field passage { pos0: string, pos1: string }|nil 回复页保留的原句坐标，存笔记用。不能叫 anchor，那是弹窗定位。
---@field reply_preview ParagraphReview[]|nil 直接显示已有预览，不请求或假造完整回复分页
---@field snapshot ReviewSheetItem[]|nil 整书评论首批，只做本地排版翻页
---@field lead ReviewSheetItem[]|nil 先摆出来的条目（自己的笔记），后面照常续拉段评
---@field title string|nil 整书评论标题
---@field items (ParagraphReview|ReviewSheetItem)[]
---@field cards table[] 按 items 下标缓存的卡片
---@field pages { [1]: integer, [2]: integer }[] 每页的 items 起止下标
---@field page integer
---@field max_idx integer|string
---@field more boolean
---@field loaded boolean 首批已到
---@field job { cancel: fun() }|nil
---@field generation integer 请求代号；关闭 / 重载后过期回调不得 refresh 或 close
---@field closed boolean|nil 已关闭，回调不得再碰控件
---@field turn_after_load boolean 用户在末页点了下一页，续拉回来后翻过去
local Sheet = Modal:extend{
    covers_fullscreen = true,
    identity = nil,
    spot = nil,
}

--- 按当前显示方式定面板尺寸。全屏铺满；小窗是居中卡片，正文区先扣边框、标题栏和翻页条。
function Sheet:measure()
    local t = self.theme
    local window = not self.covers_fullscreen
    self.frame = window and Theme.px(t.dialog.border or 0) or 0
    self.pad = Theme.px(t.space.lg)
    self.panel_w = window and Modal.dialogWidth() or self.dimen.w
    self.panel_h = window and math.floor(self.dimen.h * WINDOW_HEIGHT) or self.dimen.h
    local inner = self.panel_w - self.frame * 2
    self.inner_w = inner - self.pad * 2
    self.body_h = math.max(1, self.panel_h - self.frame * 2 - TitleBar.height()
        - Theme.px(t.control.height) - self.pad * 2)
end

function Sheet:init()
    self.covers_fullscreen = require("utils.settings").get("features.reviews").display ~= "window"
    Modal.init(self)
    -- 上滑翻页：下滑已被 Modal 用作关闭，上滑这一侧空着正好给翻页（全屏和小窗都可用）。
    -- 只在关闭方向是下滑时注册，反之（用户把关闭设成上滑）上滑要留给关闭。
    self._swipe_paging = self._swipe_direction == "south"
    if self._swipe_paging then
        self.ges_events.SwipeSheetPage = {
            require("ui/gesturerange"):new{ ges = "swipe", range = self.dimen },
        }
    end
    self:measure()
    -- 标题按来源区分（「微信读书 · 段评」「番茄小说 · 段评」），让用户知道这些评论从哪来。
    -- 源没在注册表里（比如扩展源被停用）时 source_label 留 nil，标题退回通用「段评」。
    local source_id = self.identity and self.identity.source_id
    local meta = source_id and require("source.registry").meta(source_id) or nil
    self.source_label = meta and meta.name or nil
    self.items, self.cards, self.page, self.max_idx = self.snapshot or self.reply_preview or {}, {}, 1, 0
    -- lead：先摆出来的几条（自己的笔记），但它不顶替段评，后面照样联网续拉。
    if self.lead then
        local merged = {}
        for _idx, item in ipairs(self.lead) do merged[#merged + 1] = item end
        for _idx, item in ipairs(self.items) do merged[#merged + 1] = item end
        self.items = merged
    end
    self.loaded = self.snapshot ~= nil or self.reply_preview ~= nil
    self.more = not (self.snapshot ~= nil or self.reply_preview ~= nil)
    if self.loaded then self.total = self.spot.total end
    self.closed = false
    self.generation = (self.generation or 0) + 1
    self.close_callback = function()
        self.closed = true
        self.generation = (self.generation or 0) + 1
        if self.job then self.job.cancel() end
        self.job = nil
    end
    self:paginate()
    self:rebuild()
    self:load()
end

--- 这张面板仍接受该次请求的回调。同步完成、重入、关闭后的迟到回调都走这里。
---@param gen integer|nil 发起请求时的 generation；缺省只看 closed
---@return boolean
function Sheet:alive(gen)
    if self.closed then return false end
    if gen ~= nil and self.generation ~= gen then return false end
    return true
end

--- 横线分隔（引用竖条也用它）。
---@param w number
---@param h number
---@param color integer 灰度令牌
---@return table
local function rule(w, h, color)
    return LineWidget:new{ background = Blitbuffer.Color8(color), dimen = Geom:new{ w = w, h = h } }
end

--- 正文字体（原句与评论共用），按设置的缩放百分比放大主题正文字号。
---@return table face
function Sheet:bodyFace()
    local pct = require("utils.settings").get("features.reviews").font_scale
    return Text.face("body", math.floor(self.theme.font.body * pct / 100 + 0.5))
end

---@return table
function Sheet:quote()
    if self.quote_widget then return self.quote_widget end
    local t = self.theme
    local gap = Theme.px(t.space.sm)
    local mark = Icon.widget{ name = "format_quote", size = t.control.icon, color = Blitbuffer.Color8(t.color.faint) }
    local text = Text.box("body", self.spot.text, self.inner_w - mark:getSize().w - gap,
        { color = t.color.muted, max_lines = QUOTE_LINES, transparent = true, face = self:bodyFace(),
            emoji = true, inline_images = self.spot.inline_images })
    self.quote_widget = VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            align = "top",
            mark,
            HorizontalSpan:new{ width = gap },
            text,
        },
        VerticalSpan:new{ width = Theme.px(t.space.lg) },
    }
    return self.quote_widget
end

--- 卡片之间的分隔高度。
---@return number
function Sheet:gap()
    local t = self.theme
    return Theme.px(t.space.md) * 2 + Theme.px(t.row.divider)
end

--- 存笔记用的原文坐标。回复页沿用打开它的那句；书评、章末没有定位过则为 nil。
---@return table|nil
function Sheet:located()
    local spot = self.passage
    if type(spot) ~= "table" then spot = self.spot end
    if type(spot) ~= "table" then return nil end
    if type(spot.pos0) ~= "string" or spot.pos0 == "" then return nil end
    if type(spot.pos1) ~= "string" or spot.pos1 == "" then return nil end
    return spot
end

--- 长按评论：原文划线，评论正文写入笔记。结果用提示告诉用户。
---@param item ParagraphReview|ReviewSheetItem
function Sheet:saveComment(item)
    local text = require("features.reviews.save").comment(self:located() or self.spot, item)
    require("ui.themes.widgets.toast"):new{ text = text, timeout = 2 }:show()
end

--- 点按点赞数：先本地翻转并原地更新计数，源实现了 reviewLikeAsync 就同步平台，
--- 平台报错回滚计数并提示。
---@param item ParagraphReview|ReviewSheetItem
---@param text table|nil 点赞计数文字控件（原地更新用）
function Sheet:toggleLike(item, text)
    local liked = item.liked == true
    item.liked = not liked
    item.likes = math.max(0, (item.likes or 0) + (liked and -1 or 1))
    if text and text.setText then text:setText(tostring(item.likes)) end
    ---@type table|nil 提供 reviewLikeAsync 的源（ParagraphReviewSource）才有点赞同步
    local source = self.identity and self.identity.source
    if not (source and type(source.reviewLikeAsync) == "function") then return end
    local id = type(item.id) == "string" and item.id or nil
    if not id or id == "" then return end
    -- 第二个参数是翻转前的旧状态（is_unlike）：旧值 true = 这次是取消点赞。
    source:reviewLikeAsync(id, liked, function(ok, err)
        if ok then return end
        item.liked = liked
        item.likes = math.max(0, (item.likes or 0) + (liked and 1 or -1))
        if text and text.setText then text:setText(tostring(item.likes)) end
        require("ui.themes.widgets.toast"):new{ text = err or _("点赞失败"), timeout = 2 }:show()
    end)
end

--- 第 i 条段评的卡片；正文过长截到可用高度内，点按卡片分页查看完整正文。长按存成笔记。
---@param i integer
---@param avail number|nil 卡片所在页的可用高度（第一页要先扣掉引用）；缺省按整页算。
--- 只由 paginate 在分页时首建卡片，缓存后不要再换 avail 调用。
---@return table
function Sheet:card(i, avail)
    if self.cards[i] then return self.cards[i] end
    local t, w = self.theme, self.inner_w
    local item = self.items[i]
    local faint = Blitbuffer.Color8(t.color.faint)
    local gap = Theme.px(t.space.sm)
    local meta = HorizontalGroup:new{ align = "center" }
    if item.grade and not item.reply_to then
        meta[#meta + 1] = Text.line("caption", _("评分") .. " " .. item.grade, { color = t.color.faint })
        meta[#meta + 1] = HorizontalSpan:new{ width = gap }
    elseif item.likes then
        -- 点赞数可点按切换（源实现了 reviewLikeAsync 才同步平台）。
        local like_label = Icon.label{ name = "thumb_up", text = tostring(item.likes), size = t.font.body,
            color = faint, font_size = t.font.caption }
        local like_text = like_label.text_widget
        meta[#meta + 1] = require("ui.themes.widgets.tap").wrap(like_label, function()
            self:toggleLike(item, like_text)
        end)
        meta[#meta + 1] = HorizontalSpan:new{ width = gap }
    end
    local value = item.time
    local time
    if type(value) == "string" then
        time = value
    else
        time = os.date("%Y-%m-%d", value) --[[@as string]]
    end
    meta[#meta + 1] = Text.line("caption", time, { color = t.color.faint })
    local avatar = Icon.widget{ name = "account_circle", size = t.font.title + 3,
        color = Blitbuffer.Color8(t.color.muted) }
    local fixed = avatar:getSize().w + gap + meta:getSize().w + gap
    local author = Text.line("body", item.author, { bold = true, width = w - fixed })
    local head = HorizontalGroup:new{
        align = "center",
        avatar,
        HorizontalSpan:new{ width = gap },
        author,
        HorizontalSpan:new{ width = w - fixed + gap - author:getSize().w },
        meta,
    }
    local space = Theme.px(t.space.xs)
    local pics = self:thumbs(item.images or {})
    local pics_h = pics and pics:getSize().h + space or 0
    local face = self:bodyFace()
    local body = item.content
    if type(item.reply_to) == "string" and item.reply_to ~= "" then
        body = T(_("回复 %1：%2"), item.reply_to, item.content)
    end
    local reviews = require("utils.settings").get("features.reviews")
    local replies_pos = reviews and reviews.replies_pos or "left"
    local replies = self:replyLine(item)
    local replies_h = replies and replies:getSize().h + space or 0
    local content = Text.box("body", body, w, { transparent = true, face = face,
        emoji = true, inline_images = item.inline_images })
    local room = (avail or self.body_h) - head:getSize().h - space - pics_h - replies_h
    local truncated = content:getSize().h > room
    if truncated then
        local lines = math.max(1, math.floor(room / content:getLineHeight()))
        content:free()
        content = Text.box("body", body, w, { max_lines = lines, transparent = true, face = face,
            emoji = true, inline_images = item.inline_images })
    end
    local card = VerticalGroup:new{ align = "left", head, VerticalSpan:new{ width = space }, content }
    if pics then
        card[#card + 1] = VerticalSpan:new{ width = space }
        card[#card + 1] = pics
    end
    if replies then
        if replies_pos == "right" then
            card[#card + 1] = HorizontalGroup:new{
                HorizontalSpan:new{ width = w - replies:getSize().w },
                replies,
            }
        else
            card[#card + 1] = VerticalSpan:new{ width = space }
            card[#card + 1] = replies
        end
    end
    local card_body = card
    self.cards[i] = require("ui.themes.widgets.tap").wrap(card_body,
        truncated and function()
            require("ui.themes.widgets.text_viewer"):new{
                title = (self.title or self.source_label or _("段评")) .. " · " .. item.author,
                text = body,
                emoji = true,
                inline_images = item.inline_images,
                fullscreen = self.covers_fullscreen ~= false,
            }:show()
        end or nil,
        function() self:saveComment(item) end)
    return self.cards[i]
end

--- 评论配图缩略图一行（固定方块，保证分页高度可算）；至多 MAX_THUMBS 张，多出的在末尾标张数。
--- 尺寸按「这一行实际放几张」分宽度，再与「正文区高度 1/3」取小：图是评论的正文内容之一，
--- 正文字号的两三倍才看得清，所以高度上限不再按 1/5 压；只有一张图时几乎占满整行。
---@param images { url: string, headers?: table<string, string> }[]
---@return table|nil
function Sheet:thumbs(images)
    if #images == 0 then return nil end
    local t = self.theme
    local gap = Theme.px(t.space.sm)
    local shown = math.min(#images, MAX_THUMBS)
    -- 超过 MAX_THUMBS 时行尾还要放一个「共 N 张」，宽度里先把它让出来。
    local reserve = #images > MAX_THUMBS and Text.line("caption", T(_("共 %1 张"), #images),
        { color = t.color.faint }):getSize().w + gap or 0
    local size = math.min(math.floor((self.inner_w - gap * (shown - 1) - reserve) / shown),
        math.floor(self.body_h / 3))
    local row = HorizontalGroup:new{ align = "center" }
    for n = 1, math.min(#images, MAX_THUMBS) do
        if n > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
        local image = images[n]
        row[#row + 1] = require("ui.themes.widgets.tap").wrap(
            Image.widget{ src = image.url, headers = image.headers or IMAGE_HEADERS, width = size, height = size },
            function() showImage(image) end)
    end
    if #images > MAX_THUMBS then
        row[#row + 1] = HorizontalSpan:new{ width = gap }
        row[#row + 1] = Text.line("caption", T(_("共 %1 张"), #images), { color = t.color.faint })
    end
    return row
end

--- 回复入口；完整接口优先，否则明确显示已有预览的数量。
---@param item ParagraphReview|ReviewSheetItem
---@return table|nil
function Sheet:replyLine(item)
    local source = self.identity and self.identity.source --[[@as ParagraphReviewSource|nil]]
    local full = source and source.paragraphReviewRepliesAsync
    local preview = not full and item.reply_preview
    if self.reply_page or (item.replies or 0) <= 0 or not (full or (preview and #preview > 0)) then
        return nil
    end
    local label = preview and T(_("回复预览（%1/%2）"), #preview, item.replies) or T(_("%1 条回复"), item.replies)
    local line = Text.line("caption", label, { color = self.theme.color.muted })
    return require("ui.themes.widgets.tap").wrap(line, function()
        Sheet.openReplies(self.identity, item, self:located())
    end)
end

--- 按卡片高度贪心分页；首页先放原句，首条按扣掉引用后的剩余高度截断，
--- 避免长段评整条被挤到第二页、第一页只剩引用。
function Sheet:paginate()
    local pages, first, used = {}, 1, self:quote():getSize().h
    for i = 1, #self.items do
        local h = self:card(i, i == 1 and self.body_h - used or nil):getSize().h
        if i > first then h = h + self:gap() end
        if used > 0 and used + h > self.body_h then
            pages[#pages + 1] = { first, i - 1 }
            first, used = i, 0
            h = self:card(i):getSize().h
        end
        used = used + h
    end
    pages[#pages + 1] = { first, #self.items }
    self.pages = pages
end

function Sheet:rebuild()
    local t = self.theme
    local w, pad = self.panel_w - self.frame * 2, self.pad
    local inner_h = self.panel_h - self.frame * 2
    local body = VerticalGroup:new{ align = "left" }
    if self.page == 1 then body[#body + 1] = self:quote() end
    local range = self.pages[self.page]
    if #self.items == 0 then
        body[#body + 1] = Icon.label{ name = "forum", text = self.loaded
            and (self.snapshot and _("暂无书评") or self.reply_page and _("暂无回复") or _("暂无评论"))
            or (self.reply_page and _("正在加载回复…") or _("正在加载评论…")),
            size = t.control.icon, color = Blitbuffer.Color8(t.color.faint),
            face = "cfont", font_size = t.font.body, gap = Theme.px(t.space.sm) }
    end
    for i = range[1], range[2] do
        if i > range[1] then
            body[#body + 1] = VerticalSpan:new{ width = Theme.px(t.space.md) }
            body[#body + 1] = rule(self.inner_w, Theme.px(t.row.divider), t.color.rule)
            body[#body + 1] = VerticalSpan:new{ width = Theme.px(t.space.md) }
        end
        body[#body + 1] = self:card(i)
    end
    local pages = #self.pages
    local can_digest = not self.snapshot and #self.items > 0 and require("ai").isConfigured()
    -- 标题：有来源名就「微信读书 · 段评 · 共 N 条」，认不出来源时退回「段评 · 共 N 条」。
    -- 带了自己的笔记时改成「笔记 + 段评」：笔记固定一条，段评条数按来源报的数。
    local label = self.source_label
    local lead_count = self.lead and #self.lead or 0
    local review_title, review_title_loaded
    if label then
        review_title, review_title_loaded = T(_("%1 · 段评"), label), T(_("%1 · 段评 · 共 %2 条"), label, self.total)
    else
        review_title, review_title_loaded = _("段评"), T(_("段评 · 共 %1 条"), self.total)
    end
    if lead_count > 0 then
        local reviewed = lead_count + (tonumber(self.total) or 0)
        if label then
            review_title = T(_("%1 · 笔记 + 段评"), label)
            review_title_loaded = T(_("%1 · 笔记 + 段评 · 共 %2 条"), label, reviewed)
        else
            review_title = _("笔记 + 段评")
            review_title_loaded = T(_("笔记 + 段评 · 共 %1 条"), reviewed)
        end
    end
    -- 副标题：这条内容取自哪个后端、哪个平台（聚合书源会返回「大灰狼 · 番茄小说」）。
    -- 源没实现 originLabel 就不显示，别的源行为不变。
    local subtitle
    local src = self.identity and self.identity.source
    if src and type(src.originLabel) == "function" then
        local ok, text = pcall(src.originLabel, src, self.identity)
        if ok and type(text) == "string" and text ~= "" then subtitle = text end
    end
    -- 点标题切换段评来源：源自己实现 toggleOrigin（返回 true 表示真的切了），
    -- 切完重开这一个段评窗口，标题/副标题跟着更新。
    local title_callback
    if src and type(src.toggleOrigin) == "function" and src.originLabel then
        title_callback = function()
            local ok, changed = pcall(src.toggleOrigin, src, self.identity)
            if not ok or not changed then return end
            local spot = self.spot
            self:dismiss()
            require("ui/uimanager"):nextTick(function()
                Sheet:new{
                    identity = self.identity,
                    spot = spot,
                    lead = self.lead,
                    max_idx = 0,
                }:show()
            end)
        end
    end
    local bar = TitleBar.widget({
        width = w,
        title = self.title or self.reply_preview and T(_("回复预览（%1/%2）"), #self.items, self.total) or self.reply_page
            and (self.loaded and T(_("回复 · 共 %1 条"), self.total) or _("回复"))
            or (self.loaded and review_title_loaded or review_title),
        subtitle = subtitle,
        title_callback = title_callback,
        left_icon = can_digest and "auto_awesome" or nil,
        left_callback = can_digest and function()
            require("features.reviews.digest").run(self.spot.text, self.items)
        end or nil,
        right_icon = "close",
        right_callback = function() self:dismiss() end,
    })
    local content = HorizontalGroup:new{
        HorizontalSpan:new{ width = pad },
        VerticalGroup:new{ align = "left", VerticalSpan:new{ width = pad }, body },
    }
    self:setPanel(Box:new{
        style = self.covers_fullscreen and { bg = t.color.page } or t.dialog,
        width = self.panel_w,
        height = self.panel_h,
        VerticalGroup:new{
            align = "left",
            bar,
            content,
            VerticalSpan:new{ width = math.max(0, inner_h - bar:getSize().h - content:getSize().h
                - Theme.px(t.control.height)) },
            Pager.widget({
                width = w,
                page = self.page,
                pages = pages + (self.more and self.loaded and 1 or 0),
                cycle = not self.more,
                title = string.format("%d / %d%s", self.page, pages, self.more and "+" or ""),
                range = self.dimen,
                on_page = function(page) self:turn(page - self.page) end,
            }),
        },
    })
end

function Sheet:refresh()
    if self.closed then return end
    local Perf = require("utils.perf")
    local started_at = Perf.now()
    self:rebuild()
    Perf.slow("reviews.sheet page " .. self.page, started_at)
    UIManager:setDirty(self, "ui")
end

--- 拉下一批并追加；在线取最新、离线读缓存，没缓存又没网时源立即回错。
--- 只在出问题时写日志：正常拉取一次也不写，否则每点一处就是一串。
function Sheet:load()
    if self.closed or self.job or not self.more then return end
    local logger = require("utils.log")
    local gen = self.generation
    local Toast = require("ui.themes.widgets.toast")
    local source = self.identity.source --[[@as ParagraphReviewSource]]
    if self.reply_page and not source.paragraphReviewRepliesAsync then
        logger.warn("book.reviews sheet no replies method", tostring(self.identity.source_id))
        if not self:alive(gen) then return end
        Toast:new{ text = _("无法获取回复"), timeout = 2 }:show()
        self.turn_after_load = false
        if not self.loaded then self:close() end
        return
    end
    local fetch = self.reply_page and source.paragraphReviewRepliesAsync or source.paragraphReviewPageAsync
    -- 源没有这个方法：以前这里会直接对 nil 调 pcall，报「attempt to call a nil value」，
    -- 那时这一步还没进 pcall，异常一路炸出去，面板就停在「正在加载」。
    if type(fetch) ~= "function" then
        logger.warn("book.reviews sheet no method", tostring(self.identity.source_id),
            "replies", tostring(self.reply_page == true))
        Toast:new{ text = self.reply_page and _("无法获取回复") or _("无法获取评论"), timeout = 2 }:show()
        self.turn_after_load = false
        if not self.loaded then self:close() end
        return
    end
    local done = false
    --- 源的实现报错时当请求失败收尾：回调等不到的话，面板会一直停在「正在加载评论…」。
    ---@param err string|nil
    local function failed(err)
        done = true
        logger.warn("book.reviews sheet load failed", tostring(self.identity.source_id),
            "range", tostring(self.spot and self.spot.range), "err", tostring(err))
        if not self:alive(gen) then return end
        self.job = nil
        Toast:new{ text = err or (self.reply_page and _("无法获取回复") or _("无法获取评论")), timeout = 2 }:show()
        self.turn_after_load = false
        if not self.loaded then self:close() end
    end
    local ok, job = pcall(fetch, source, self.identity, self.spot.range, self.max_idx,
        function(page, err)
            done = true
            if not self:alive(gen) then return end
            self.job = nil
            if not page then return failed(err) end
            local total = page.total or self.total or self.spot.total
            if not self.loaded then self.spot.total = total end
            for _idx, item in ipairs(page.items) do self.items[#self.items + 1] = item end
            self.loaded, self.total, self.max_idx = true, total, page.max_idx
            self.more = page.more
            self:paginate()
            if self.turn_after_load and self.page < #self.pages then self.page = self.page + 1 end
            self.turn_after_load = false
            self:refresh()
        end)
    if not ok then return failed(tostring(job)) end
    if not self:alive(gen) then
        if job then job.cancel() end
        return
    end
    if not done then self.job = job end
end

--- 翻页；到末页时预取下一批，越过末页则等续拉回来再翻。
---@param dir integer 1 或 -1
function Sheet:turn(dir)
    local target = self.page + dir
    if target < 1 then return end
    if target > #self.pages then
        if not self.more then return end
        self.turn_after_load = true
        self:load()
        return
    end
    self.page = target
    if self.page == #self.pages then self:load() end
    self:refresh()
end

--- 上滑翻到下一页。到末页且还有更多时由 turn 续拉，拉回来自动翻过去。
--- 回复页、已关闭、以及末页没有更多时直接交还给 Modal（它会按关闭方向判，非关闭方向放行）。
---@param _arg any
---@param ges table
---@return boolean
function Sheet:onSwipeSheetPage(_arg, ges)
    if not self._swipe_paging or self.closed then return false end
    if ges.direction ~= "north" then return false end
    -- 回复预览是同一屏里的一组列表，不翻页。
    if self.reply_preview or self.snapshot then return false end
    if self.page >= #self.pages and not self.more then return false end
    self:turn(1)
    return true
end

--- 打开某句的段评；在线取最新，离线且没缓存由源立即回错。
---@param identity BookIdentity 章会话身份（属主源提供 paragraphReviewPageAsync）
---@param spot { range: string, text: string, total: integer, heading?: string }
---@param opts { snapshot: ReviewSheetItem[]|nil, lead: ReviewSheetItem[]|nil, title: string|nil }|nil
---   snapshot：不走网络，直接显示这批条目（自己的笔记用它，内容在本地就有）
---   lead：先摆出来但**不**顶替段评，后面照常续拉（同一句既有笔记又有段评时用）
function Sheet.open(identity, spot, opts)
    opts = opts or {}
    Sheet:new{
        identity = identity,
        spot = spot,
        title = opts.title or spot.heading,
        snapshot = opts.snapshot,
        lead = opts.lead,
    }:show()
end

--- 打开某条评论的回复。range 带评论 id，引用是这条评论的正文。
---@param identity BookIdentity
---@param item ParagraphReview
---@param passage { pos0: string, pos1: string }|nil 原句坐标，回复也能存成同一处笔记
function Sheet.openReplies(identity, item, passage)
    local source = identity.source --[[@as ParagraphReviewSource]]
    Sheet:new{
        identity = identity,
        reply_page = true,
        passage = passage,
        reply_preview = not source.paragraphReviewRepliesAsync and item.reply_preview or nil,
        spot = { range = item.id, text = item.content, total = item.replies, inline_images = item.inline_images },
    }:show()
end

return Sheet
