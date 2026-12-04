-- Matron side of the section 12.2 fixture. A replacement host attaches to the
-- existing owner. The capture only occupies voice 1 and initially empty slot 8.
local S = rig.state()
local seq, samples, slices = S.lib.sequencer, S.lib.samples, S.lib.slices
local F = {}
local slot, voice = 8, 1
local controls = {
  seq_chain=0, seq_fill=0, seq_follow_transport=0, mutation_enabled=0,
  drift_amount=0, master_density=1, filter_mix=0, delay_mix=0, reverb_mix=0,
  scatter=0, scale=1, v1_seq_length=8, v1_seq_division=5, v1_seq_swing=50,
  v1_seq_gate=1, v1_seq_direction=1, v1_seq_misstep=0, v1_source=9,
  v1_buf_pos=0, v1_buf_rate=1, v1_buf_scan=1, v1_grain_pitch=1, v1_grain_size=0.02,
  v1_grain_density=100, v1_grain_prob=100, v1_grain_spread=0, v1_grain_mode=1,
  v1_grain_cloud=1, v1_grain_shape=0.5, v1_grain_skew=0, v1_reverse=0,
  v1_detune=0, v1_pitch_jitter=0, v1_pan_jitter=0, v1_size_jitter=0, v1_pan_wander=0,
  v1_quantize=0, v1_intervals=1, v1_arp=1, v1_freeze=0, v1_pan=0,
  v1_slices=3, v1_scan_mode=3, v1_loop_start=0, v1_loop_length=1,
  v1_amp=0.5, v1_mute=0, v1_dry=1, v1_delay_send=0, v1_reverb_send=0,
  v1_filter_freq=20000, v1_filter_mix=0, v1_filter_res=0, v1_filter_type=1,
  v1_attack=0.01, v1_release=0.05, v1_note_cap=8,
}
for n=1,6 do controls['strata_lfo'..n]=0 end
for n=1,3 do controls['v1_mod_source_'..n]=0 end
local clocks = {'clock_source','clock_tempo','link_quantum','link_start_stop_sync'}
local function owned(token)
  local k=rig_sliced_link
  assert(k and k.token==token and k.instance==S, 'sliced fixture owner changed')
  return k
end

local function routes()
  local all={}
  for v=1,7 do
    local row={}
    for _,target in ipairs(S.registry.note_targets) do
      row[target.name]=target.routed(v)==true
      assert(not row[target.name], 'outside route '..target.name..' on voice '..v)
    end
    all[v]=row
  end
  return all
end

local function idle()
  assert(seq.play_state()=='stopped' and rig.running()=='0000000' and not S.undo
      and not S.scene_sequencer_enabled and not S.scene_transition_active
      and not S.lib.factory.loading() and not S.lib.ui_modal.top(), 'fixture needs an idle instrument')
  for v=1,7 do
    assert(#S.lib.notes.slots(v)==0 and params:get('v'..v..'_freeze')==0 and params:get('v'..v..'_solo')==0)
  end
  for i=1,#S.buffers do assert(not S.lib.record.state(i) and not S.lib.buffers.saving(i)) end
  assert(S.lib.notes.pool()>=2,'insufficient extra note pool')
  for i=1,16 do assert(not S.lib.matrix.playing(i),'matrix route '..i..' is active') end
  for i=1,S.constants.NUM_GESTURES do
    local state=S.lib.gestures.state(i)
    assert(state=='empty' or state=='stopped','active gesture')
  end
  assert(S.lib.positions.scrub_rate(1)==0,'active scrub')
  routes()
end

local function original(token,path)
  local m={token=token,path=path,params={},patterns={},fills={},letters=S.lib.pattern_letters.capture(),
    locked=S.locked[1] or false, pitch=S.grain_pitch_base[1],pos=S.buf_pos_base[1],
    preset=S.lib.voice_presets.loaded_name(1) or false,position=S.pattern_position,
    fader=S.param_page,scene=S.current_scene,unsaved=S.scene_file.unsaved or false,
    file=params:get('buf8_file')}
  for id in pairs(controls) do m.params[id]=params:get(id) end
  m.params.v1_follow=params:get('v1_follow')
  for _,id in ipairs(clocks) do m.params[id]=params:get(id) end
  for v=1,7 do m.patterns[v]=seq.whole(v); m.fills[v]=S.seq_euclid[v] or false end
  return m
end

function F.snapshot(token,path)
  assert(not rig_sliced_link, 'existing sliced fixture')
  idle()
  assert(params:string('clock_source'):lower()=='internal' and clock.link.get_number_of_peers()==0)
  assert(rig.file_start_slot(path)==slot, 'slot 8 occupied or unavailable')
  return S.lib.data_files.encode(original(token,path))
end

function F.load(token,path)
  assert(not rig_sliced_link and rig.file_start_slot(path)==slot)
  idle()
  rig_sliced_link={token=token,path=path,instance=S}
  load_buffer(slot,path)
  return true
end

local function check_clock(bpm)
  assert(params:string('clock_source'):lower()=='link' and clock.link.get_number_of_peers()==1
    and params:get('link_quantum')==4 and math.abs(clock.get_tempo()-bpm)<0.01, 'Link clock differs')
end

local function state(k)
  local b=S.buffers[slot]
  local r={trial_id=k.trial, capture_id=k.token, mode=k.mode,bpm=k.bpm,voice=voice,slot=slot,
    path=b.path,frames=S.lib.waveforms.frames(slot),sample_rate=S.lib.waveforms.rate(slot),
    bars=samples.bars(slot),file_tempo=samples.tempo(slot),root=samples.rate_root(voice),
    markers=slices.markers(slot),follow=params:string('v1_follow'),rate=S.lib.scan.rate(voice),
    scan_ratio=S.lib.scan.ratio(voice),patterns={},controls={},routes=routes(),pool=S.lib.notes.pool(),
    locked=S.locked[voice],gate=seq.gate_wanted(voice),clock_source=params:string('clock_source'):lower(),
    peers=clock.link.get_number_of_peers(),clock_tempo=clock.get_tempo(),quantum=params:get('link_quantum')}
  for v=1,7 do r.patterns[v]=seq.whole(v) end
  for id in pairs(controls) do r.controls[id]=params:get(id) end
  return r
end

function F.prepare(token,mode,bpm,trial)
  local k=owned(token)
  assert(not k.clock and not k.observer and not S.pattern_playing and rig.running()=='0000000')
  assert((mode=='stretch' and (bpm==90 or bpm==120 or bpm==160)) or (mode=='repitch' and bpm==90))
  check_clock(bpm)
  assert(S.lib.buffers.status(slot)=='loaded' and S.buffers[slot].path==k.path and
    S.lib.waveforms.frames(slot)==96000 and S.lib.waveforms.rate(slot)==48000,'source length or slot differs')
  S.locked[1]=true
  params:set('v1_source',controls.v1_source)
  for id,value in pairs(controls) do params:set(id,value) end
  params:set('v1_follow',mode=='stretch' and 2 or 3)
  assert(samples.set(slot,'key',60) and samples.set_bars(slot,1))
  assert(samples.set(slot,'mode',2) and samples.set(slot,'count',8) and slices.make(slot))
  for v=1,7 do
    S.lib.pattern_letters.set_order_on(v,false)
    local p={levels={},steps={}}
    for i=1,16 do
      p.levels[i]=(v==1 and i<=8) and 12 or 0
      if v==1 and i<=8 then p.steps[i]={slice=i} end
    end
    seq.replace_whole(v,p)
  end
  k.mode,k.bpm,k.trial,k.launched,k.target,k.wake,k.events,k.overflow=mode,bpm,trial,false,nil,nil,{},false
  return state(k)
end

-- Read the note record after the production voices output has run. A
-- missing allocation is an empty region; the loader's expected step can
-- never substitute for a region the allocator actually put on a note.
local function listen(k)
  local observer={name='sliced-link-'..k.trial,play=function(event)
    if #k.events>=512 then k.overflow=true; return end
    local region=seq.playing_region(event.voice)
    local actual_slot=region and 1 or nil
    local pitch=region and S.lib.notes.own_pitch(event.voice) or nil
    for _,note in ipairs(S.lib.notes.slots(event.voice)) do
      if note.owner=='seq' and note.key=='slice'..event.step and note.held then
        region,actual_slot,pitch=note.region,note.slot,note.pitch
        break
      end
    end
    local n=region and (region[1]*8+1) or nil
    k.events[#k.events+1]={beat=clock.get_beats(),voice=event.voice,step=event.step,
      hit=event.hit,region=region,slot=actual_slot,slice=n,pitch=pitch}
  end}
  k.observer=observer
  table.insert(S.registry.step_outputs,observer)
end

local function stop_owned(k)
  if k.clock then clock.cancel(k.clock); k.clock=nil end
  if k.guard then clock.cancel(k.guard); k.guard=nil end
  local started=k.launched or k.starting
  if started and S.pattern_playing then pattern_clock_stop() end
  assert(not S.pattern_playing,'unowned sequencer')
  if started and S.voices[1].active then toggle_voice(1) end
  if k.observer then
    for i,v in ipairs(S.registry.step_outputs) do
      if v==k.observer then table.remove(S.registry.step_outputs,i); break end
    end
    k.observer=nil
  end
  k.launched=false; k.starting=false
end

function F.arm(token)
  local k=owned(token)
  assert(k.trial and not k.target and seq.play_state()=='stopped')
  check_clock(k.bpm)
  k.armed_beat=clock.get_beats()
  k.target=4*(math.ceil(k.armed_beat/4)+2)
  listen(k)
  k.last_seen=util.time()
  local deadline=k.last_seen+90
  k.expired=false
  k.guard=clock.run(function()
    repeat clock.sleep(1) until util.time()>deadline or util.time()-k.last_seen>12
    k.guard=nil; k.expired=true
    stop_owned(k)
  end)
  k.clock=clock.run(function()
    repeat clock.sync(4) until clock.get_beats()>=k.target-0.001
    k.clock=nil
    check_clock(k.bpm)
    k.wake=clock.get_beats()
    k.starting=true
    pattern_clock_start()
    k.launched=S.pattern_playing; k.starting=false
  end)
  return k.target
end

function F.observe(token)
  local k=owned(token)
  k.last_seen=util.time()
  return {capture_id=token,trial_id=k.trial,launched=k.launched or false,expired=k.expired or false,target_beat=k.target,armed_beat=k.armed_beat,
    wake_beat=k.wake,beat=clock.get_beats(),bpm=clock.get_tempo(),peers=clock.link.get_number_of_peers(),
    source=params:string('clock_source'):lower(),quantum=params:get('link_quantum'),
    transport=seq.play_state(),running=rig.running(),voice_source=voice_buffer_slot(1),
    path=S.buffers[slot].path,slot_state=S.lib.buffers.status(slot),count=#(k.events or {}),
    last=k.events and k.events[#k.events]}
end

function F.stop(token)
  local k=owned(token)
  local result=F.observe(token)
  result.events=k.events or {}; result.overflow=k.overflow or false
  if k.trial then result.settings=state(k) end
  stop_owned(k)
  return result
end

local function exclusive_source(path)
  for index,b in ipairs(S.buffers) do
    assert(index==slot or b.path~=path,'fixture source is in use by another slot')
  end
end

function F.quiesce(token,path)
  local k=rig_sliced_link
  if k then
    owned(token)
    assert(k.path==path)
    stop_owned(k)
  end
  idle()
  exclusive_source(path)
  local b=S.buffers[slot]
  assert(S.lib.buffers.status(slot)=='empty' or b.path==path,'slot 8 changed owner')
  return (k or b.path==path) and 'owned' or 'empty'
end

local function check_state(token,path,m,encoded,interrupted)
  local now=original(token,path)
  for id,value in pairs(m.params) do
    if interrupted then
      assert(tostring(value)==tostring(now.params[id]),'interrupted fixture restore conflicts with '..id)
    else
      assert(math.abs(value-now.params[id])<1e-7,'failed to restore '..id)
    end
    now.params[id]=value
  end
  assert(S.lib.data_files.encode(now)==encoded,'original instrument state differs')
end

function F.verify(token,path,encoded)
  local m=assert(S.lib.data_files.decode(encoded))
  assert(m.token==token and m.path==path and not rig_sliced_link)
  idle()
  exclusive_source(path)
  assert(S.lib.buffers.status(slot)=='empty' and not samples.is_bound(slot),'slot 8 changed after restoration')
  check_state(token,path,m,encoded)
  if S.sliced_link_rollback and S.sliced_link_rollback.original==encoded then
    S.sliced_link_rollback=nil
  end
  return true
end

-- Publish the terminal receipt from the same Matron callback that verifies
-- the restored state, before the REPL can lose its reply. The hard link
-- binds the receipt to this exact device journal and its capture token.
local function matron_receipt(token,path,publish)
  local owner=assert(path:match('^(.*)/[^/]+$'))..'/sliced-link.active'
  local marker=path..'.restored'
  local file=assert(io.open(owner,'r'),'sliced fixture journal missing')
  local text=file:read('*a'); file:close()
  assert(text:match('"token"%s*:%s*"([a-f0-9]+)"')==token,'sliced fixture journal changed')
  local function quote(value) return "'"..value:gsub("'",[['"'"']]).."'" end
  local function success(command)
    local ok=os.execute(command)
    return ok==true or ok==0
  end
  local same='test ! -L '..quote(marker)..' && test '..quote(marker)..' -ef '..quote(owner)
  if success(same) then return true end
  assert(success('test ! -e '..quote(marker)..' && test ! -L '..quote(marker)),'foreign Matron receipt')
  if publish then
    assert(success('ln -- '..quote(owner)..' '..quote(marker)..' && sync -f '..quote(marker)),
      'Matron restore receipt not confirmed')
  end
  return publish
end

-- A failed clear can leave the source and its live file record bound.
-- Keep its load number and offset as well as every editable sample field
-- (including the markers) before retrying any clearing operation.
local function rollback_slot()
  local b=S.buffers[slot]
  return S.lib.data_files.encode({path=b.path,missing=b.missing_path,status=S.lib.buffers.status(slot),
    load=b.loads_sent,take=b.records_sent,save=b.saves_sent,start=b.start,sent_start=b.sent_start,
    seconds=b.seconds,bound=samples.is_bound(slot),settings=samples.settings(slot)})
end

local function restore_owned(path,m)
  local b=S.buffers[slot]
  if b.path==path then
    if samples.snapshot(slot) then
      assert(b.sent_start==0,'slot 8 source offset changed')
      assert(samples.store_file(path,{}))
    end
    clear_buffer(slot)
  end
  assert(rig.release_file_start_samples(path),'source settings still bound')
  for id in pairs(controls) do
    if id~='v1_source' then params:set(id,m.params[id]) end
  end
  params:set('v1_follow',m.params.v1_follow)
  params:set('v1_source',m.params.v1_source)
  for v=1,7 do
    seq.replace_whole(v,m.patterns[v]); S.seq_euclid[v]=m.fills[v] or nil
  end
  S.lib.pattern_letters.apply_block(m.letters)
  S.locked[1]=m.locked; S.grain_pitch_base[1]=m.pitch; S.buf_pos_base[1]=m.pos
  S.lib.voice_presets.restore_name(1,m.preset or nil)
  params:set("buf8_file",m.file,true)
  S.pattern_position=m.position; S.param_page=m.fader; S.current_scene=m.scene; S.scene_file.unsaved=m.unsaved
end

function F.restore(token,path,encoded,checkpoint,retry)
  local m=assert(S.lib.data_files.decode(encoded))
  assert(m.path==path and m.token==token)
  if matron_receipt(token,path,false) then return F.verify(token,path,encoded) end
  local phase=F.quiesce(token,path)
  for _,id in ipairs(clocks) do
    assert(math.abs(params:get(id)-m.params[id])<1e-7,'clock owner has not restored '..id)
  end

  -- The workstation records permission before its first mutating RPC. If it
  -- retries after Matron lost the interrupted callback's readback, the original
  -- itself is the only state we can still confirm without touching the player.
  local progress=S.sliced_link_rollback
  local write=phase=='owned' or checkpoint==1
  if progress then
    assert(progress.original==encoded,'sliced fixture restore owner changed')
    if progress.interrupted then
      assert(rollback_slot()==progress.slot,'interrupted fixture restore conflicts with slot 8')
      local previous=assert(S.lib.data_files.decode(progress.interrupted))
      check_state(token,path,previous,progress.interrupted,true)
    else
      write=false
    end
  elseif retry==1 then
    write=false
  end

  if write then
    progress={original=encoded}
    S.sliced_link_rollback=progress
    local ok,err=pcall(function()
      restore_owned(path,m)
      check_state(token,path,m,encoded)
    end)
    if not ok then
      -- Capture in this same callback, before the player can edit or the
      -- workstation can lose the reply. A failed readback leaves verify only.
      local read,state,buffer=pcall(function()
        return S.lib.data_files.encode(original(token,path)),rollback_slot()
      end)
      if read then progress.interrupted,progress.slot=state,buffer end
      error(err,0)
    end
  else
    assert(S.lib.buffers.status(slot)=='empty','unconfirmed partial restore: slot 8 still occupied')
    check_state(token,path,m,encoded)
  end
  rig_sliced_link=nil
  matron_receipt(token,path,true)
  S.sliced_link_rollback=nil
  return true
end

rig.sliced_link=F
return F
