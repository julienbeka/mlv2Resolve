-- SPDX-License-Identifier: GPL-3.0-or-later
-- Lists the projects of Resolve's current library, folders included, without opening any.
-- Output: DATABASE <hex identity>, ITEM <hex name> <hex folder>,<hex folder>… ('-' at the root),
-- CURRENT <hex name of the open project>, then LISTED; NO_RESOLVE or ERROR <text> on failure.
io.stdout:setvbuf('no')
local r=resolve
if not r then local ok,v=pcall(function() return Resolve() end); if ok then r=v end end
if not r then print('NO_RESOLVE'); return end
local pm=r:GetProjectManager()
if not pm then print('NO_RESOLVE'); return end
local function hex(s) return (tostring(s):gsub('.', function(c) return string.format('%02x', string.byte(c)) end)) end
local d=pm:GetCurrentDatabase()
if type(d)~='table' or not d.DbName then print('ERROR No Resolve project library is open'); return end
print('DATABASE ' .. hex((d.DbType or '') .. '|' .. (d.IpAddress or '') .. '|' .. d.DbName))
local current=pm:GetCurrentProject()
local currentName=current and current:GetName() or ''
local function walk(path, depth)
  local parts={}
  for i,f in ipairs(path) do parts[i]=hex(f) end
  local folder=#parts>0 and table.concat(parts, ',') or '-'
  for _,name in ipairs(pm:GetProjectListInCurrentFolder() or {}) do
    if name~='' then print('ITEM ' .. hex(name) .. ' ' .. folder) end
  end
  if depth>=8 then return end
  for _,f in ipairs(pm:GetFolderListInCurrentFolder() or {}) do
    if f~='' and pm:OpenFolder(f) then
      path[#path+1]=f
      walk(path, depth+1)
      path[#path]=nil
      pm:GotoParentFolder()
    end
  end
end
local ok,err=pcall(function()
  if not pm:GotoRootFolder() then error('Could not open Resolve project root') end
  walk({}, 0)
  pm:GotoRootFolder()
end)
if not ok then print('ERROR ' .. (tostring(err):gsub('[\r\n]', ' '))); return end
if currentName~='' then print('CURRENT ' .. hex(currentName)) end
print('LISTED')
