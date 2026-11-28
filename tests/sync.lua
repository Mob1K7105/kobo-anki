-- Plugin login + first sync exactly as on the device (Trapper subprocess), against a local sync server.
local U, S = arg[1], arg[2]
require("setupkoenv")
G_defaults = require("luadefaults"):open()
local DataStorage = require("datastorage")
G_reader_settings = require("luasettings"):open(S .. "/settings.reader.lua")
G_reader_settings:saveSetting("screen_dpi", 300)
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local plugin_dir = os.getenv("PLUGIN")
package.path = plugin_dir .. "/?.lua;" .. package.path
DataStorage.getFullDataDir = function() return S .. "/kohome" end
require("ui/network/manager").runWhenOnline = function(_, f) f() end
local shown = {}
local orig_show = UIManager.show
UIManager.show = function(self, w, ...)
    local t = w.text or w.title
    if t then print("SHOWN [" .. (w.name or w.id or "?") .. "]: " .. tostring(t):gsub("\n", " / ")); table.insert(shown, w) end
    return orig_show(self, w, ...)
end
local AnkiKobo = dofile(plugin_dir .. "/main.lua")
AnkiKobo.path = U .. "/plugin"
local p = AnkiKobo:new{ ui = { menu = { registerToMainMenu = function() end } } }
-- login the way the dialog does it, but to the local server
local r, e = p.client:call({ cmd = "login", username = "test", password = "secret", server = "http://127.0.0.1:27701/" }, 60)
print("login:", r and r.ok, e)
p.settings.username = "test"; p:saveSettings()
local orig_after = p.afterSync
p.afterSync = function(self, reply, after) io.stdout:write("afterSync reply: ", require("json").encode(reply), "\n"); io.stdout:flush(); return orig_after(self, reply, after) end
io.stdout:flush(); local logger = require("logger"); logger:setLevel(logger.levels.dbg)
local Trapper = require("ui/trapper")
local orig_d = Trapper.dismissableRunInSubprocess
Trapper.dismissableRunInSubprocess = function(...)
    io.stdout:write("TRAP enter, coroutine: ", tostring(coroutine.running()), "\n"); io.stdout:flush()
    local a, b = orig_d(...)
    io.stdout:write("TRAP leave: ", tostring(a), " ", tostring(b), "\n"); io.stdout:flush()
    return a, b
end
local orig_wrap = Trapper.wrap
Trapper.wrap = function(self, f) io.stdout:write("TRAP wrap\n"); io.stdout:flush(); return orig_wrap(self, function() local ok, err = pcall(f); if not ok then io.stdout:write("TRAP ERROR: ", tostring(err), "\n"); io.stdout:flush() end end) end
p:sync()
io.stdout:write("queue after sync(): ", #UIManager._task_queue, "\n"); io.stdout:flush()
for _ = 1, 600 do UIManager:_checkTasks(); ffiutil.usleep(50000) end
local s = p.client:call({ cmd = "status" })
print("cards on 'Kobo' after sync:", s and s.cards)
p.client:stop()
-- error paths
local r2, e2 = p.client:call({ cmd = "login", username = "test", password = "wrong", server = "http://127.0.0.1:27701/" }, 60)
print("ERRCASE wrong password ->", e2)
local f = io.open(S .. "/kohome/anki/auth.json"); local a = f:read("*a"); f:close()
f = io.open(S .. "/kohome/anki/auth.json", "w"); f:write((a:gsub('"hkey":"[^"]*"', '"hkey":"bogus"'))); f:close()
p:sync()
for _ = 1, 100 do UIManager:_checkTasks(); ffiutil.usleep(50000) end
p.client:stop()
