-- Shortcut start, then a KOReader restart, then a stale marker: each as a
-- fresh load of main.lua (= a new KOReader process).
local U = arg[1]
require("setupkoenv")
G_defaults = require("luadefaults"):open()
local DataStorage = require("datastorage")
G_reader_settings = require("luasettings"):open(DataStorage:getDataDir() .. "/settings.reader.lua")
G_reader_settings:saveSetting("screen_dpi", 300)
G_reader_settings:saveSetting("ankikobo", { username = "you@example.com" })
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local plugin_dir = os.getenv("PLUGIN")
package.path = plugin_dir .. "/?.lua;" .. package.path
DataStorage.getFullDataDir = function() return U .. "/kohome" end
local MARKER = "/tmp/ankikobo-autostart"
local LAUNCH = "/mnt/onboard/.adds/koreader/anki/launch"
G_reader_settings:saveSetting("ankikobo_lastdir", "/mnt/onboard/Aldrin, Buzz")
G_reader_settings:saveSetting("home_dir", "/mnt/onboard")

-- stand-in for the file browser KOReader shows behind the plugin
local FileManager = require("apps/filemanager/filemanager")
local moved_to
local function fakeFM()
    moved_to = nil
    FileManager.instance = { file_chooser = { path = LAUNCH, changeToPath = function(self, p) moved_to = p; self.path = p end } }
end

local function newProcess(label)
    G_reader_settings:saveSetting("lastdir", LAUNCH)   -- what showFiles(launch) does
    fakeFM()
    local AnkiKobo = dofile(plugin_dir .. "/main.lua")
    AnkiKobo.path = U .. "/plugin"
    local depth = #UIManager._window_stack
    local p = AnkiKobo:new{ ui = { menu = { registerToMainMenu = function() end } } }
    for _ = 1, 3 do UIManager:_checkTasks() end
    local opened = #UIManager._window_stack > depth
    local top = opened and UIManager._window_stack[#UIManager._window_stack].widget
    print(string.format("%-28s deck list opened: %-5s | browser moved to: %-14s | lastdir: %s | marker left: %s",
        label, tostring(opened and top.title == "Anki"), tostring(moved_to),
        G_reader_settings:readSetting("lastdir"), tostring(io.open(MARKER) ~= nil)))
    if opened then UIManager:close(top) end
    p.client:stop()
end

os.execute("touch " .. MARKER)
newProcess("1. shortcut start:")
newProcess("2. KOReader restart:")
os.execute("touch -d '10 minutes ago' " .. MARKER)
newProcess("3. stale marker:")
os.remove(MARKER)
newProcess("4. normal KOReader start:")
