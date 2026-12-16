-- Fluid Tempo Flattener v1.0 - REAPER Lua
local r = reaper
local p = 0
local function msg(s) r.MB(s,'Fluid Tempo Flattener - v1.0',0) end
local n = r.CountSelectedMediaItems(p)
if n == 0 then return msg('Select the audio items or stems first.') end
local items, first, last = {}, math.huge, -math.huge
for i=0,n-1 do
  local it=r.GetSelectedMediaItem(p,i)
  local tk=r.GetActiveTake(it)
  if not tk or r.TakeIsMIDI(tk) or r.GetMediaItemNumTakes(it)~=1 then return msg('v1.0 requires single-take audio items.') end
  local markers=r.GetTakeNumStretchMarkers(tk)
  local loop=r.GetMediaItemInfo_Value(it,'B_LOOPSRC')
  local name=r.GetTakeName(tk)
  if markers>0 then return msg(string.format('Selected item %d: %s\nExisting stretch markers: %s\nLoop source value: %s\nNo changes made.',i+1,name,tostring(markers),tostring(loop))) end
  -- A loop flag alone is harmless when the item does not repeat its source.
  local src=r.GetMediaItemTake_Source(tk)
  local slen,isQN=r.GetMediaSourceLength(src)
  local finish=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')+r.GetMediaItemInfo_Value(it,'D_LENGTH')*r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')
  if loop~=0 and (isQN or finish>slen+0.000001 or r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')<0) then return msg(string.format('Selected item %d: %s\nLoop source value: %s\nSource length: %.9f\nItem source end: %.9f\nStretch markers: %s\nPossible source repetition. No changes made.',i+1,name,tostring(loop),slen,finish,tostring(markers))) end
  if r.GetMediaSourceParent(r.GetMediaItemTake_Source(tk)) then return msg('Section/reversed sources are not supported in v1.0.') end
  local a=r.GetMediaItemInfo_Value(it,'D_POSITION')
  local b=a+r.GetMediaItemInfo_Value(it,'D_LENGTH')
  local rate=r.GetMediaItemTakeInfo_Value(tk,'D_PLAYRATE')
  local off=r.GetMediaItemTakeInfo_Value(tk,'D_STARTOFFS')
  items[#items+1]={it=it,tk=tk,a=a,b=b,rate=rate,off=off}
  first=math.min(first,a); last=math.max(last,b)
end
if last<=first then return msg('Invalid item duration.') end
local q=function(t) return r.TimeMap2_timeToQN(p,t) end
local avg=(q(last)-q(first))*60/(last-first)
local count=r.CountTempoTimeSigMarkers(p)
local boundaries={}
for i=0,count-1 do
 local _,t,_,_,_,num,den=r.GetTempoTimeSigMarker(p,i)
 if num>0 and den>0 and (num~=4 or den~=4) then return msg('v1.0 supports 4/4 projects only.') end
 boundaries[#boundaries+1]=t
end
local function convert(bpm)
local function dest(t) return (q(t)-q(0))*60/bpm end
-- Shared subdivision of the original map. Refine curved segments to 0.1 ms.
local nodes={first,last}
for _,t in ipairs(boundaries) do if t>first and t<last then nodes[#nodes+1]=t end end
for _,v in ipairs(items) do nodes[#nodes+1]=v.a; nodes[#nodes+1]=v.b end
table.sort(nodes)
local shared={nodes[1]}
local function refine(a,b,depth)
 local m=(a+b)/2
 if depth<24 and (b-a>2 or math.abs(dest(m)-(dest(a)+dest(b))/2)>0.0001) then refine(a,m,depth+1); refine(m,b,depth+1) else shared[#shared+1]=b end
end
for i=2,#nodes do if nodes[i]-nodes[i-1]>1e-9 then refine(nodes[i-1],nodes[i],0) end end
for _,v in ipairs(items) do
 v.newa=dest(v.a); v.newb=dest(v.b); v.markers={}
 for _,t in ipairs(shared) do if t>v.a+1e-8 and t<v.b-1e-8 then v.markers[#v.markers+1]={dest(t)-v.newa,v.off+(t-v.a)*v.rate} end end
 table.insert(v.markers,1,{0,v.off}); v.markers[#v.markers+1]={v.newb-v.newa,v.off+(v.b-v.a)*v.rate}
end
local warning=string.format('Flatten %d selected audio item(s) to %.3f BPM?\n\nAll project tempo markers will be removed. Unselected items, automation and other project content may be affected. Use a saved test copy.\n\nContinue?',n,bpm)
if r.MB(warning,'Fluid Tempo Flattener - v1.0',4)~=6 then return end
r.Undo_BeginBlock2(p); r.PreventUIRefresh(1)
local success,err=xpcall(function()
 for _,v in ipairs(items) do r.SetMediaItemInfo_Value(v.it,'C_BEATATTACHMODE',0); r.SetMediaItemInfo_Value(v.it,'C_AUTOSTRETCH',0); r.SetMediaItemInfo_Value(v.it,'B_LOOPSRC',0) end
 for i=count-1,0,-1 do if not r.DeleteTempoTimeSigMarker(p,i) then error('Could not delete tempo marker '..i) end end
 r.SetCurrentBPM(p,bpm,false)
 for _,v in ipairs(items) do
  r.SetMediaItemInfo_Value(v.it,'D_POSITION',v.newa)
  r.SetMediaItemTakeInfo_Value(v.tk,'D_PLAYRATE',1)
  r.SetMediaItemTakeInfo_Value(v.tk,'D_STARTOFFS',v.off)
  r.SetMediaItemTakeInfo_Value(v.tk,'B_PPITCH',1)
  r.SetMediaItemInfo_Value(v.it,'D_LENGTH',v.newb-v.newa)
  for _,m in ipairs(v.markers) do if r.SetTakeStretchMarker(v.tk,-1,m[1],m[2])<0 then error('Could not insert stretch marker') end end
  r.UpdateItemInProject(v.it)
 end
end,debug.traceback)
r.PreventUIRefresh(-1); r.Undo_EndBlock2(p,'Fluid Tempo Flattener v1.0',-1); r.UpdateArrange()
if not success then return msg('Conversion failed. Use Ctrl+Z immediately to restore the project.\n'..err) end
local total=0
for _,v in ipairs(items) do total=total+#v.markers end
msg(string.format("Flattened %d item(s) to %.3f BPM.\nRemoved %d original tempo markers.\nInserted %d stretch markers across all items.\nCtrl+Z restores the previous state.",n,bpm,count,total))
end

-- GUI: snapshot is valid only while project state remains unchanged.
local project=r.EnumProjects(-1, '')
local revision=r.GetProjectStateChangeCount(project)
local target=string.format('%.3f',avg)
local focus=false
local replace=false
local prev=0
local function color(a,b,c) gfx.set(a,b,c,1) end
local function label(x,y,t,size)
 gfx.setfont(1,'Arial',size or 16); gfx.x=x; gfx.y=y; gfx.drawstr(t)
end
local function inside(x,y,w,h) return gfx.mouse_x>=x and gfx.mouse_x<x+w and gfx.mouse_y>=y and gfx.mouse_y<y+h end
local function button(x,y,w,h,t,click,accent)
 if accent then color(.08,.43,.40) elseif inside(x,y,w,h) then color(.24,.29,.31) else color(.16,.20,.22) end
 gfx.rect(x,y,w,h,1); color(.94,.96,.96); gfx.setfont(1,'Arial',16)
 local tw,th=gfx.measurestr(t); gfx.x=x+(w-tw)/2; gfx.y=y+(h-th)/2; gfx.drawstr(t)
 return click and inside(x,y,w,h)
end
local function apply()
 if r.EnumProjects(-1,'')~=project or r.GetProjectStateChangeCount(project)~=revision then
  gfx.quit(); return msg('Project changed while the window was open. Run the script again to refresh the selection and tempo map.')
 end
 local bpm=tonumber(target)
 if not bpm or bpm<1 or bpm>960 or bpm~=bpm then return msg('Enter a BPM between 1 and 960.') end
 gfx.quit(); convert(bpm)
end
gfx.init('Fluid Tempo Flattener - v1.0',480,350,0)
local function frame()
 local ch=gfx.getchar(); if ch<0 or ch==27 then gfx.quit(); return end
 local click=(gfx.mouse_cap&1)==1 and prev==0; prev=gfx.mouse_cap&1
 color(.09,.11,.12); gfx.rect(0,0,gfx.w,gfx.h,1)
 color(.32,.83,.77); label(20,18,'Fluid Tempo Flattener',25)
 color(.65,.72,.74); label(21,51,'v1.0  |  TEMPO MAP TO STRETCH MARKERS',13)
 color(.9,.93,.94); label(20,88,string.format('%d selected audio items / stems',n)); label(20,112,string.format('%d project tempo markers',count))
 label(20,151,'Suggested BPM'); color(.32,.83,.77); label(280,146,string.format('%.3f',avg),23)
 color(.9,.93,.94); label(20,192,'Target BPM')
 if click then focus=inside(280,183,180,35); replace=focus end
 if focus then color(.15,.37,.35) else color(.16,.20,.22) end
 gfx.rect(280,183,180,35,1); color(1,1,1); label(290,190,target,20)
 if focus then
  if ch==8 then if replace then target=''; replace=false else target=target:sub(1,-2) end elseif ch==13 then focus=false elseif ch==1 then target='' elseif (ch>=48 and ch<=57 or ch==46) and #target<12 then if replace then target=''; replace=false end; target=target..string.char(ch) end
 end
 if button(20,232,136,34,'Half',click) then target=string.format('%.3f',(tonumber(target) or avg)/2) end
 if button(172,232,136,34,'Suggested',click) then target=string.format('%.3f',avg) end
 if button(324,232,136,34,'Double',click) then target=string.format('%.3f',(tonumber(target) or avg)*2) end
 color(.65,.72,.74); label(20,278,'Preserve pitch  |  Clear project tempo map',14)
 if button(20,306,110,32,'Cancel',click) then gfx.quit(); return end
 if button(144,306,316,32,'Apply stretch markers & flatten',click,true) then apply(); if gfx.getchar()<0 then return end end
 gfx.update(); r.defer(frame)
end
frame()
