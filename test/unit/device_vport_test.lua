-- Exercise technique 5 through the norns Lua modules when NORNS_DIR is supplied.
return function(h)
local function run(options)
  local norns_dir = os.getenv("NORNS_DIR")
  local old_path, old_grid, old_arc = package.path, package.loaded["core/grid"], package.loaded["core/arc"]
  local context = h.load_strata({before_load = function()
    _norns = {}
    if norns_dir then
      package.path = norns_dir .. "/lua/?.lua;" .. norns_dir .. "/lua/core/?.lua;" .. norns_dir .. "/lua/lib/?.lua;" .. package.path
      package.loaded["core/grid"], package.loaded["core/arc"] = nil, nil
      grid, arc = require("core/grid"), require("core/arc")
    else
      package.loaded["core/grid"] = grid
      local function route(mod, cb)
        return function(id, ...) return cb(mod.devices[id].port, ...) end
      end
      _norns.grid = {key=route(grid,grid.press), remove=route(grid,grid.unplug)}
      _norns.arc = {delta=route(arc,arc.turn), key=route(arc,arc.push), remove=route(arc,arc.unplug)}
      local real_segment = arc.plug(1).segment
      arc.unplug(1)
      arc.vports[1].name = "none"
      function arc:segment(...)
        self.segments = self.segments or {}
        return real_segment(self, ...)
      end
    end
  end})
  h.finish_startup(context)
  dofile("test/device/driver.lua")
  dofile("test/device/vport_gestures.lua")
  local p = dofile("test/device/technique5.lua")
  if options.before then options.before(p,context) end
  local status = p.start("test", options.kind, options.cols, options.rows, options.mode)
  h.assert_equal(status, "running")
  if options.during then options.during(p,context) end
  context.clock.run_for(options.seconds or 2)
  local result = p.result("test")
  package.path, package.loaded["core/grid"], package.loaded["core/arc"] = old_path, old_grid, old_arc
  if os.getenv("STRATA_TEST_VPORT_FRAMES") and options.mode=="gestures" and result.status=="done" then
    io.write("@fixture ",result.layout," ",p.summary("test"),"\n")
    for n=1,#result.marks+#result.events do io.write("@record ",p.line("test",n),"\n") end
  end
  return result
end

h.test("device vport observer records distinct immutable frames and restores assignment", function()
  for _, spec in ipairs({{"grid",16,16}, {"grid",16,8}, {"grid",8,16}, {"grid",8,8}, {"arc",64,4}}) do
    local r = run({kind=spec[1], cols=spec[2], rows=spec[3], mode="markers"})
    h.assert_true(r.restored, r.error)
    h.assert_equal(r.status, "done", r.error)
    local good, bad, dark = r.marks[1], r.marks[2], r.marks[3]
    h.assert_true(good.seq < bad.seq and bad.seq < dark.seq)
    h.assert_equal(#good.frame,spec[3])
    h.assert_equal(#good.frame[1],spec[2])
    h.assert_true(table.concat(good.frame) ~= table.concat(bad.frame))
    h.assert_equal(table.concat(dark.frame),string.rep("0",spec[2]*spec[3]))
  end
end)

h.test("device vport interrupted and partly attached sessions restore original handlers", function()
  for _, mode in ipairs({"partial", "abandon"}) do
    local r = run({kind="grid", cols=16, rows=8, mode=mode})
    h.assert_true(r.restored, r.error)
    h.assert_equal(r.status,"failed")
    h.assert_true(r.error:find(mode == "partial" and "partial" or "watchdog") ~= nil,r.error)
  end
end)

h.test("device vport real input router and refreshed frames cover every fixture", function()
  for _, spec in ipairs({{"grid",16,16}, {"grid",16,8}, {"grid",8,16}, {"grid",8,8}, {"arc",64,4}}) do
    local r=run({kind=spec[1],cols=spec[2],rows=spec[3],mode="gestures",seconds=10})
    h.assert_true(r.restored,r.error)
    h.assert_equal(r.status,"done",r.error)
    h.assert_true(#r.events>5)
  end
end)

h.test("device vport owns cleanup until a transient removal failure is repaired", function()
  run({kind="grid",cols=16,rows=8,mode="gestures",during=function(p,context)
    context.clock.run_for(0.03) -- down, before the withheld release
    local native=_norns.grid.remove
    _norns.grid.remove=function() error("injected remove failure") end
    p.stop("test")
    h.assert_true(p.busy())
    h.assert_true(not p.result("test").restored)
    h.assert_true(not pcall(p.start,"other","grid",8,8,"markers"))
    _norns.grid.remove=native
    p.stop("test")
    h.assert_true(not p.busy())
    h.assert_true(p.result("test").restored)
  end})
end)

local function add_neighbor(port)
  local function noop() end
  local d = {id=101,name="test neighbor",cols=16,rows=8,all=noop,led=noop,refresh=noop,rotation=noop}
  grid.devices[d.id]=d
  grid.vports[port].name=d.name
  grid.update_devices()
  grid.add(d)
  return d
end

h.test("device vport preserves a neighbor and yields a remapped port to a new device", function()
  local d
  local r=run({kind="grid",cols=16,rows=8,mode="markers",before=function()
    d=add_neighbor(1)
  end})
  h.assert_equal(r.status,"done",r.error)
  h.assert_equal(r.port,2)
  h.assert_equal(grid.vports[1].device,d)
  r=run({kind="grid",cols=16,rows=8,mode="gestures",during=function(p,context)
    context.clock.run_for(0.03)
    h.assert_equal(grid.vports[1].name,"none","temporary name escaped the synchronous attach")
    d=add_neighbor(2)
  end})
  h.assert_equal(r.status,"failed")
  h.assert_true(r.restored,r.error)
  h.assert_equal(grid.vports[2].device,d)
  h.assert_equal(grid.devices[-1],nil)
  h.assert_equal(rig.state().grids[1],nil)
end)
end
