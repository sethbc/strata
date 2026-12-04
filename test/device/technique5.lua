-- Device end of proof5. Only this object holds the synthetic raw device.
-- norns owns its vport, the input router and the script callbacks on that port.
if rig_vport5 and rig_vport5.busy() then return rig_vport5 end
local P = {}
local current

local function same_fields(a, b)
  for k, v in pairs(a) do if b[k] ~= v then return false end end
  for k, v in pairs(b) do if a[k] ~= v then return false end end
  return true
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function whole(n, lo, hi)
  return type(n) == "number" and n == math.floor(n) and n >= lo and n <= hi
end

local function recorder(p, mod)
  local d = {name = "Strata rig " .. p.token, cols=p.cols, rows=p.rows, seq=0}
  local pixels = {}
  local function write(x, y, val, rel)
    assert(whole(x,1,p.cols) and whole(y,1,p.rows), "LED outside fixture")
    assert(whole(val,rel and -15 or 0,15), "LED level outside range")
    local index = (y-1)*p.cols+x
    if rel then val = math.max(0,math.min(15,(pixels[index] or 0)+val)) end
    pixels[index] = val
  end
  function d:all(val, rel)
    for y=1,p.rows do for x=1,p.cols do write(x,y,val,rel) end end
  end
  function d:led(a,b,val,rel)
    local x,y = a,b
    if p.kind == "arc" then x,y = b,a end
    if self.suppress and x == 2 and y == 1 then return end
    write(x,y,val,rel)
  end
  function d:refresh()
    local frame = {}
    for y=1,p.rows do
      local row = {}
      for x=1,p.cols do row[x] = string.format("%x",pixels[(y-1)*p.cols+x]) end
      frame[y] = table.concat(row)
    end
    self.frame,self.seq,self.time = frame,self.seq+1,util.time()
  end
  d:all(0)
  if p.kind == "arc" then
    d.segment = assert(mod.segment,"norns arc segment unavailable")
  else
    local native_x,native_y=p.cols,p.rows
    if rig.state().lib.grid_core.rotation(p.port)%2 == 1 then native_x,native_y=native_y,native_x end
    function d:rotation(val)
      assert(whole(val,0,3), "invalid rotation")
      self.cols,self.rows=native_x,native_y
      if val%2 == 1 then self.cols,self.rows=native_y,native_x end
      p.rotation=val
      mod.update_devices()
    end
  end
  return d
end

local function mark_controls(p, vport, device)
  for _, label in ipairs({"marker", "broken_marker", "dark"}) do
    vport:all(0)
    if label ~= "dark" then
      device.suppress = label == "broken_marker"
      if p.kind == "arc" then
        vport:led(1,2,7)
        vport:led(4,57,13)
      else
        vport:led(2,1,7)
        vport:led(p.cols-1,p.rows,13)
      end
      device.suppress = false
    end
    vport:refresh()
    p.mark(label,{})
  end
end

local function attach(p)
  local S = rig.state()
  local mod = p.kind == "grid" and package.loaded["core/grid"] or arc
  local native = assert(_norns[p.kind],"missing native input router")
  assert(type(mod)=="table" and type(mod.vports)=="table","missing norns vports")
  local followed = S.arc_device
  local connected = S.arc_connected
  assert(p.kind ~= "arc" or not connected,"another arc is followed")
  for i,v in ipairs(mod.vports) do
    if not v.device and (p.kind=="grid" or v==followed) then
      p.port=i
      break
    end
  end
  assert(p.port,"no free vport")
  local vport = mod.vports[p.port]
  local originals, devices = {}, copy(mod.devices)
  for i,v in ipairs(mod.vports) do originals[i] = copy(v) end
  local d = recorder(p, mod)
  local id = -1 -- native IDs are positive; never replace an existing device
  assert(mod.devices[id]==nil and type(native.remove)=="function","missing remove or occupied ID")
  d.id=id
  local wrappers = {}
  p.detach=function()
    if mod.devices[id]==d and d.port==p.port and vport.device==d then
      native.remove(id)
    elseif mod.devices[id]==d then
      -- A real connection/menu reassignment can rerun update_devices during a hold.
      -- It already broke our binding. Leave the new device and its callbacks alone.
      mod.devices[id]=nil
      p.interference=true
    end
    assert(mod.devices[id]~=d,"probe remains in the registry")
    if vport.name==d.name then vport.name=originals[p.port].name end
    mod.update_devices()
    assert(vport.device~=d,"probe still bound")
    if not same_fields(devices,mod.devices) or vport.device or vport.name~=originals[p.port].name then
      p.interference=true
    end
    if p.interference then
      if p.kind=="grid" then S.lib.grid_core.reconcile_ports() else S.lib.arc_core.reconcile() end
    end
    for _, name in ipairs({"key","delta"}) do
      if vport[name]==wrappers[name] or (not p.interference and not vport.device) then
        vport[name]=originals[p.port][name]
      end
    end
    if not p.interference then
      for i,v in ipairs(mod.vports) do
        if not same_fields(originals[i],v) then p.interference=true end
      end
      if S.arc_device~=followed or S.arc_connected~=connected then p.interference=true end
    end
    if p.kind=="grid" and not vport.device then
      assert(not S.grids[p.port] and not S.grid_held[p.port],"grid still attached or held")
    end
  end
  mod.devices[id],vport.name=d,d.name
  mod.update_devices()
  assert(d.port==p.port and vport.device==d,"binding failed")
  mod.add(d)
  -- State.save may run while the scenario sleeps. The hardware name is
  -- needed only during synchronous name matching (including add-time rotation).
  vport.name=originals[p.port].name
  if p.kind=="grid" then
    assert(S.grids[p.port]==vport and vport.cols==p.cols and vport.rows==p.rows,"grid dimensions differ")
    local layout=S.lib.grid_core.layout_of(p.port)
    local key=({["16x16"]="256",["16x8"]="128h",["8x16"]="128v",["8x8"]="64"})[p.cols.."x"..p.rows]
    assert(layout and layout==S.lib["grid_layout_"..key].layout,"unexpected grid layout")
    p.layout=key
  else
    assert(S.arc_device==vport and S.arc_connected,"arc was not followed")
    p.layout="arc4"
  end
  if p.mode=="partial" then error("injected partial attach failure") end
  -- Count invocations at the delivery boundary independently of the calls sent.
  local deliveries = 0
  for _, name in ipairs(p.kind=="grid" and {"key"} or {"key","delta"}) do
    local fn = assert(vport[name],"vport callback missing")
    wrappers[name] = function(...)
      deliveries=deliveries+1
      return fn(...)
    end
    vport[name] = wrappers[name]
  end
  function p.event(a,b,c)
    assert(vport.device==d and mod.devices[id]==d,"fixture was remapped")
    assert(#p.events<512,"event bound exceeded")
    local before,t = deliveries,util.time()
    if p.kind=="grid" then native.key(id,a,b,c)
    else assert(a=="key" or a=="delta","unknown arc event"); native[a](id,b,c) end
    local event = {a=a,b=b,c=c,started=t,ended=util.time(),deliveries=deliveries-before}
    p.events[#p.events+1]=event
    assert(event.deliveries==1,"input delivered other than once")
  end
  function p.mark(label,fields)
    assert(#p.marks<128 and d.frame,"missing refresh or mark bound exceeded")
    local m = {label=label,fields=copy(fields),seq=d.seq,time=util.time(),refreshed=d.time,inputs=#p.events,frame=d.frame}
    p.marks[#p.marks+1]=m
    return m
  end
  mark_controls(p,vport,d)
end

local function finish(p, reason)
  if p.status~="running" and p.restored then return end
  if p.task then clock.cancel(p.task); p.task=nil end
  if p.watchdog then clock.cancel(p.watchdog); p.watchdog=nil end
  local errors = {}
  local function restore(fn)
    local ok,err=pcall(fn)
    if not ok then errors[#errors+1]=tostring(err) end
    return ok
  end
  -- Unplug first: Strata cancels pending holds, loops and rolls on removal.
  if p.detach and restore(p.detach) then p.detach=nil end
  for i=#p.cleanup,1,-1 do
    if restore(p.cleanup[i]) then table.remove(p.cleanup,i) end
  end
  p.restored=p.detach==nil and #p.cleanup==0
  if p.restored and cleanup==p.cleanup_hook then cleanup=p.original_cleanup end
  if #errors>0 then
    if reason then errors[#errors+1]=reason end
    reason=table.concat(errors," / ")
  end
  if p.interference then reason=(reason or "fixture failed").." / ports changed during proof" end
  p.error=reason
  p.status=reason and "failed" or "done"
end

function P.busy()
  return current~=nil and (current.status=="running" or not current.restored)
end

function P.start(token,kind,cols,rows,mode)
  assert(not P.busy(),"a vport proof owns unfinished cleanup")
  assert(kind=="grid" or kind=="arc","unknown fixture")
  assert(whole(cols,1,64) and whole(rows,1,16),"invalid fixture dimensions")
  local p={token=token,kind=kind,cols=cols,rows=rows,mode=mode,status="running",
           cleanup={},marks={},events={},sleep=clock.sleep}
  current=p
  p.original_cleanup=cleanup
  p.cleanup_hook=function(...)
    finish(p,"script cleanup")
    if p.original_cleanup then return p.original_cleanup(...) end
  end
  cleanup=p.cleanup_hook
  function p.defer(fn) p.cleanup[#p.cleanup+1]=fn end
  p.watchdog=clock.run(function()
    clock.sleep(mode=="abandon" and 0.25 or 60)
    p.watchdog=nil
    finish(p,"watchdog expired")
  end)
  p.task=clock.run(function()
    clock.sleep(0.01)
    local ok,err=xpcall(function()
      attach(p)
      if mode=="abandon" then clock.sleep(120)
      elseif mode=="gestures" then rig_vport_gestures.run(p)
      else assert(mode=="markers","unknown fixture mode") end
    end, debug.traceback)
    p.task=nil
    finish(p,not ok and err or nil)
  end)
  return p.status
end

function P.owns(token)
  return current~=nil and current.token==token
end

function P.result(token)
  assert(current and current.token==token,"stale proof token")
  return current
end

function P.stop(token)
  local p=P.result(token)
  if P.busy() then finish(p,p.error or "stopped by runner") end
  return p.status
end

-- Each line is numbered by its request and token, bounded by one grid/ring frame.
function P.line(token,index)
  local p=P.result(token)
  assert(p.status~="running","still running")
  local m=p.marks[index]
  if m then
    return rig.report_line("frame",m.fields).." label="..m.label.." seq="..m.seq
      .." inputs="..m.inputs.." time="..m.time.." refreshed="..m.refreshed.." rows="..table.concat(m.frame,"/")
  end
  local ev=p.events[index-#p.marks]
  if ev then return rig.report_line("input",ev) end
  error("no such proof record")
end

function P.summary(token)
  local p=P.result(token)
  return rig.report_line("fixture",{status=p.status,restored=p.restored,marks=#p.marks,events=#p.events,
    error=p.error or "",port=p.port or 0,layout=p.layout or "none",rotation=p.rotation or 0})
end

rig_vport5=P
return P
