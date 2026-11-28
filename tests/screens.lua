-- Renders the plugin's screens with KOReader's real widgets into PNG files.
local U = arg[1]
require("setupkoenv")
G_defaults = require("luadefaults"):open()
local DataStorage = require("datastorage")
G_reader_settings = require("luasettings"):open(DataStorage:getDataDir() .. "/settings.reader.lua")
G_reader_settings:saveSetting("screen_dpi", 300)
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local Screen = Device.screen
package.path = os.getenv("PLUGIN") .. "/?.lua;" .. package.path
local Client = require("ankikobo_client")
local Reviewer = require("ankikobo_reviewer")
local client = Client:new{ plugin_dir = U .. "/plugin", data_dir = U .. "/data", socket_path = U .. "/test.sock" }
local decks = assert(client:call({ cmd = "decks" }))
local t0 = os.clock()
local r = Reviewer:new{
    client = client, deck_id = decks.decks[1].id, deck_name = decks.decks[1].name,
    settings = { font_size = 28, full_refresh_every = 6 },
    media_dir = U .. "/data/collection.media",
}
local function shot(name)
    Screen.bb:fill(require("ffi/blitbuffer").COLOR_WHITE)
    local t = os.clock()
    r:paintTo(Screen.bb, 0, 0)
    print(string.format("%-10s paint %.1f ms", name, (os.clock() - t) * 1000))
    Screen.bb:writePNG(U .. "/" .. name .. ".png")
end
shot("1-question")
local t = os.clock(); r:prepareAnswer(); print(string.format("prepare answer (background) %.1f ms", (os.clock() - t) * 1000))
t = os.clock(); r:showAnswer(); print(string.format("show answer (layout) %.1f ms", (os.clock() - t) * 1000))
shot("2-answer")
r:answer(3)
shot("3-next")
r:showAnswer() -- not prepared: measures the slow path
shot("4-answer2")
r:answer(1)
for i = 1, 6 do if r.card.done then break end r:showAnswer(); r:answer(3) end
shot("5-later")
r:onClose()
client:stop()
print("ok")
