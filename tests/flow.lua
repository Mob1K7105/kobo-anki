-- End-to-end plugin flow with KOReader's real code: shortcut start, deck list,
-- reviewing with background preparation, timings. Runs headless.
local U = arg[1]
require("setupkoenv")
G_defaults = require("luadefaults"):open()
local DataStorage = require("datastorage")
G_reader_settings = require("luasettings"):open(DataStorage:getDataDir() .. "/settings.reader.lua")
G_reader_settings:saveSetting("screen_dpi", 300)
G_reader_settings:saveSetting("ankikobo", { username = "you@example.com" })
G_reader_settings:saveSetting("lastdir", "/mnt/onboard/.adds/koreader/anki/launch")
G_reader_settings:saveSetting("ankikobo_lastdir", "/mnt/onboard/Aldrin, Buzz")
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local Screen = Device.screen
local time = require("ui/time")
local plugin_dir = os.getenv("PLUGIN")
package.path = plugin_dir .. "/?.lua;" .. package.path
os.execute("touch /tmp/ankikobo-autostart")   -- what the NickelMenu entry does
local AnkiKobo = dofile(plugin_dir .. "/main.lua")
AnkiKobo.path = U .. "/plugin"
-- point the plugin at the test collection before init runs
local DS = require("datastorage")
DS.getFullDataDir = function() return U .. "/kohome" end
os.execute("mkdir -p " .. U .. "/kohome/anki && cp " .. U .. "/data3/collection.anki2 " .. U .. "/kohome/anki/")

local t0 = time.now()
local p = AnkiKobo:new{ ui = { menu = { registerToMainMenu = function() end } } }
print("lastdir restored to:", G_reader_settings:readSetting("lastdir"))
-- run the scheduled autostart (nextTick) like the main loop would
for _ = 1, 3 do UIManager:_checkTasks() end
local top = UIManager._window_stack[#UIManager._window_stack].widget
print(string.format("deck list up after %.0f ms (incl. helper start): %s, %d items",
    time.to_ms(time.since(t0)), top.title, #top.item_table))
top:onMenuSelect(top.item_table[3])
local r = UIManager._window_stack[#UIManager._window_stack].widget
print("reviewing:", r.deck_name)

local function settle() for _ = 1, 4 do UIManager:_checkTasks() end end
local reused, total, slow = 0, 0, {}
for i = 1, 20 do
    settle()                          -- background: prepare answer
    local ta = time.now()
    r:showAnswer()
    r:paintTo(Screen.bb, 0, 0)
    show_ms = (show_ms or 0) + time.to_ms(time.since(ta))
    settle()                          -- background: prepare next question
    local expected = r.prepared_next and r.prepared_next.widget
    local t = time.now()
    r:answer(3)
    r:paintTo(Screen.bb, 0, 0)
    local ms = time.to_ms(time.since(t))
    total = total + 1
    if expected and r.html_widget == expected then reused = reused + 1 end
    table.insert(slow, ms)
end
table.sort(slow)
print(string.format("next question reused from background: %d/%d; rating -> next card ready: median %.1f ms", reused, total, slow[math.floor(#slow / 2) + 1]))
-- same measurement with background work disabled, for comparison
r.prepare_next = function() end
r.prepare_answer = function() end
slow = {}
local show2 = 0
for i = 1, 20 do
    local ts = time.now()
    r:showAnswer()
    r:paintTo(Screen.bb, 0, 0)
    show2 = show2 + time.to_ms(time.since(ts))
    local t = time.now()
    r:answer(3)
    r:paintTo(Screen.bb, 0, 0)
    table.insert(slow, time.to_ms(time.since(t)))
end
table.sort(slow)
print(string.format("show answer incl. paint, with background prep: avg %.1f ms", show_ms / 20))
print(string.format("without background preparation: rating -> next card ready median %.1f ms; show answer avg %.1f ms", slow[math.floor(#slow / 2) + 1], show2 / 20))
r:onClose()
p.client:stop()
print("ok")
