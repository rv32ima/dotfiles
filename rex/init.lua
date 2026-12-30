local rex_inbox = os.getenv("HOME") .. "/.config/rex/rex-inbox.lua"
local f = io.open(rex_inbox, "r")
if f then
  f:close()
  dofile(rex_inbox)
end
