--[[--
Anki for KOReader: review your Anki decks and sync with AnkiWeb.

The heavy lifting (scheduling, rendering, AnkiWeb sync) is done by
bin/ankikobo, a small program built from Anki's own Rust code.

@module koplugin.ankikobo
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local JSON = require("json")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

-- these must be required now: the plugin folder is only on the Lua path
-- while the plugin is being loaded
local Client = require("ankikobo_client")
local Reviewer = require("ankikobo_reviewer")

local AnkiKobo = WidgetContainer:extend{
    name = "ankikobo",
    is_doc_only = false,
}

-- The NickelMenu shortcut creates AUTOSTART_MARKER and starts KOReader: the
-- deck list opens right away, and closing it exits back to the Kobo home
-- screen. The marker is used up on start, so if KOReader later restarts
-- itself (menu > Restart), it comes back as plain KOReader, not as Anki.
-- The shortcut also passes the empty folder anki/launch, so KOReader starts
-- its file browser there instead of opening the last book or building the
-- library's cover grid behind the deck list (a lot of work on an e-reader).
local AUTOSTART_MARKER = "/tmp/ankikobo-autostart"
local LAUNCH_DIR_SUFFIX = "/anki/launch"

--- True once per KOReader start, and only right after the shortcut was used.
local function takeAutostartMarker()
    local mtime = lfs.attributes(AUTOSTART_MARKER, "modification")
    if not mtime then return false end
    os.remove(AUTOSTART_MARKER)
    -- a marker left behind by a start that never got this far is ignored
    return os.time() - mtime < 120
end

-- main.lua runs once per KOReader process, so this is decided once
local launched_from_shortcut = takeAutostartMarker()
local autostart_done = false

local function isLaunchDir(path)
    return path and path:sub(-#LAUNCH_DIR_SUFFIX) == LAUNCH_DIR_SUFFIX
end

--- KOReader remembers the folder it was started in as its last folder; when
-- that is the launch folder, put the user's own back (recorded whenever
-- KOReader closes normally).
local function restoreLastDir()
    if isLaunchDir(G_reader_settings:readSetting("lastdir")) then
        local own = G_reader_settings:readSetting("ankikobo_lastdir")
        if own then
            G_reader_settings:saveSetting("lastdir", own)
        else
            G_reader_settings:delSetting("lastdir")
        end
    end
end

function AnkiKobo:init()
    self.data_dir = DataStorage:getFullDataDir() .. "/anki"
    util.makePath(self.data_dir .. "/launch")
    self.settings = G_reader_settings:readSetting("ankikobo", {})
    self.settings.font_size = self.settings.font_size or 28
    self.settings.full_refresh_every = self.settings.full_refresh_every or 6
    self.client = Client:new{ plugin_dir = self.path, data_dir = self.data_dir }
    self.ui.menu:registerToMainMenu(self)
    restoreLastDir()
    if launched_from_shortcut and not autostart_done then
        autostart_done = true
        -- The shortcut normally started the helper already, before KOReader
        -- (it has been opening the collection meanwhile). If not (older
        -- shortcut), start it now. A leftover socket from a crash is fine:
        -- the first request finds nobody listening and starts a helper.
        if lfs.attributes(self.client.socket_path, "mode") ~= "socket" then
            self.client:spawn(true)
        end
        -- Before KOReader's first paint: the file browser behind is never
        -- drawn, so the e-ink screen refreshes once instead of twice.
        UIManager:nextTick(function()
            self:showDecks({ exit_on_close = true })
        end)
    else
        -- e.g. KOReader restarted itself after a shortcut start: it was given
        -- the launch folder again, so show the home folder instead.
        -- (The file browser registers itself after its plugins load.)
        UIManager:nextTick(function() self:leaveLaunchDir() end)
    end
end

--- If the file browser shows the (empty) launch folder, go to the home folder.
function AnkiKobo:leaveLaunchDir()
    local FileManager = require("apps/filemanager/filemanager")
    local fm = FileManager.instance
    if fm and fm.file_chooser and isLaunchDir(fm.file_chooser.path) then
        local home = G_reader_settings:readSetting("home_dir")
            or require("apps/filemanager/filemanagerutil").getDefaultDir()
        fm.file_chooser:changeToPath(home)
    end
end

--- Leaves KOReader; when started from Nickel this returns to the Kobo home screen.
function AnkiKobo:exitToKobo()
    self.client:stop()
    UIManager:broadcastEvent(Event:new("Exit"))
end

function AnkiKobo:saveSettings()
    G_reader_settings:saveSetting("ankikobo", self.settings)
end

function AnkiKobo:addToMainMenu(menu_items)
    menu_items.ankikobo = {
        text = _("Anki"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Review flashcards"),
                callback = function() self:showDecks() end,
            },
            {
                text = _("Sync with AnkiWeb"),
                callback = function() self:sync() end,
            },
            {
                text_func = function()
                    local name = self.settings.username
                    return name and T(_("AnkiWeb account: %1"), name) or _("Log in to AnkiWeb")
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    if self.settings.username then
                        self:confirmLogout(touchmenu_instance)
                    else
                        self:showLogin(function() touchmenu_instance:updateItems() end)
                    end
                end,
                separator = true,
            },
            {
                text_func = function()
                    return T(_("Card text size: %1"), self.settings.font_size)
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new{
                        title_text = _("Card text size"),
                        value = self.settings.font_size,
                        value_min = 12,
                        value_max = 60,
                        default_value = 28,
                        callback = function(spin)
                            self.settings.font_size = spin.value
                            self:saveSettings()
                            touchmenu_instance:updateItems()
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    local n = self.settings.full_refresh_every
                    return n > 0 and T(_("Full screen refresh: every %1 cards"), n)
                        or _("Full screen refresh: never")
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new{
                        title_text = _("Full refresh every N cards"),
                        info_text = _("Clears e-ink ghosting. 0 = never."),
                        value = self.settings.full_refresh_every,
                        value_min = 0,
                        value_max = 50,
                        default_value = 6,
                        callback = function(spin)
                            self.settings.full_refresh_every = spin.value
                            self:saveSettings()
                            touchmenu_instance:updateItems()
                        end,
                    })
                end,
                separator = true,
            },
            {
                text = _("About"),
                keep_menu_open = true,
                callback = function() self:showAbout() end,
            },
        },
    }
end

function AnkiKobo:showError(err)
    logger.warn("ankikobo: error shown:", err)
    UIManager:show(InfoMessage:new{ text = T(_("Anki: %1"), tostring(err)) })
end

---------------------------------------------------------------- account

function AnkiKobo:showLogin(done)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Log in to AnkiWeb"),
        fields = {
            { text = self.settings.username or "", hint = _("AnkiWeb email") },
            { text = "", hint = _("Password"), text_type = "password" },
        },
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Log in"), is_enter_default = true, callback = function()
                local fields = dialog:getFields()
                local username, password = util.trim(fields[1] or ""), fields[2] or ""
                if username == "" or password == "" then
                    UIManager:show(Notification:new{ text = _("Enter your email and password") })
                    return
                end
                UIManager:close(dialog)
                NetworkMgr:runWhenOnline(function()
                    local msg = InfoMessage:new{ text = _("Logging in…") }
                    UIManager:show(msg)
                    UIManager:forceRePaint()
                    local reply, err = self.client:call({
                        cmd = "login", username = username, password = password,
                    }, 60)
                    UIManager:close(msg)
                    if not reply then
                        self:showError(err)
                        return
                    end
                    self.settings.username = reply.username
                    self:saveSettings()
                    if done then done() end
                    UIManager:show(ConfirmBox:new{
                        text = _("Logged in. Download your cards from AnkiWeb now?"),
                        ok_text = _("Sync"),
                        ok_callback = function() self:sync() end,
                    })
                end)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function AnkiKobo:confirmLogout(touchmenu_instance)
    UIManager:show(ConfirmBox:new{
        text = _("Log out of AnkiWeb? Your cards stay on this device, but they won't sync until you log in again."),
        ok_text = _("Log out"),
        ok_callback = function()
            self.client:call({ cmd = "logout" })
            self.settings.username = nil
            self:saveSettings()
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    })
end

---------------------------------------------------------------- sync

--- Runs a sync request in a subprocess so the screen stays responsive.
function AnkiKobo:runSync(req, done)
    -- start the helper here, not inside the subprocess
    local _ping, err = self.client:call({ cmd = "ping" })
    if err then
        self:showError(err)
        return
    end
    Trapper:wrap(function()
        local completed, result = Trapper:dismissableRunInSubprocess(function()
            local reply, call_err = self.client:call(req, 3600)
            return JSON.encode(reply or { error = call_err })
        end, _("Syncing with AnkiWeb…\n\nThe first sync downloads all your cards and images, which can take a few minutes."), true)
        if not completed then
            UIManager:show(InfoMessage:new{
                text = _("The sync keeps running in the background. Wait a moment before reviewing."),
            })
            return
        end
        local ok, reply = pcall(JSON.decode, result or "", JSON.decode.simple)
        if not ok or type(reply) ~= "table" then
            logger.warn("ankikobo: unexpected sync result:", result)
            reply = { error = _("unexpected reply from the sync") }
        end
        -- never fail silently: this runs in a coroutine, where an error
        -- would just vanish
        local done_ok, done_err = pcall(done, reply)
        if not done_ok then
            self:showError(T(_("internal error after sync: %1"), tostring(done_err)))
        end
    end)
end

function AnkiKobo:sync(after)
    if not self.settings.username then
        self:showLogin()
        return
    end
    NetworkMgr:runWhenOnline(function()
        self:runSync({ cmd = "sync" }, function(reply) self:afterSync(reply, after) end)
    end)
end

function AnkiKobo:afterSync(reply, after)
    if reply.error then
        local e = tostring(reply.error)
        if e:find("not logged in") or e:find("password was incorrect") then
            -- AnkiWeb no longer accepts the saved key: log in again
            self.settings.username = nil
            self:saveSettings()
        end
        self:showError(reply.error)
    elseif reply.full_sync_required then
        self:askFullSync(reply, after)
        return
    else
        local text = reply.kind == "full-download" and _("Downloaded your collection from AnkiWeb.")
            or reply.kind == "full-upload" and _("Uploaded your collection to AnkiWeb.")
            or _("Synced with AnkiWeb.")
        if reply.server_message and reply.server_message ~= "" then
            text = text .. "\n\n" .. reply.server_message
        end
        if reply.media_error then
            text = text .. "\n\n" .. T(_("Images and media did not fully sync: %1"), reply.media_error)
            UIManager:show(InfoMessage:new{ text = text })
        else
            UIManager:show(Notification:new{ text = text })
        end
    end
    if after then after() end
end

function AnkiKobo:askFullSync(reply, after)
    local dialog
    local buttons = {}
    if reply.download_ok then
        table.insert(buttons, {{
            text = _("Download from AnkiWeb"),
            callback = function()
                UIManager:close(dialog)
                UIManager:show(ConfirmBox:new{
                    text = _("Replace the cards on this Kobo with the ones on AnkiWeb? Reviews done here since the last sync will be lost."),
                    ok_text = _("Download"),
                    ok_callback = function()
                        self:runSync({ cmd = "sync", full_download = true },
                            function(r) self:afterSync(r, after) end)
                    end,
                })
            end,
        }})
    end
    if reply.upload_ok then
        table.insert(buttons, {{
            text = _("Upload to AnkiWeb"),
            callback = function()
                UIManager:close(dialog)
                UIManager:show(ConfirmBox:new{
                    text = _("Replace everything on AnkiWeb with this Kobo's cards? Changes made on AnkiDroid or other devices since the last sync will be lost there."),
                    ok_text = _("Upload"),
                    ok_callback = function()
                        self:runSync({ cmd = "sync", full_upload = true },
                            function(r) self:afterSync(r, after) end)
                    end,
                })
            end,
        }})
    end
    table.insert(buttons, {{ text = _("Cancel"), callback = function() UIManager:close(dialog) end }})
    dialog = ButtonDialog:new{
        title = _("AnkiWeb and this Kobo can't be merged automatically. Which copy do you want to keep?"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------- decks

local function flatten(decks, level, out)
    for _i, d in ipairs(decks or {}) do
        table.insert(out, {
            text = string.rep("\u{2003}", level) .. d.name,
            mandatory = T("%1 · %2 · %3", d.new, d.learn, d.review),
            dim = (d.new + d.learn + d.review) == 0 or nil,
            deck = d,
        })
        flatten(d.children, level + 1, out)
    end
end

function AnkiKobo:deckItems()
    local reply, err
    if self.client:send({ cmd = "ping" }, 0.5) then
        reply, err = self.client:call({ cmd = "decks" })
    else
        -- the helper is starting (or has to be started): show that
        local msg = InfoMessage:new{ text = _("Opening Anki…") }
        UIManager:show(msg)
        UIManager:forceRePaint()
        reply, err = self.client:call({ cmd = "decks" })
        UIManager:close(msg)
    end
    if not reply then return nil, err end
    local items = {
        { text = _("⟳ Sync with AnkiWeb"), action = "sync", bold = true },
    }
    local decks = {}
    flatten(reply.decks, 0, decks)
    for _i, item in ipairs(decks) do table.insert(items, item) end
    return items, nil, #decks
end

function AnkiKobo:showDecks(opts)
    opts = opts or {}
    local items, err, count = self:deckItems()
    if not items then
        UIManager:show(InfoMessage:new{
            text = T(_("Anki: %1"), tostring(err)),
            -- from the shortcut: back to the Kobo once the message is read
            dismiss_callback = opts.exit_on_close and function() self:exitToKobo() end or nil,
        })
        return
    end
    if count == 0 or (count == 1 and items[2].deck.name == "Default" and items[2].dim) then
        if not self.settings.username then
            UIManager:show(ConfirmBox:new{
                text = _("There are no cards on this Kobo yet. Log in to AnkiWeb to download your decks?"),
                ok_text = _("Log in"),
                ok_callback = function() self:showLogin() end,
                cancel_callback = function()
                    if opts.exit_on_close then self:exitToKobo() end
                end,
            })
            return
        end
    end
    local menu
    menu = Menu:new{
        title = _("Anki"),
        subtitle = _("New · Learning · To review"),
        item_table = items,
        title_bar_left_icon = "appbar.menu",
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        onMenuSelect = function(_menu, item)
            if item.action == "sync" then
                self:sync(function() self:refreshDecks(menu) end)
            elseif item.deck then
                self:review(item.deck, function() self:refreshDecks(menu) end)
            end
            return true
        end,
        close_callback = function()
            UIManager:close(menu)
            if opts.exit_on_close then self:exitToKobo() end
        end,
    }
    menu.onLeftButtonTap = function()
        local dialog
        local buttons = {}
        if Device:hasFrontlight() then
            table.insert(buttons, {{ text = _("Brightness and warmth"), callback = function()
                UIManager:close(dialog)
                Device:showLightDialog()
            end }})
        end
        if opts.exit_on_close then
            -- from the shortcut: the full KOReader, instead of going home
            table.insert(buttons, {{ text = _("Open KOReader"), callback = function()
                UIManager:close(dialog)
                opts.exit_on_close = false
                UIManager:close(menu)
                self:leaveLaunchDir()
            end }})
            table.insert(buttons, {{ text = _("Back to Kobo home"), callback = function()
                UIManager:close(dialog)
                UIManager:close(menu)
                self:exitToKobo()
            end }})
        end
        if #buttons == 0 then return true end
        dialog = ButtonDialog:new{ buttons = buttons }
        UIManager:show(dialog)
        return true
    end
    UIManager:show(menu)
end

function AnkiKobo:refreshDecks(menu)
    local items, err = self:deckItems()
    if not items then
        self:showError(err)
        return
    end
    menu:switchItemTable(nil, items, -1)
end

function AnkiKobo:review(deck, on_close)
    UIManager:show(Reviewer:new{
        client = self.client,
        deck_id = deck.id,
        deck_name = deck.name,
        settings = self.settings,
        media_dir = self.data_dir .. "/collection.media",
        on_close = on_close,
    })
end

---------------------------------------------------------------- misc

function AnkiKobo:showAbout()
    local v = self.client:call({ cmd = "version" }) or {}
    local s = self.client:call({ cmd = "status" }) or {}
    UIManager:show(InfoMessage:new{
        text = T(_("Anki for KOReader\n\nHelper %1, built from Anki %2.\nCards on this device: %3\nData folder: %4"),
            v.ankikobo or "?", v.anki or "?", s.cards or "?", self.data_dir),
    })
end

-- Close the collection cleanly before the device sleeps.
function AnkiKobo:onSuspend()
    self.client:stop()
end

function AnkiKobo:rememberLastDir()
    local lastdir = G_reader_settings:readSetting("lastdir")
    if lastdir and not isLaunchDir(lastdir) then
        G_reader_settings:saveSetting("ankikobo_lastdir", lastdir)
    end
end

function AnkiKobo:onExit()
    self:rememberLastDir()
    self.client:stop()
end

-- KOReader is closing (exit, USB connection, switching reader/file browser):
-- make sure the collection is closed before anything else touches the files.
function AnkiKobo:onCloseWidget()
    self:rememberLastDir()
    self.client:stop()
end

return AnkiKobo
