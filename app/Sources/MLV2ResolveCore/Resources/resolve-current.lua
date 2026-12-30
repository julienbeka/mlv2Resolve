-- SPDX-License-Identifier: GPL-3.0-or-later
-- Reads the open project without changing anything. ROOT and KNOWN are defined by the caller.
-- Output: PROJECT <hex library> <hex name>, then SAME when it is KNOWN, else MOUNT <hex folder> <hex clip folder>
-- for each clip folder of ROOT its media come from and DONE. NO_RESOLVE or NO_PROJECT otherwise.
io.stdout:setvbuf('no')
local r=resolve
if not r then local ok,v=pcall(function() return Resolve() end); if ok then r=v end end
local pm=r and r:GetProjectManager()
if not pm then print('NO_RESOLVE'); return end
local function hex(s) return (tostring(s):gsub('.', function(c) return string.format('%02x', string.byte(c)) end)) end
local d=pm:GetCurrentDatabase()
local project=pm:GetCurrentProject()
local name=project and project:GetName() or ''
if type(d)~='table' or not d.DbName or name=='' then print('NO_PROJECT'); return end
local id=hex((d.DbType or '') .. '|' .. (d.IpAddress or '') .. '|' .. d.DbName) .. ' ' .. hex(name)
print('PROJECT ' .. id)
if id==KNOWN then print('SAME'); return end
local pool=project:GetMediaPool()
local seen={}
local function visit(folder)
  for _,clip in ipairs(folder:GetClipList() or {}) do
    local ok,path=pcall(function() return clip:GetClipProperty('File Path') end)
    if type(path)=='table' then path=path['File Path'] end
    if ok and type(path)=='string' and path:sub(1,#ROOT)==ROOT then
      local mount,dir=path:sub(#ROOT+1):match('^([^/]+)/([^/]+)')
      local key=mount and (mount .. '/' .. dir)
      if key and not seen[key] then seen[key]=true; print('MOUNT ' .. hex(mount) .. ' ' .. hex(dir)) end
    end
  end
  for _,sub in ipairs(folder:GetSubFolderList() or {}) do visit(sub) end
end
local root=pool and pool:GetRootFolder()
if root then visit(root) end
print('DONE')
