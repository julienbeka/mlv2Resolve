-- SPDX-License-Identifier: GPL-3.0-or-later
-- Brings back online the media of the open project that Resolve loaded before their shoot was mounted.
-- Paths do not change: each offline clip is relinked to the folder it already points to. The project is not saved.
-- ROOTS (mounted folders, with a trailing slash) and PROJECT (its identity) are defined by the caller.
-- Output: PROGRESS <folder> <folders> lines, and OTHER when another project is open, BUSY while rendering, else RELINKED <clips back online> <clips still offline>.
io.stdout:setvbuf('no')
local r=resolve
if not r then local ok,v=pcall(function() return Resolve() end); if ok then r=v end end
local pm=r and r:GetProjectManager()
if not pm then print('NO_RESOLVE'); return end
local function hex(s) return (tostring(s):gsub('.', function(c) return string.format('%02x', string.byte(c)) end)) end
local d=pm:GetCurrentDatabase()
local project=pm:GetCurrentProject()
if type(d)~='table' or not d.DbName or not project then print('OTHER'); return end
if hex((d.DbType or '') .. '|' .. (d.IpAddress or '') .. '|' .. d.DbName) .. ' ' .. hex(project:GetName())~=PROJECT then print('OTHER'); return end
if project:IsRenderingInProgress() then print('BUSY'); return end
local pool=project:GetMediaPool()
local function property(clip,name)
  local ok,v=pcall(function() return clip:GetClipProperty(name) end)
  if type(v)=='table' then v=v[name] end
  return ok and type(v)=='string' and v or ''
end
local folders,order={},{}
local function visit(folder)
  for _,clip in ipairs(folder:GetClipList() or {}) do
    local path=property(clip,'File Path')
    for _,root in ipairs(ROOTS) do
      if path:sub(1,#root)==root and property(clip,'Online Status')=='Offline' then
        local dir=path:match('^(.*)/[^/]*$')
        if not folders[dir] then folders[dir]={}; order[#order+1]=dir end
        table.insert(folders[dir],clip)
        break
      end
    end
  end
  for _,sub in ipairs(folder:GetSubFolderList() or {}) do visit(sub) end
end
local root=pool and pool:GetRootFolder()
if root then visit(root) end
local online,offline=0,0
-- One call per folder: a single call for all of them searches the whole mount for every clip (10 times slower).
-- Each takes about half a second; PROGRESS keeps the caller from timing out.
for i,dir in ipairs(order) do
  print('PROGRESS ' .. i .. ' ' .. #order)
  pcall(function() pool:RelinkClips(folders[dir],dir) end)
  for _,clip in ipairs(folders[dir]) do
    if property(clip,'Online Status')=='Offline' then offline=offline+1 else online=online+1 end
  end
end
print('RELINKED ' .. online .. ' ' .. offline)
