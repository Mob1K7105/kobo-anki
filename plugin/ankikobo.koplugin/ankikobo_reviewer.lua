--[[--
Full-screen review screen: question, "Show answer", then Again/Hard/Good/Easy.

Page-turn buttons work too: either button shows the answer; then the
forward button means Good and the back button means Again.

Speed notes (an e-reader CPU is slow and e-ink refreshes are costly):
- While the question is on screen, the answer side is laid out and drawn
  in the background, so "Show answer" only has to copy a ready bitmap.
- While the answer is on screen, the question of the card that will most
  likely come next (the helper sends it as "upcoming") is drawn the same way.
- Showing the answer refreshes only the area below the title bar.
- Answering a card and fetching the next one is a single request.
- Card changes use the "ui" refresh (fast, no flash); a full flash every
  N cards clears ghosting (N is a setting).
- The title bar is built once; sizes are computed once.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Notification = require("ui/widget/notification")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local logger = require("logger")
local time = require("ui/time")
local T = require("ffi/util").template
local _ = require("gettext")
local Screen = Device.screen

-- Anki's card styles are written for colour screens and web browsers.
-- These make them readable on e-ink and let the font size setting win.
local EINK_CSS = [[
@page { margin: 0; }
body { margin: 0; padding: 0; }
body .card { font-size: 1em !important; color: black !important; background-color: white !important;
             margin-top: 0.6em; line-height: 1.35; }
img { max-width: 100%; height: auto; }
.cloze { font-weight: bold; text-decoration: underline; color: black !important; }
hr#answer { margin: 0.5em 0; }
]]

local RATINGS = { _("Again"), _("Hard"), _("Good"), _("Easy") }
local DEFAULT_FONT_SIZE = 28

-- MuPDF only has generic built-in fonts; Anki's default "arial" would fall
-- back to a serif face, so map it to the built-in sans-serif.
local function fixCss(css)
    return (css or ""):gsub("[Aa][Rr][Ii][Aa][Ll]", "sans-serif")
end

local Reviewer = InputContainer:extend{
    client = nil,
    deck_id = nil,
    deck_name = nil,
    settings = nil,     -- table with font_size, full_refresh_every
    media_dir = nil,
    on_close = nil,
    covers_fullscreen = true,
}

local function clean(html)
    html = html or ""
    -- scripts never run here; type-in answers are not supported
    html = html:gsub("<[sS][cC][rR][iI][pP][tT].-</[sS][cC][rR][iI][pP][tT]>", "")
    html = html:gsub("%[%[type:.-%]%]", "")
    return html
end

function Reviewer:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.answered = 0
    self.can_undo = false
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
            PageForward = { { Device.input.group.PgFwd } },
            PageBack = { { Device.input.group.PgBack } },
        }
    end
    if Device:isTouchDevice() then
        -- Tapping the card shows the answer. Long cards still scroll: the
        -- card widget only lets the tap through when there is nothing to scroll.
        self.ges_events = {
            TapCard = { GestureRange:new{ ges = "tap", range = function() return self.card_region end } },
        }
    end
    self.title_bar = TitleBar:new{
        width = self.dimen.w,
        fullscreen = true,
        with_bottom_line = true,
        title = self.deck_name or _("Anki"),
        subtitle = " ",
        left_icon = "appbar.menu",
        left_icon_tap_callback = function() self:showMenu() end,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }
    -- Every button layout is a single row, so the card area has a fixed size.
    self.buttons_w = self.dimen.w - 2 * Size.padding.default
    local probe = ButtonTable:new{
        width = self.buttons_w,
        buttons = {{ { text = "Ag" } }},
        zero_sep = true,
        show_parent = self,
    }
    self.content_w = self.dimen.w - 2 * Size.padding.large
    self.content_h = self.dimen.h - self.title_bar:getSize().h - probe:getSize().h
        - 3 * Size.padding.default
    probe:free()
    self.card_region = Geom:new{
        x = 0, y = self.title_bar:getSize().h,
        w = self.dimen.w, h = self.content_h + 2 * Size.padding.default,
    }

    -- bound once so it can be unscheduled
    self.prepare_answer = function() self:prepareAnswer() end
    self.prepare_next = function() self:prepareNext() end

    local reply, err = self.client:call({ cmd = "next", deck = self.deck_id })
    if not reply then
        self:showError(err)
        reply = { done = true, counts = {} }
    end
    self:setCard(reply)
end

function Reviewer:showError(err)
    UIManager:show(InfoMessage:new{ text = T(_("Anki: %1"), tostring(err)) })
end

function Reviewer:makeHtml(html, css)
    return ScrollHtmlWidget:new{
        html_body = '<div class="card">' .. clean(html) .. "</div>",
        css = fixCss(css or self.card.css) .. EINK_CSS,
        html_resource_directory = self.media_dir,
        default_font_size = Screen:scaleBySize(self.settings.font_size or DEFAULT_FONT_SIZE),
        width = self.content_w,
        height = self.content_h,
        dialog = self,
    }
end

function Reviewer:dropPrepared()
    UIManager:unschedule(self.prepare_answer)
    if self.prepared then
        self.prepared:free()
        self.prepared = nil
    end
end

--- Lays out and draws the answer side off-screen while the question is shown.
function Reviewer:prepareAnswer()
    local card = self.card
    if not card or card.done or self.showing_answer or self.prepared then return end
    local ok, widget = pcall(self.makeHtml, self, card.answer)
    if not ok then
        logger.warn("ankikobo: could not prepare answer:", widget)
        return
    end
    -- render the bitmap now, so showing it is just a copy
    local box = widget.htmlbox_widget
    if box and box._render then pcall(box._render, box) end
    if self.card == card and not self.showing_answer then
        self.prepared = widget
    else
        widget:free()
    end
end

function Reviewer:dropPreparedNext()
    UIManager:unschedule(self.prepare_next)
    if self.prepared_next then
        self.prepared_next.widget:free()
        self.prepared_next = nil
    end
end

--- While the answer is shown, lays out and draws the question of the card
-- that will most likely come next.
function Reviewer:prepareNext()
    local card = self.card
    local up = card and card.upcoming
    if type(up) ~= "table" or not up.card_id or not self.showing_answer or self.prepared_next then return end
    local ok, widget = pcall(self.makeHtml, self, up.question, up.css)
    if not ok then
        logger.warn("ankikobo: could not prepare next card:", widget)
        return
    end
    local box = widget.htmlbox_widget
    if box and box._render then pcall(box._render, box) end
    if self.card == card and self.showing_answer then
        self.prepared_next = { id = up.card_id, question = up.question, css = up.css, widget = widget }
    else
        widget:free()
    end
end

function Reviewer:setCard(reply)
    self:dropPrepared()
    UIManager:unschedule(self.prepare_next)
    self.card = reply
    self.showing_answer = false
    self.shown_at = time.now()
    self:layout()
    -- a guess that didn't come true
    self:dropPreparedNext()
end

function Reviewer:subtitle()
    local c = (self.card and self.card.counts) or {}
    return T(_("New %1 · Learning %2 · To review %3"), c.new or 0, c.learn or 0, c.review or 0)
end

function Reviewer:buttons()
    if self.card.done then
        return {{
            { text = _("Undo"), enabled = self.can_undo, callback = function() self:undo() end },
            { text = _("Close"), callback = function() self:onClose() end },
        }}
    elseif not self.showing_answer then
        return {{
            { text = _("Show answer"), callback = function() self:showAnswer() end },
        }}
    end
    local row = {}
    local labels = self.card.buttons or {}
    for i, name in ipairs(RATINGS) do
        local label = labels[i] and (name .. "  " .. labels[i]) or name
        table.insert(row, { text = label, callback = function() self:answer(i) end })
    end
    return { row }
end

--- Rebuilds the screen. below_title: only the card and buttons changed.
function Reviewer:layout(below_title)
    local old = self.html_widget
    self.html_widget = nil
    self.title_bar:setSubTitle(self:subtitle(), true)

    local content
    if self.card.done then
        content = CenterContainer:new{
            dimen = Geom:new{ w = self.content_w, h = self.content_h },
            TextBoxWidget:new{
                text = _("Congratulations! You have finished this deck for now.\n\nSync to send your reviews to AnkiWeb."),
                face = Font:getFace("infofont"),
                width = math.floor(self.content_w * 0.8),
                alignment = "center",
            },
        }
    elseif self.showing_answer and self.prepared then
        self.html_widget = self.prepared
        self.prepared = nil
        content = self.html_widget
    elseif not self.showing_answer and self.prepared_next
            and self.prepared_next.id == self.card.card_id
            and self.prepared_next.question == self.card.question
            and self.prepared_next.css == self.card.css then
        self.html_widget = self.prepared_next.widget
        self.prepared_next = nil
        content = self.html_widget
    else
        self.html_widget = self:makeHtml(self.showing_answer and self.card.answer or self.card.question)
        content = self.html_widget
    end
    if old then old:free() end

    self[1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        width = self.dimen.w,
        height = self.dimen.h,
        VerticalGroup:new{
            align = "center",
            self.title_bar,
            FrameContainer:new{
                bordersize = 0,
                padding = 0,
                padding_left = Size.padding.large,
                padding_right = Size.padding.large,
                padding_top = Size.padding.default,
                padding_bottom = Size.padding.default,
                content,
            },
            ButtonTable:new{
                width = self.buttons_w,
                buttons = self:buttons(),
                zero_sep = true,
                show_parent = self,
            },
        },
    }

    -- "ui" is quick and doesn't flash; flash every N cards to clear ghosting
    local every = self.settings.full_refresh_every or 6
    local mode = "ui"
    if every > 0 and self.answered > 0 and self.answered % every == 0 and not self.showing_answer then
        mode = "flashui"
    end
    local region = self.dimen
    if below_title then
        region = Geom:new{ x = 0, y = self.card_region.y, w = self.dimen.w, h = self.dimen.h - self.card_region.y }
    end
    UIManager:setDirty(self, function() return mode, region end)

    -- background work, after this screen has been painted
    if not self.card.done then
        UIManager:tickAfterNext(self.showing_answer and self.prepare_next or self.prepare_answer)
    end
end

function Reviewer:showAnswer()
    if self.card.done or self.showing_answer then return end
    UIManager:unschedule(self.prepare_answer)
    self.showing_answer = true
    self:layout(true)
end

function Reviewer:answer(rating)
    if self.card.done or not self.showing_answer then return end
    local ms = time.to_ms(time.since(self.shown_at))
    local reply, err = self.client:call({
        cmd = "answer",
        deck = self.deck_id,
        card = self.card.card_id,
        rating = rating,
        ms = ms,
    })
    if not reply then
        self:showError(err)
        -- the queue may have moved on (e.g. a sync); reload the next card
        reply = self.client:call({ cmd = "next", deck = self.deck_id }) or { done = true, counts = {} }
    else
        self.answered = self.answered + 1
        self.can_undo = true
    end
    self:setCard(reply)
end

function Reviewer:undo()
    local reply, err = self.client:call({ cmd = "undo", deck = self.deck_id })
    if not reply then
        self.can_undo = false
        UIManager:show(Notification:new{ text = tostring(err) })
        return
    end
    UIManager:show(Notification:new{ text = _("Undone") })
    self:setCard(reply)
end

function Reviewer:changeFontSize(delta)
    self.settings.font_size = math.max(12, math.min(60, (self.settings.font_size or DEFAULT_FONT_SIZE) + delta))
    G_reader_settings:saveSetting("ankikobo", self.settings)
    self:dropPrepared()
    self:dropPreparedNext()
    self:layout()
end

function Reviewer:showMenu()
    local dialog
    local function item(text, action, enabled)
        return { text = text, enabled = enabled, callback = function()
            UIManager:close(dialog)
            action()
        end }
    end
    local rows = {
        { item(_("Undo last answer"), function() self:undo() end, self.can_undo) },
    }
    if Device:hasFrontlight() then
        table.insert(rows, { item(_("Brightness and warmth"), function() Device:showLightDialog() end) })
    end
    table.insert(rows, {
        item(_("Smaller text"), function() self:changeFontSize(-2) end),
        item(_("Larger text"), function() self:changeFontSize(2) end),
    })
    table.insert(rows, { item(_("Close"), function() self:onClose() end) })
    dialog = ButtonDialog:new{ title = self.deck_name, buttons = rows }
    UIManager:show(dialog)
end

function Reviewer:onTapCard()
    if self.card and not self.card.done and not self.showing_answer then
        self:showAnswer()
        return true
    end
end

function Reviewer:onPageForward()
    if self.card.done then return true end
    if self.showing_answer then self:answer(3) else self:showAnswer() end
    return true
end

function Reviewer:onPageBack()
    if self.card.done then return true end
    if self.showing_answer then self:answer(1) else self:showAnswer() end
    return true
end

function Reviewer:onClose()
    self:dropPrepared()
    self:dropPreparedNext()
    if self.html_widget then
        self.html_widget:free()
        self.html_widget = nil
    end
    UIManager:close(self, "flashui")
    if self.on_close then self.on_close(self.answered) end
    return true
end

return Reviewer
