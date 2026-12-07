-- Run inside matron. The host sends one command per window; the script page
-- owns JACK's clear-on-read counter until the bounded coroutine finishes.
return function(pid, ticks_per_second, seconds, readings, marker)
  assert(not rig.reverb_cpu_window, "a reverb CPU window is already active")
  assert(not norns.menu.status(), "the norns menu owns the xrun counter")
  local function read(path)
    local f=assert(io.open(path,"r"))
    local line=f:read("*l"); f:close()
    return assert(line)
  end
  local function uptime()
    return assert(tonumber(read("/proc/uptime"):match("^%S+")))
  end
  local function sample()
    local s={uptime=uptime(),scsynth_pid=tostring(pid)}
    local stat=read("/proc/"..pid.."/stat")
    local comm,rest=stat:match("^%d+ %((.*)%) (.*)$")
    assert(comm=="scsynth","scsynth identity changed")
    local f={}; for word in rest:gmatch("%S+") do f[#f+1]=word end
    s.ticks=assert(tonumber(f[12]))+assert(tonumber(f[13]))
    s.start_ticks=assert(tonumber(f[20]))
    s.jack_cpu=_norns.audio_get_cpu_load()
    s.lua_freeze=params:get("reverb_freeze")
    s.read_end=uptime()
    return s
  end
  rig.reverb_cpu_window=marker
  local out={sampling="matron-clock",samples={},ticks_per_second=ticks_per_second}
  local counter=_norns.audio_get_xrun_count
  out.competing_reads=0; out.competing_xruns=0
  local function read_elsewhere(...)
    local count=counter(...)
    out.competing_reads=out.competing_reads+1
    out.competing_xruns=out.competing_xruns+count
    return count
  end
  -- norns' counter outlives a script load, which cancels this clock: the
  -- script's cleanup puts it back too (#1793)
  local function put_back()
    if _norns.audio_get_xrun_count~=read_elsewhere then return false end
    _norns.audio_get_xrun_count=counter
    return true
  end
  local script_cleanup=cleanup
  local cleanup_hook
  cleanup_hook=function(...)
    put_back()
    if cleanup==cleanup_hook then cleanup=script_cleanup end
    if script_cleanup then return script_cleanup(...) end
  end
  cleanup=cleanup_hook
  clock.run(function()
    local ok,err=pcall(function()
      out.baseline=sample()
      out.start_before=uptime()
      out.before_xruns=counter()
      _norns.audio_get_xrun_count=read_elsewhere
      out.started=uptime()
      local last=out.baseline
      for second=readings and 1 or seconds,seconds do
        clock.sleep(math.max(0,out.started+second-uptime()))
        assert(not norns.menu.status(),"menu entered during xrun observation")
        local s=sample()
        s.elapsed=s.uptime-out.started
        if s.start_ticks==last.start_ticks and s.uptime>last.uptime and s.ticks>=last.ticks then
          s.scsynth_cpu=(s.ticks-last.ticks)*100/(ticks_per_second*(s.uptime-last.uptime))
        end
        out.samples[#out.samples+1]=s; last=s
      end
    end)
    if out.before_xruns~=nil then
      local stamp,ending=pcall(uptime)
      if stamp then out.ending=ending end
      if not put_back() then out.counter_changed=true end
      local read_ok,count=pcall(counter)
      if read_ok then out.window_xruns=count end
      local timed,ended=pcall(uptime)
      if timed then out.ended=ended end
    end
    if not ok then out.error=tostring(err) end
    if cleanup==cleanup_hook then cleanup=script_cleanup end
    rig.reverb_cpu_window=nil
    print(marker..rig.encode_json(out))
  end)
end
